//
//  ModuleDatabase.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-30.
//

import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// The registry of user modules, in the order the store returns them.
/// Bundled modules have their own registry in BundledModuleDatabase.
struct ModuleRegistry {
    let database: ModuleDatabase

    func getModule(id: String) throws -> Module? {
        try database.read { db in
            try Module.fetchOne(db, key: id)
        }
    }

    func getAllModules(type: ModuleType? = nil) throws -> [Module] {
        try database.read { db in
            if let type = type {
                return try Module.filter(Column("type") == type.rawValue).fetchAll(db)
            } else {
                return try Module.fetchAll(db)
            }
        }
    }
}

class ModuleDatabase {
    var registry: ModuleRegistry { ModuleRegistry(database: self) }

    private static let defaultURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("usermodules.db")
    static let shared: ModuleDatabase = {
        do {
            return try ModuleDatabase(at: defaultURL)
        } catch {
            fatalError("Failed to setup module database: \(error)")
        }
    }()

    /// Where the database lives, for maintenance that works on its own connection.
    let fileURL: URL
    var documentsURL: URL { fileURL.deletingLastPathComponent() }
    let readOnly: Bool
    private(set) var setAsideFolder: URL?
    let isAppDatabase: Bool
    // Conversion, the pass and hand edits must see the same inventory.
    // A fixture owns its own library, including across a simulated relaunch.
    let phone: PhoneLibrary

    private static func phoneLibrary(for url: URL) -> PhoneLibrary {
        if url.standardizedFileURL.path == defaultURL.standardizedFileURL.path { return .shared }
        return PhoneLibrary(rootURL: url.deletingLastPathComponent().appendingPathComponent("Support/Library"))
    }
    private let migrate: ((DatabaseQueue) throws -> Void)?

    private var dbQueue: DatabaseQueue!

    /// A row in library_claims gives the library ownership of the kind.
    /// Readers can check ownership even from inside a database operation.
    private struct Ownership {
        var generation = UUID()
        var claims: Set<ModuleType> = []
    }
    private let ownership = OSAllocatedUnfairLock(initialState: Ownership())

    var claimedKinds: Set<ModuleType> { ownership.withLock { $0.claims } }

    func isClaimed(_ kind: ModuleType) -> Bool {
        ownership.withLock { $0.claims.contains(kind) }
    }

    let conversionGate = LibraryConversion.Gate()

    func recordClaim(_ kind: ModuleType, in db: Database) throws {
        try db.execute(sql: "INSERT INTO library_claims (kind, claimed_at) VALUES (?, ?)",
                       arguments: [kind.rawValue, Self.nowMilliseconds()])
        let generation = self.generation
        db.afterNextTransaction(onCommit: { [weak self] _ in
            self?.didCommitLibraryClaim(kind, generation: generation)
        })
    }

    /// Call only after the transaction inserting the claim has committed.
    func didCommitLibraryClaim(_ kind: ModuleType, generation: UUID) {
        ownership.withLock {
            guard $0.generation == generation else { return }
            $0.claims.insert(kind)
        }
    }

    /// Writings deleted on this device since it launched, as the person
    /// deleted them, not as sync took them away, each with the second of the
    /// copy the deletion removed: a save from an editor holding that copy, or
    /// an older one, is not put back. One holding a later copy (the writing
    /// brought back since, by an import) is. Read and changed only inside a
    /// write, so a save and a deletion are never judged out of turn.
    /// Keyed by the id's exact bytes: two imported ids that differ only in
    /// their Unicode form are two writings to SQLite.
    private var writingsDeletedHere: [LampExactID: Int] = [:]
    /// Which database this is. Changed whenever the file behind it is made
    /// again — first open, a recovery, a reset from Settings — so that
    /// anything keeping an answer about its contents can tell that the
    /// contents are not merely different but from another database
    /// altogether. The change counters start again from zero with the file,
    /// and the same few writes reproduce the same count, so a count alone
    /// cannot tell a caller that. Found by a Codex review.
    var generation: UUID { ownership.withLock { $0.generation } }

    init(at url: URL, migrate: ((DatabaseQueue) throws -> Void)? = nil) throws {
        fileURL = url
        phone = Self.phoneLibrary(for: url)
        readOnly = false
        isAppDatabase = url.standardizedFileURL.path == Self.defaultURL.standardizedFileURL.path
        self.migrate = migrate
        try setupDatabase()
    }

    /// Diagnostics use the pass's queries on their own queue. Never create,
    /// migrate or recover a database just to inspect it.
    init(readOnlyAt url: URL) throws {
        fileURL = url
        phone = Self.phoneLibrary(for: url)
        readOnly = true
        isAppDatabase = false
        migrate = nil
        var config = Configuration()
        config.readonly = readOnly
        dbQueue = try DatabaseQueue(path: url.path, configuration: config)
        try loadLibraryClaims()
    }

    private var sidecars: [URL] {
        ["-wal", "-shm", "-journal"].map { URL(fileURLWithPath: fileURL.path + $0) }
    }

    private func hasSQLiteHeader() throws -> Bool {
        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: fileURL)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            // A move cut short can leave just the log.
            return false
        }
        defer { try? file.close() }
        let header = Data("SQLite format 3\0".utf8)
        return try file.read(upToCount: header.count) == header
    }

    private func setupDatabase() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Even a failed open can rewrite the shared memory file and remove
        // the log on close. Keep both when there's no database to open.
        if sidecars.contains(where: { FileManager.default.fileExists(atPath: $0.path) }),
           try !hasSQLiteHeader() {
            return try recoverCorruptedDatabase()
        }

        do {
            try openDatabase()
        } catch let error as GRDB.DatabaseError
            where error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
            print("[ModuleDatabase] Failed to open database: \(error)")
            return try recoverCorruptedDatabase()
        }

        do {
            try migrateDatabase()
        } catch {
            // A migration the schema can't take leaves us without a usable
            // database. One that ran out of space can finish next launch.
            // If SQLite rolls back the transaction and try? in v43 swallows
            // the resource error, GRDB reports SQLITE_ABORT at commit.
            let resourceErrors: [GRDB.ResultCode] = [
                .SQLITE_FULL, .SQLITE_IOERR, .SQLITE_CANTOPEN, .SQLITE_PERM,
                .SQLITE_BUSY, .SQLITE_PROTOCOL, .SQLITE_NOMEM, .SQLITE_READONLY, .SQLITE_ABORT,
            ]
            if let failure = error as? GRDB.DatabaseError, resourceErrors.contains(failure.resultCode) {
                throw error
            }
            print("[ModuleDatabase] Failed to migrate database: \(error)")
            return try recoverCorruptedDatabase()
        }
        if isAppDatabase, migrate == nil {
            // Every launch, since it finishes a move cut short.
            DevotionalMediaStorage.moveFormatThreeWritingMedia(
                renamingTheCollectionsFolder: writingCollectionHasItsNewName()
            )
        }
        // An injected migration can leave a test database without the app schema.
        if migrate == nil {
            do {
                try loadLibraryClaims()
            } catch let error as GRDB.DatabaseError
                where error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
                print("[ModuleDatabase] Failed to load library claims: \(error)")
                return try recoverCorruptedDatabase()
            }
        }
    }

    private func loadLibraryClaims() throws {
        let kinds = try dbQueue.read { db -> [String] in
            if readOnly, try !db.tableExists("library_claims") { return [] }
            return try String.fetchAll(db, sql: "SELECT kind FROM library_claims")
        }
        let claims = Set(kinds.compactMap(ModuleType.init(rawValue:)))
        ownership.withLock { $0.claims = claims }
    }

    private func openDatabase() throws {
        var config = Configuration()
        // `SearchIndexRepair` writes on a second connection, in short
        // transactions. Wait one out rather than failing a write outright.
        config.busyMode = .timeout(5)
        // And take the write lock as a write begins. A write that reads
        // first, then finds the other connection has written since, fails
        // at once however long it would wait (SQLITE_BUSY_SNAPSHOT); an
        // import's word lists, refreshed as it ends, set that up.
        config.defaultTransactionKind = .immediate

        // A late commit from the old queue cannot claim the new file.
        ownership.withLock { $0 = Ownership() }
        dbQueue = try DatabaseQueue(path: fileURL.path, configuration: config)
        try dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
    }

    private func migrateDatabase() throws {
        // Skip integrity_check on startup — it reads every page of the DB.
        // GRDB already validates the header; full checks run via ensureDatabaseHealthy() on error.
        if let migrate {
            try migrate(dbQueue)
            return
        }
        try migrator.migrate(dbQueue)
        try ensureMediaJsonColumn()

        // The collection's new name, again: v43 runs once, and a module
        // already called `writing` makes it wait until that is removed.
        nameWritingCollectionIfItCan()
    }

    private func checkDatabaseIntegrity() throws -> Bool {
        try dbQueue.read { db in
            let result = try String.fetchOne(db, sql: "PRAGMA integrity_check")
            return result == "ok"
        }
    }

    /// Ensure media_json column exists in devotional_entries table
    /// This is a belt-and-suspenders check in case migrations didn't run properly
    private func ensureMediaJsonColumn() throws {
        try dbQueue.write { db in
            let columns = try db.columns(in: "devotional_entries")
            let columnNames = columns.map { $0.name }
            let hasMediaJson = columns.contains { $0.name == "media_json" }
            if !hasMediaJson {
                try db.execute(sql: "ALTER TABLE devotional_entries ADD COLUMN media_json TEXT")
            }
        }
    }

    private func recoverCorruptedDatabase() throws {
        precondition(!readOnly)
        try dbQueue?.close()
        let manager = FileManager.default
        let folder = try makeSetAsideFolder()
        // Move the database first. If we're stopped between moves the next
        // launch sets aside the orphan log. A database left without its log
        // could open without the person's latest writes.
        var moved: [URL] = []
        do {
            for url in [fileURL] + sidecars where manager.fileExists(atPath: url.path) {
                try manager.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
                moved.append(url)
            }
        } catch {
            // If the log can't go back, don't put the database back without it.
            for url in moved.reversed() {
                try manager.moveItem(at: folder.appendingPathComponent(url.lastPathComponent), to: url)
            }
            throw error
        }
        setAsideFolder = folder
        print("[ModuleDatabase] Set aside database at \(folder.path)")
        try openDatabase()
        try migrateDatabase()
    }

    private func makeSetAsideFolder() throws -> URL {
        let manager = FileManager.default
        let documents = fileURL.deletingLastPathComponent()
        var parent = documents.appendingPathComponent("Set Aside")
        var isFolder: ObjCBool = false
        var number = 2
        while manager.fileExists(atPath: parent.path, isDirectory: &isFolder), !isFolder.boolValue {
            parent = documents.appendingPathComponent("Set Aside \(number)")
            number += 1
        }
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "\(fileURL.lastPathComponent) \(date.string(from: Date()))"
        var folder = parent.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while true {
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            } catch CocoaError.fileWriteFileExists {
                folder = parent.appendingPathComponent("\(name) \(suffix)", isDirectory: true)
                suffix += 1
            }
        }
    }

    // MARK: - Runtime Recovery

    private var isRecovering = false
    private var lastCorruptionError: Date?

    /// Attempts to recover database if corrupted, returns true if recovered or was healthy
    func ensureDatabaseHealthy() -> Bool {
        precondition(!readOnly)
        guard !isRecovering else { return false }

        // Don't attempt recovery more than once per minute to avoid loops
        if let lastError = lastCorruptionError, Date().timeIntervalSince(lastError) < 60 {
            print("[ModuleDatabase] Skipping recovery - too recent")
            return false
        }

        do {
            let isValid = try checkDatabaseIntegrity()
            if !isValid {
                print("[ModuleDatabase] Runtime integrity check failed, recovering...")
                lastCorruptionError = Date()
                isRecovering = true
                defer { isRecovering = false }

                try recoverCorruptedDatabase()
                return true
            }
            return true
        } catch {
            print("[ModuleDatabase] Failed to check/recover database: \(error)")
            lastCorruptionError = Date()
            return false
        }
    }

    /// Standard write - no inline recovery to avoid cascading issues
    func write<T>(_ block: (Database) throws -> T) throws -> T {
        try dbQueue.write(block)
    }

    /// Read from database
    func read<T>(_ block: (Database) throws -> T) throws -> T {
        try dbQueue.read(block)
    }

    /// Write without transaction - for operations like ATTACH/DETACH
    func writeWithoutTransaction<T>(_ block: (Database) throws -> T) throws -> T {
        try dbQueue.writeWithoutTransaction(block)
    }

    /// Reset usermodules.db, including claims and records. Leave library
    /// files alone: they can be the only copies. Conversion blocks a kind
    /// with library-only files after a reset, even with an empty old store.
    func forceResetDatabase() throws {
        precondition(!readOnly)
        print("[ModuleDatabase] Force resetting database...")

        isRecovering = true
        defer { isRecovering = false }

        try dbQueue.close()
        let manager = FileManager.default
        for url in sidecars + [fileURL] where manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
        setAsideFolder = nil
        try openDatabase()
        try migrateDatabase()

        lastCorruptionError = nil
        // Its translations went with it: forget what they covered and were
        // called, or a lookup would still find them.
        if isAppDatabase { PlanMetaDataCache.shared.invalidate(translationID: nil) }
        print("[ModuleDatabase] Database reset complete")
    }

    var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        let updatePreferences = isAppDatabase

        // Migration v1: Initial schema
        migrator.registerMigration("v1") { db in
            // Module registry
            try db.create(table: "modules") { t in
                t.column("id", .text).primaryKey()
                t.column("type", .text).notNull()
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("author", .text)
                t.column("version", .text)
                t.column("file_path", .text).notNull()
                t.column("file_hash", .text)
                t.column("last_synced", .integer)
                t.column("is_editable", .integer).notNull().defaults(to: 0)
                t.column("created_at", .integer)
                t.column("updated_at", .integer)
            }

            // Dictionary entries
            try db.create(table: "dictionary_entries") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("key", .text).notNull()
                t.column("lemma", .text).notNull()
                t.column("transliteration", .text)
                t.column("pronunciation", .text)
                t.column("part_of_speech", .text)
                t.column("definition", .text)
                t.column("short_definition", .text)
                t.column("usage", .text)
                t.column("derivation", .text)
                t.column("references_json", .text)
                t.column("metadata_json", .text)
            }
            try db.create(index: "idx_dict_module", on: "dictionary_entries", columns: ["module_id"])
            try db.create(index: "idx_dict_key", on: "dictionary_entries", columns: ["key"])
            try db.create(index: "idx_dict_lemma", on: "dictionary_entries", columns: ["lemma"])

            // Commentary entries
            try db.create(table: "commentary_entries") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("verse_id", .integer).notNull()
                t.column("book", .integer).notNull()
                t.column("chapter", .integer).notNull()
                t.column("verse", .integer).notNull()
                t.column("heading", .text)
                t.column("content", .text).notNull()
                t.column("segments_json", .text)
            }
            try db.create(index: "idx_comm_module", on: "commentary_entries", columns: ["module_id"])
            try db.create(index: "idx_comm_verse", on: "commentary_entries", columns: ["verse_id"])
            try db.create(index: "idx_comm_chapter", on: "commentary_entries", columns: ["book", "chapter"])

            // Devotional entries
            try db.create(table: "devotional_entries") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("date", .text)
                t.column("tags", .text)
                t.column("title", .text).notNull()
                t.column("content", .text).notNull()
                t.column("verse_refs_json", .text)
                t.column("last_modified", .integer)
            }
            try db.create(index: "idx_dev_module", on: "devotional_entries", columns: ["module_id"])
            try db.create(index: "idx_dev_date", on: "devotional_entries", columns: ["date"])

            // Note entries
            try db.create(table: "note_entries") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("verse_id", .integer).notNull()
                t.column("book", .integer).notNull()
                t.column("chapter", .integer).notNull()
                t.column("verse", .integer).notNull()
                t.column("title", .text)
                t.column("content", .text).notNull()
                t.column("verse_refs_json", .text)
                t.column("last_modified", .integer)
            }
            try db.create(index: "idx_note_module", on: "note_entries", columns: ["module_id"])
            try db.create(index: "idx_note_verse", on: "note_entries", columns: ["verse_id"])
            try db.create(index: "idx_note_chapter", on: "note_entries", columns: ["book", "chapter"])

            // FTS5 virtual tables
            try db.execute(sql: """
                CREATE VIRTUAL TABLE dictionary_fts USING fts5(
                    lemma, definition, short_definition, usage,
                    content='dictionary_entries',
                    content_rowid='rowid'
                )
            """)

            try db.execute(sql: """
                CREATE VIRTUAL TABLE commentary_fts USING fts5(
                    heading, content,
                    content='commentary_entries',
                    content_rowid='rowid'
                )
            """)

            try db.execute(sql: """
                CREATE VIRTUAL TABLE devotional_fts USING fts5(
                    title, content, tags,
                    content='devotional_entries',
                    content_rowid='rowid'
                )
            """)

            try db.execute(sql: """
                CREATE VIRTUAL TABLE note_fts USING fts5(
                    title, content,
                    content='note_entries',
                    content_rowid='rowid'
                )
            """)

            // FTS triggers for dictionary_entries
            try db.execute(sql: """
                CREATE TRIGGER dictionary_fts_insert AFTER INSERT ON dictionary_entries BEGIN
                    INSERT INTO dictionary_fts(rowid, lemma, definition, short_definition, usage)
                    VALUES (new.rowid, new.lemma, new.definition, new.short_definition, new.usage);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER dictionary_fts_update AFTER UPDATE ON dictionary_entries BEGIN
                    UPDATE dictionary_fts SET
                        lemma = new.lemma,
                        definition = new.definition,
                        short_definition = new.short_definition,
                        usage = new.usage
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER dictionary_fts_delete AFTER DELETE ON dictionary_entries BEGIN
                    DELETE FROM dictionary_fts WHERE rowid = old.rowid;
                END
            """)

            // FTS triggers for commentary_entries
            try db.execute(sql: """
                CREATE TRIGGER commentary_fts_insert AFTER INSERT ON commentary_entries BEGIN
                    INSERT INTO commentary_fts(rowid, heading, content)
                    VALUES (new.rowid, new.heading, new.content);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER commentary_fts_update AFTER UPDATE ON commentary_entries BEGIN
                    UPDATE commentary_fts SET heading = new.heading, content = new.content
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER commentary_fts_delete AFTER DELETE ON commentary_entries BEGIN
                    DELETE FROM commentary_fts WHERE rowid = old.rowid;
                END
            """)

            // FTS triggers for devotional_entries
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_insert AFTER INSERT ON devotional_entries BEGIN
                    INSERT INTO devotional_fts(rowid, title, content, tags)
                    VALUES (new.rowid, new.title, new.content, new.tags);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_update AFTER UPDATE ON devotional_entries BEGIN
                    UPDATE devotional_fts SET title = new.title, content = new.content, tags = new.tags
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_delete AFTER DELETE ON devotional_entries BEGIN
                    DELETE FROM devotional_fts WHERE rowid = old.rowid;
                END
            """)

            // FTS triggers for note_entries
            try db.execute(sql: """
                CREATE TRIGGER note_fts_insert AFTER INSERT ON note_entries BEGIN
                    INSERT INTO note_fts(rowid, title, content)
                    VALUES (new.rowid, new.title, new.content);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER note_fts_update AFTER UPDATE ON note_entries BEGIN
                    UPDATE note_fts SET title = new.title, content = new.content
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER note_fts_delete AFTER DELETE ON note_entries BEGIN
                    DELETE FROM note_fts WHERE rowid = old.rowid;
                END
            """)
        }

        // Migration v2: Dictionary entries schema change for multiple senses
        migrator.registerMigration("v2") { db in
            // Drop old FTS triggers for dictionary
            try db.execute(sql: "DROP TRIGGER IF EXISTS dictionary_fts_insert")
            try db.execute(sql: "DROP TRIGGER IF EXISTS dictionary_fts_update")
            try db.execute(sql: "DROP TRIGGER IF EXISTS dictionary_fts_delete")

            // Create new dictionary_entries table with senses_json
            try db.execute(sql: """
                CREATE TABLE dictionary_entries_new (
                    id TEXT PRIMARY KEY,
                    module_id TEXT NOT NULL REFERENCES modules(id) ON DELETE CASCADE,
                    key TEXT NOT NULL,
                    lemma TEXT NOT NULL,
                    transliteration TEXT,
                    pronunciation TEXT,
                    senses_json TEXT,
                    metadata_json TEXT
                )
            """)

            // Migrate existing data: convert old columns to senses_json
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, module_id, key, lemma, transliteration, pronunciation,
                       part_of_speech, definition, short_definition, usage, derivation, references_json, metadata_json
                FROM dictionary_entries
            """)

            for row in rows {
                let id: String = row["id"]
                let moduleId: String = row["module_id"]
                let key: String = row["key"]
                let lemma: String = row["lemma"]
                let transliteration: String? = row["transliteration"]
                let pronunciation: String? = row["pronunciation"]
                let partOfSpeech: String? = row["part_of_speech"]
                let definition: String? = row["definition"]
                let shortDefinition: String? = row["short_definition"]
                let usage: String? = row["usage"]
                let derivation: String? = row["derivation"]
                let referencesJson: String? = row["references_json"]
                let metadataJson: String? = row["metadata_json"]

                // Build senses array from legacy fields
                var sensesJson: String? = nil
                if definition != nil || shortDefinition != nil || partOfSpeech != nil {
                    var senseDict: [String: Any] = [:]
                    if let pos = partOfSpeech { senseDict["partOfSpeech"] = pos }
                    if let def = definition { senseDict["definition"] = def }
                    if let shortDef = shortDefinition { senseDict["shortDefinition"] = shortDef }
                    if let usg = usage { senseDict["usage"] = usg }
                    if let deriv = derivation { senseDict["derivation"] = deriv }
                    // Convert integer references to VerseRef format { sv: verseId }
                    if let refsJsonStr = referencesJson,
                       let refsData = refsJsonStr.data(using: .utf8),
                       let refs = try? JSONSerialization.jsonObject(with: refsData) as? [Int] {
                        let verseRefs = refs.map { ["sv": $0] }
                        senseDict["references"] = verseRefs
                    }

                    let sensesArray = [senseDict]
                    if let jsonData = try? JSONSerialization.data(withJSONObject: sensesArray) {
                        sensesJson = String(data: jsonData, encoding: .utf8)
                    }
                }

                try db.execute(sql: """
                    INSERT INTO dictionary_entries_new (id, module_id, key, lemma, transliteration, pronunciation, senses_json, metadata_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, moduleId, key, lemma, transliteration, pronunciation, sensesJson, metadataJson])
            }

            // Drop old table and rename new one
            try db.execute(sql: "DROP TABLE dictionary_entries")
            try db.execute(sql: "ALTER TABLE dictionary_entries_new RENAME TO dictionary_entries")

            // Recreate indexes
            try db.create(index: "idx_dict_module", on: "dictionary_entries", columns: ["module_id"])
            try db.create(index: "idx_dict_key", on: "dictionary_entries", columns: ["key"])
            try db.create(index: "idx_dict_lemma", on: "dictionary_entries", columns: ["lemma"])

            // Drop and recreate FTS table
            try db.execute(sql: "DROP TABLE IF EXISTS dictionary_fts")
            try db.execute(sql: """
                CREATE VIRTUAL TABLE dictionary_fts USING fts5(
                    lemma, senses_json,
                    content='dictionary_entries',
                    content_rowid='rowid'
                )
            """)

            // Populate FTS table with existing data
            try db.execute(sql: """
                INSERT INTO dictionary_fts(rowid, lemma, senses_json)
                SELECT rowid, lemma, senses_json FROM dictionary_entries
            """)

            // Create new FTS triggers
            try db.execute(sql: """
                CREATE TRIGGER dictionary_fts_insert AFTER INSERT ON dictionary_entries BEGIN
                    INSERT INTO dictionary_fts(rowid, lemma, senses_json)
                    VALUES (new.rowid, new.lemma, new.senses_json);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER dictionary_fts_update AFTER UPDATE ON dictionary_entries BEGIN
                    UPDATE dictionary_fts SET
                        lemma = new.lemma,
                        senses_json = new.senses_json
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER dictionary_fts_delete AFTER DELETE ON dictionary_entries BEGIN
                    DELETE FROM dictionary_fts WHERE rowid = old.rowid;
                END
            """)
        }

        // Migration v3: Add key_type column to modules and clear file hashes to force re-sync
        migrator.registerMigration("v3") { db in
            try db.alter(table: "modules") { t in
                t.add(column: "key_type", .text)
            }
            // Clear file hashes to force re-import on next sync
            try db.execute(sql: "UPDATE modules SET file_hash = NULL WHERE type = 'dictionary'")
        }

        // Migration v4: New commentary schema with hierarchical structure and annotations
        migrator.registerMigration("v4") { db in
            // Drop old commentary tables and triggers
            try db.execute(sql: "DROP TRIGGER IF EXISTS commentary_fts_insert")
            try db.execute(sql: "DROP TRIGGER IF EXISTS commentary_fts_update")
            try db.execute(sql: "DROP TRIGGER IF EXISTS commentary_fts_delete")
            try db.execute(sql: "DROP TABLE IF EXISTS commentary_fts")
            try db.execute(sql: "DROP TABLE IF EXISTS commentary_entries")

            // Create commentary_books table for book-level metadata
            try db.create(table: "commentary_books") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("book_number", .integer).notNull()
                t.column("series_full", .text)      // Full series name (e.g., "New International Commentary")
                t.column("series_abbrev", .text)    // Abbreviated series name (e.g., "NIC")
                t.column("title", .text)
                t.column("author", .text)
                t.column("editor", .text)
                t.column("publisher", .text)
                t.column("year", .integer)
                t.column("abbreviations_json", .text)
                t.column("front_matter_json", .text)
                t.column("indices_json", .text)
            }
            try db.create(index: "idx_comm_books_module", on: "commentary_books", columns: ["module_id"])
            try db.create(index: "idx_comm_books_book", on: "commentary_books", columns: ["book_number"])
            try db.create(index: "idx_comm_books_series", on: "commentary_books", columns: ["series_full"])

            // Create commentary_units table for all content units (sections, pericopae, verses)
            try db.create(table: "commentary_units") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("book", .integer).notNull()
                t.column("chapter", .integer)
                t.column("sv", .integer).notNull()          // Start verse (BBCCCVVV)
                t.column("ev", .integer)                     // End verse (BBCCCVVV)
                t.column("unit_type", .text).notNull()       // 'section', 'pericope', 'verse'
                t.column("level", .integer).notNull().defaults(to: 1)
                t.column("parent_id", .text)
                t.column("title", .text)
                t.column("suffix", .text)                    // For partial verses: 'a', 'b'
                t.column("introduction_json", .text)
                t.column("translation_json", .text)
                t.column("commentary_json", .text)
                t.column("footnotes_json", .text)
                t.column("search_text", .text).notNull()
                t.column("order_index", .integer).notNull().defaults(to: 0)
            }
            try db.create(index: "idx_comm_units_module", on: "commentary_units", columns: ["module_id"])
            try db.create(index: "idx_comm_units_verse", on: "commentary_units", columns: ["sv", "ev"])
            try db.create(index: "idx_comm_units_book_chapter", on: "commentary_units", columns: ["book", "chapter"])
            try db.create(index: "idx_comm_units_parent", on: "commentary_units", columns: ["parent_id"])
            try db.create(index: "idx_comm_units_type", on: "commentary_units", columns: ["unit_type"])

            // Create FTS5 virtual table for commentary search
            try db.execute(sql: """
                CREATE VIRTUAL TABLE commentary_units_fts USING fts5(
                    title, search_text,
                    content='commentary_units',
                    content_rowid='rowid'
                )
            """)

            // FTS triggers for commentary_units
            try db.execute(sql: """
                CREATE TRIGGER commentary_units_fts_insert AFTER INSERT ON commentary_units BEGIN
                    INSERT INTO commentary_units_fts(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER commentary_units_fts_update AFTER UPDATE ON commentary_units BEGIN
                    UPDATE commentary_units_fts SET
                        title = new.title,
                        search_text = new.search_text
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER commentary_units_fts_delete AFTER DELETE ON commentary_units BEGIN
                    DELETE FROM commentary_units_fts WHERE rowid = old.rowid;
                END
            """)

            // Clear file hashes for commentary modules to force re-import
            try db.execute(sql: "UPDATE modules SET file_hash = NULL WHERE type = 'commentary'")
        }

        migrator.registerMigration("v5") { db in
            // Add series fields to modules table for dictionary series grouping
            try db.alter(table: "modules") { t in
                t.add(column: "series_full", .text)
                t.add(column: "series_abbrev", .text)
            }
            // Create index for efficient series lookups
            try db.create(index: "idx_modules_series", on: "modules", columns: ["series_full"])
            // Clear file hashes for dictionary modules to force re-import with series info
            try db.execute(sql: "UPDATE modules SET file_hash = NULL WHERE type = 'dictionary'")
        }

        migrator.registerMigration("v6") { db in
            // Force re-import of dictionary modules to pick up series info
            // (in case v5 ran before the file_hash clearing was added)
            try db.execute(sql: "UPDATE modules SET file_hash = NULL WHERE type = 'dictionary'")
        }

        migrator.registerMigration("v7") { db in
            // Force re-import of dictionary modules after SQLite import fix
            // Now reads series_full/series_abbrev from module_metadata table
            try db.execute(sql: "UPDATE modules SET file_hash = NULL WHERE type = 'dictionary'")
        }

        // Migration v8: Enhanced notes schema with footnotes and search_text
        migrator.registerMigration("v8") { db in
            // Add new columns to note_entries for footnotes and combined search text
            try db.alter(table: "note_entries") { t in
                t.add(column: "footnotes_json", .text)  // JSON array of footnotes
                t.add(column: "search_text", .text)     // Combined text for FTS (content + footnotes)
            }

            // Populate search_text from existing content for backward compatibility
            try db.execute(sql: """
                UPDATE note_entries SET search_text = content
            """)

            // Drop old FTS triggers for notes
            try db.execute(sql: "DROP TRIGGER IF EXISTS note_fts_insert")
            try db.execute(sql: "DROP TRIGGER IF EXISTS note_fts_update")
            try db.execute(sql: "DROP TRIGGER IF EXISTS note_fts_delete")

            // Drop and recreate note_fts to use search_text instead of content
            try db.execute(sql: "DROP TABLE IF EXISTS note_fts")
            try db.execute(sql: """
                CREATE VIRTUAL TABLE note_fts USING fts5(
                    title, search_text,
                    content='note_entries',
                    content_rowid='rowid'
                )
            """)

            // Repopulate FTS index
            try db.execute(sql: """
                INSERT INTO note_fts(rowid, title, search_text)
                SELECT rowid, title, search_text FROM note_entries
            """)

            // Create new FTS triggers
            try db.execute(sql: """
                CREATE TRIGGER note_fts_insert AFTER INSERT ON note_entries BEGIN
                    INSERT INTO note_fts(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER note_fts_update AFTER UPDATE ON note_entries BEGIN
                    UPDATE note_fts SET title = new.title, search_text = new.search_text
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER note_fts_delete AFTER DELETE ON note_entries BEGIN
                    DELETE FROM note_fts WHERE rowid = old.rowid;
                END
            """)
        }

        // Migration v9: Translation tables with GRDB support
        migrator.registerMigration("v9") { db in
            // Create translations table (metadata)
            try db.create(table: "translations") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("abbreviation", .text).notNull()
                t.column("description", .text)
                t.column("language", .text).notNull()
                t.column("language_name", .text)
                t.column("text_direction", .text).notNull().defaults(to: "ltr")
                t.column("translation_philosophy", .text)
                t.column("year", .integer)
                t.column("publisher", .text)
                t.column("copyright", .text)
                t.column("copyright_year", .integer)
                t.column("license", .text)
                t.column("source_texts_json", .text)
                t.column("features_json", .text)
                t.column("versification", .text).defaults(to: "standard")
                t.column("file_path", .text)
                t.column("file_hash", .text)
                t.column("last_synced", .integer)
                t.column("is_bundled", .integer).notNull().defaults(to: 0)
                t.column("created_at", .integer)
                t.column("updated_at", .integer)
            }
            try db.create(index: "idx_translations_language", on: "translations", columns: ["language"])
            try db.create(index: "idx_translations_bundled", on: "translations", columns: ["is_bundled"])

            // Create translation_books table (book metadata per translation)
            try db.create(table: "translation_books") { t in
                t.column("id", .text).primaryKey()
                t.column("translation_id", .text).notNull().references("translations", onDelete: .cascade)
                t.column("book_number", .integer).notNull()
                t.column("book_id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("testament", .text).notNull()
                t.column("chapter_count", .integer).notNull()
                t.uniqueKey(["translation_id", "book_number"])
            }
            try db.create(index: "idx_trans_books_translation", on: "translation_books", columns: ["translation_id"])
            try db.create(index: "idx_trans_books_number", on: "translation_books", columns: ["book_number"])

            // Create translation_verses table
            try db.create(table: "translation_verses") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("translation_id", .text).notNull().references("translations", onDelete: .cascade)
                t.column("ref", .integer).notNull()
                t.column("book", .integer).notNull()
                t.column("chapter", .integer).notNull()
                t.column("verse", .integer).notNull()
                t.column("text", .text).notNull()
                t.column("annotations_json", .text)
                t.column("footnotes_json", .text)
                t.column("footnote_refs_json", .text)
                t.column("paragraph", .integer).defaults(to: 0)
                t.column("poetry_json", .text)
                t.uniqueKey(["translation_id", "ref"])
            }
            try db.create(index: "idx_verses_translation", on: "translation_verses", columns: ["translation_id"])
            try db.create(index: "idx_verses_ref", on: "translation_verses", columns: ["ref"])
            try db.create(index: "idx_verses_book_chapter", on: "translation_verses", columns: ["translation_id", "book", "chapter"])

            // Create translation_headings table
            try db.create(table: "translation_headings") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("translation_id", .text).notNull().references("translations", onDelete: .cascade)
                t.column("book", .integer).notNull()
                t.column("chapter", .integer).notNull()
                t.column("before_verse", .integer).notNull()
                t.column("level", .integer).notNull().defaults(to: 1)
                t.column("text", .text).notNull()
            }
            try db.create(index: "idx_headings_chapter", on: "translation_headings", columns: ["translation_id", "book", "chapter"])

            // Create FTS5 virtual table for verse search
            try db.execute(sql: """
                CREATE VIRTUAL TABLE translation_verses_fts USING fts5(
                    text,
                    content='translation_verses',
                    content_rowid='id',
                    tokenize='unicode61 remove_diacritics 2'
                )
            """)

            // FTS triggers for translation_verses
            try db.execute(sql: """
                CREATE TRIGGER translation_verses_fts_insert AFTER INSERT ON translation_verses BEGIN
                    INSERT INTO translation_verses_fts(rowid, text)
                    VALUES (new.id, new.text);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER translation_verses_fts_update AFTER UPDATE ON translation_verses BEGIN
                    UPDATE translation_verses_fts SET text = new.text
                    WHERE rowid = new.id;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER translation_verses_fts_delete AFTER DELETE ON translation_verses BEGIN
                    DELETE FROM translation_verses_fts WHERE rowid = old.id;
                END
            """)
        }

        // Migration v10: Reading plans tables
        migrator.registerMigration("v10") { db in
            // Create plans table (metadata)
            try db.create(table: "plans") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("author", .text)
                t.column("full_description", .text)
                t.column("duration", .integer)           // Number of days (typically 366)
                t.column("readings_per_day", .integer)   // Typical readings per day
                t.column("file_path", .text)
                t.column("file_hash", .text)
                t.column("last_synced", .integer)
                t.column("created_at", .integer)
                t.column("updated_at", .integer)
            }

            // Create plan_days table
            try db.create(table: "plan_days") { t in
                t.column("plan_id", .text).notNull().references("plans", onDelete: .cascade)
                t.column("day", .integer).notNull()
                t.column("readings_json", .text)  // JSON array of readings [{sv:..., ev:...}]
                t.primaryKey(["plan_id", "day"])
            }
            try db.create(index: "idx_plan_days_plan", on: "plan_days", columns: ["plan_id"])
        }

        // Migration v11: Rename bible-notes module to notes
        migrator.registerMigration("v11") { db in
            // Check if bible-notes module exists
            let oldModuleExists = try Row.fetchOne(db, sql: "SELECT 1 FROM modules WHERE id = 'bible-notes'") != nil

            if oldModuleExists {
                // Check if new "notes" module already exists
                let newModuleExists = try Row.fetchOne(db, sql: "SELECT 1 FROM modules WHERE id = 'notes'") != nil

                if newModuleExists {
                    // Both exist - migrate entries from bible-notes to notes, then delete old module
                    try db.execute(sql: "UPDATE note_entries SET module_id = 'notes' WHERE module_id = 'bible-notes'")
                    try db.execute(sql: "DELETE FROM modules WHERE id = 'bible-notes'")
                } else {
                    // Only old exists - update note_entries first (disable FK temporarily), then rename module
                    try db.execute(sql: "PRAGMA foreign_keys = OFF")
                    try db.execute(sql: "UPDATE note_entries SET module_id = 'notes' WHERE module_id = 'bible-notes'")
                    try db.execute(sql: "UPDATE modules SET id = 'notes', name = 'Notes', file_path = 'notes.json' WHERE id = 'bible-notes'")
                    try db.execute(sql: "PRAGMA foreign_keys = ON")
                }
            }
        }

        // Migration v12: Commentary series table and series_id in modules
        migrator.registerMigration("v12") { db in
            // Create commentary_series table for series-level metadata
            try db.create(table: "commentary_series") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("abbreviation", .text).notNull()
                t.column("description", .text)
                t.column("editor", .text)
                t.column("publisher", .text)
                t.column("testament", .text)            // "OT", "NT", or "both"
                t.column("language", .text)
                t.column("website", .text)
                t.column("editor_preface_json", .text)  // Editor's preface as AnnotatedText JSON
                t.column("introduction_json", .text)    // Series introduction as AnnotatedText JSON
                t.column("abbreviations_json", .text)   // Series-wide abbreviations JSON array
                t.column("bibliography_json", .text)    // Series bibliography JSON array
                t.column("volumes_json", .text)         // List of volumes in series JSON array
            }

            // Add series_id column to modules table (FK to commentary_series)
            try db.alter(table: "modules") { t in
                t.add(column: "series_id", .text).references("commentary_series", onDelete: .setNull)
            }

            // Create index for efficient series lookups on commentary modules
            try db.create(index: "idx_modules_series_id", on: "modules", columns: ["series_id"])
        }

        // Migration v13: Enhanced devotional schema for user-editable devotionals
        migrator.registerMigration("v13") { db in
            // Drop old FTS triggers for devotionals
            try db.execute(sql: "DROP TRIGGER IF EXISTS devotional_fts_insert")
            try db.execute(sql: "DROP TRIGGER IF EXISTS devotional_fts_update")
            try db.execute(sql: "DROP TRIGGER IF EXISTS devotional_fts_delete")

            // Drop old FTS table
            try db.execute(sql: "DROP TABLE IF EXISTS devotional_fts")

            // Check if old table has month_day column (legacy) or date column (current)
            let columns = try db.columns(in: "devotional_entries")
            let columnNames = Set(columns.map { $0.name })
            let hasMonthDay = columnNames.contains("month_day")
            let hasContentJson = columnNames.contains("content_json")

            // Create new devotional_entries table with full schema
            try db.execute(sql: """
                CREATE TABLE devotional_entries_new (
                    id TEXT PRIMARY KEY,
                    module_id TEXT NOT NULL REFERENCES modules(id) ON DELETE CASCADE,
                    title TEXT NOT NULL,
                    subtitle TEXT,
                    author TEXT,
                    date TEXT,
                    tags TEXT,
                    category TEXT,
                    series_id TEXT,
                    series_name TEXT,
                    series_order INTEGER,
                    key_scriptures_json TEXT,
                    summary_json TEXT,
                    content_json TEXT NOT NULL,
                    footnotes_json TEXT,
                    related_ids TEXT,
                    created INTEGER,
                    last_modified INTEGER,
                    search_text TEXT
                )
            """)

            // Migrate existing data from old table based on schema
            if hasMonthDay {
                // Legacy schema: month_day -> date, content -> content_json
                try db.execute(sql: """
                    INSERT INTO devotional_entries_new (id, module_id, title, date, tags, content_json, last_modified, search_text)
                    SELECT id, module_id, title, month_day, tags, content, last_modified, content
                    FROM devotional_entries
                """)
            } else if hasContentJson {
                // Already has new schema, copy as-is
                try db.execute(sql: """
                    INSERT INTO devotional_entries_new (id, module_id, title, date, tags, content_json, last_modified, search_text)
                    SELECT id, module_id, title, date, tags, content_json, last_modified, search_text
                    FROM devotional_entries
                """)
            } else {
                // Current schema: date exists, content -> content_json
                try db.execute(sql: """
                    INSERT INTO devotional_entries_new (id, module_id, title, date, tags, content_json, last_modified, search_text)
                    SELECT id, module_id, title, date, tags, content, last_modified, content
                    FROM devotional_entries
                """)
            }

            // Drop old table and rename new one
            try db.execute(sql: "DROP TABLE devotional_entries")
            try db.execute(sql: "ALTER TABLE devotional_entries_new RENAME TO devotional_entries")

            // Recreate indexes
            try db.create(index: "idx_dev_module", on: "devotional_entries", columns: ["module_id"])
            try db.create(index: "idx_dev_date", on: "devotional_entries", columns: ["date"])
            try db.create(index: "idx_dev_category", on: "devotional_entries", columns: ["category"])
            try db.create(index: "idx_dev_series", on: "devotional_entries", columns: ["series_id"])

            // Create new FTS5 virtual table (title + search_text for manageable index size)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE devotional_entries_fts USING fts5(
                    title, search_text,
                    content='devotional_entries',
                    content_rowid='rowid'
                )
            """)

            // Populate FTS table with existing data
            try db.execute(sql: """
                INSERT INTO devotional_entries_fts(rowid, title, search_text)
                SELECT rowid, title, search_text FROM devotional_entries
            """)

            // Create new FTS triggers
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_insert AFTER INSERT ON devotional_entries BEGIN
                    INSERT INTO devotional_entries_fts(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_update AFTER UPDATE ON devotional_entries BEGIN
                    UPDATE devotional_entries_fts SET
                        title = new.title,
                        search_text = new.search_text
                    WHERE rowid = new.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_delete AFTER DELETE ON devotional_entries BEGIN
                    DELETE FROM devotional_entries_fts WHERE rowid = old.rowid;
                END
            """)
        }

        // v14: Fix FTS table - remove external content mode to prevent corruption
        // External content FTS tables can get out of sync and cause corruption
        migrator.registerMigration("v14") { db in
            // Check if the problematic FTS table exists
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name='devotional_entries_fts'")
            guard !tables.isEmpty else { return }

            print("[ModuleDatabase] v14: Rebuilding FTS table without external content mode")

            // Drop old triggers
            try db.execute(sql: "DROP TRIGGER IF EXISTS devotional_fts_insert")
            try db.execute(sql: "DROP TRIGGER IF EXISTS devotional_fts_update")
            try db.execute(sql: "DROP TRIGGER IF EXISTS devotional_fts_delete")

            // Drop old FTS table
            try db.execute(sql: "DROP TABLE IF EXISTS devotional_entries_fts")

            // Create new self-contained FTS table (stores its own content)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS devotional_entries_fts USING fts5(
                    id UNINDEXED,
                    title,
                    search_text
                )
            """)

            // Populate from existing data
            try db.execute(sql: """
                INSERT INTO devotional_entries_fts(id, title, search_text)
                SELECT id, title, search_text FROM devotional_entries
            """)

            // Create triggers that use id instead of rowid
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_insert AFTER INSERT ON devotional_entries BEGIN
                    INSERT INTO devotional_entries_fts(id, title, search_text)
                    VALUES (new.id, new.title, new.search_text);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_update AFTER UPDATE ON devotional_entries BEGIN
                    UPDATE devotional_entries_fts SET
                        title = new.title,
                        search_text = new.search_text
                    WHERE id = new.id;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER devotional_fts_delete AFTER DELETE ON devotional_entries BEGIN
                    DELETE FROM devotional_entries_fts WHERE id = old.id;
                END
            """)
        }

        // v15: Add recordChangeTag for CloudKit sync
        migrator.registerMigration("v15") { db in
            // Add record_change_tag column to note_entries
            let noteColumns = try db.columns(in: "note_entries")
            if !noteColumns.contains(where: { $0.name == "record_change_tag" }) {
                try db.execute(sql: "ALTER TABLE note_entries ADD COLUMN record_change_tag TEXT")
            }

            // Add record_change_tag column to devotional_entries
            let devotionalColumns = try db.columns(in: "devotional_entries")
            if !devotionalColumns.contains(where: { $0.name == "record_change_tag" }) {
                try db.execute(sql: "ALTER TABLE devotional_entries ADD COLUMN record_change_tag TEXT")
            }
        }

        // v16: Add publication and subscription tables for devotional sharing
        migrator.registerMigration("v16") { db in
            // Publications (owner side) - tracks feeds that user publishes
            try db.create(table: "devotional_publications", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("filter_type", .text).notNull()  // 'tag', 'category', 'all'
                t.column("filter_values", .text)          // Comma-separated
                t.column("module_id", .text).notNull()
                t.column("last_published", .integer)
                t.column("subscriber_count", .integer)
            }

            // Subscriptions (subscriber side) - tracks feeds user subscribes to
            try db.create(table: "devotional_subscriptions", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("publication_id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("url", .text).notNull()
                t.column("storage_type", .text).notNull()  // 'icloud', 'webdav'
                t.column("last_synced", .integer)
                t.column("last_remote_version", .integer)
                t.column("is_enabled", .integer).notNull().defaults(to: 1)
            }

            // Add subscription_id and is_read_only columns to devotional_entries
            let columns = try db.columns(in: "devotional_entries")
            if !columns.contains(where: { $0.name == "subscription_id" }) {
                try db.execute(sql: "ALTER TABLE devotional_entries ADD COLUMN subscription_id TEXT")
            }
            if !columns.contains(where: { $0.name == "is_read_only" }) {
                try db.execute(sql: "ALTER TABLE devotional_entries ADD COLUMN is_read_only INTEGER DEFAULT 0")
            }

            // Index for subscription lookups
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_devotional_subscription
                ON devotional_entries(subscription_id)
            """)
        }

        // v17: Add devotional_media table for embedded images and audio
        migrator.registerMigration("v17") { db in
            try db.create(table: "devotional_media", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("devotional_id", .text).notNull()
                t.column("module_id", .text).notNull()
                t.column("type", .text).notNull()           // 'image' or 'audio'
                t.column("filename", .text).notNull()
                t.column("mime_type", .text).notNull()
                t.column("size", .integer)
                t.column("width", .integer)                 // Images only
                t.column("height", .integer)                // Images only
                t.column("duration", .double)               // Audio only (seconds)
                t.column("waveform_json", .text)            // Audio only (JSON array of floats)
                t.column("transcription", .text)            // Audio only
                t.column("alt_text", .text)                 // Images only (accessibility)
                t.column("created", .integer)

                t.foreignKey(["devotional_id"], references: "devotional_entries", columns: ["id"], onDelete: .cascade)
                t.foreignKey(["module_id"], references: "modules", columns: ["id"], onDelete: .cascade)
            }

            try db.create(index: "idx_devotional_media_devotional", on: "devotional_media", columns: ["devotional_id"])
            try db.create(index: "idx_devotional_media_module", on: "devotional_media", columns: ["module_id"])

            // Add media_json column to devotional_entries for inline media references
            let columns = try db.columns(in: "devotional_entries")
            if !columns.contains(where: { $0.name == "media_json" }) {
                try db.execute(sql: "ALTER TABLE devotional_entries ADD COLUMN media_json TEXT")
            }
        }

        // v18: Highlight sets and highlights tables
        migrator.registerMigration("v18") { db in
            // Create highlight_sets table for set metadata
            try db.create(table: "highlight_sets", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("translation_id", .text).notNull()  // The translation this set belongs to
                t.column("created", .integer).notNull()
                t.column("last_modified", .integer).notNull()
            }
            try db.create(index: "idx_highlight_sets_module", on: "highlight_sets", columns: ["module_id"])
            try db.create(index: "idx_highlight_sets_translation", on: "highlight_sets", columns: ["translation_id"])

            // Create highlights table for individual highlights
            try db.create(table: "highlights", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("set_id", .text).notNull().references("highlight_sets", onDelete: .cascade)
                t.column("ref", .integer).notNull()          // BBCCCVVV verse reference
                t.column("sc", .integer).notNull()           // Start character offset
                t.column("ec", .integer).notNull()           // End character offset
                t.column("style", .integer).notNull().defaults(to: 0)  // 0=highlight, 1=underline solid, etc.
                t.column("color", .text)                      // Hex color (nil = default yellow)
            }
            try db.create(index: "idx_highlights_set", on: "highlights", columns: ["set_id"])
            try db.create(index: "idx_highlights_ref", on: "highlights", columns: ["ref"])
            try db.create(index: "idx_highlights_set_ref", on: "highlights", columns: ["set_id", "ref"])
        }

        // v19: Rename month_day column to date in devotional_entries
        migrator.registerMigration("v19") { db in
            // Check if month_day column exists (only for existing databases)
            let columns = try db.columns(in: "devotional_entries")
            let hasMonthDay = columns.contains { $0.name == "month_day" }

            guard hasMonthDay else {
                // Column already named 'date' (new database), nothing to do
                return
            }

            try db.rename(table: "devotional_entries", to: "devotional_entries_old")
            try db.create(table: "devotional_entries") { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("modules", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("subtitle", .text)
                t.column("author", .text)
                t.column("date", .text)
                t.column("tags", .text)
                t.column("category", .text)
                t.column("series_id", .text)
                t.column("series_name", .text)
                t.column("series_order", .integer)
                t.column("key_scriptures_json", .text)
                t.column("summary_json", .text)
                t.column("content_json", .text).notNull()
                t.column("footnotes_json", .text)
                t.column("related_ids", .text)
                t.column("created", .integer).notNull()
                t.column("last_modified", .integer)
                t.column("search_text", .text)
                t.column("record_change_tag", .text)
                t.column("subscription_id", .text)
                t.column("is_read_only", .integer)
                t.column("media_json", .text)
            }
            // Copy data from old table, mapping month_day to date
            // Note: media_json may not exist in old table, so we use NULL
            try db.execute(sql: """
                INSERT INTO devotional_entries (
                    id, module_id, title, subtitle, author, date, tags, category,
                    series_id, series_name, series_order, key_scriptures_json, summary_json,
                    content_json, footnotes_json, related_ids, created, last_modified,
                    search_text, record_change_tag, subscription_id, is_read_only, media_json
                )
                SELECT
                    id, module_id, title, subtitle, author, month_day, tags, category,
                    series_id, series_name, series_order, key_scriptures_json, summary_json,
                    content_json, footnotes_json, related_ids, created, last_modified,
                    search_text, record_change_tag, subscription_id, is_read_only, NULL
                FROM devotional_entries_old
            """)
            try db.drop(table: "devotional_entries_old")
            try db.create(index: "idx_dev_module", on: "devotional_entries", columns: ["module_id"], ifNotExists: true)
            try db.create(index: "idx_dev_date", on: "devotional_entries", columns: ["date"], ifNotExists: true)
        }

        // v20: Add media_json column to devotional_entries (for databases that ran v19 before this column was added)
        migrator.registerMigration("v20") { db in
            let columns = try db.columns(in: "devotional_entries")
            let hasMediaJson = columns.contains { $0.name == "media_json" }

            guard !hasMediaJson else {
                // Column already exists, nothing to do
                return
            }

            try db.alter(table: "devotional_entries") { t in
                t.add(column: "media_json", .text)
            }
        }

        // v21: Quiz modules tables
        migrator.registerMigration("v21") { db in
            try db.create(table: "quiz_modules", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("plan_id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("questions_per_reading", .integer).notNull().defaults(to: 0)
                t.column("age_groups_json", .text)
            }

            try db.create(table: "quiz_questions", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("quiz_module_id", .text).notNull().references("quiz_modules", onDelete: .cascade)
                t.column("day", .integer).notNull()
                t.column("sv", .integer).notNull()
                t.column("ev", .integer).notNull()
                t.column("age_group", .text).notNull()
                t.column("question_index", .integer).notNull()
                t.column("question_json", .text).notNull()
                t.column("answer_json", .text).notNull()
                t.column("theme", .text).notNull()
                t.column("christ_focused", .boolean).notNull().defaults(to: false)
                t.column("references_json", .text)
                t.column("cross_references_json", .text)
            }

            try db.create(index: "idx_quiz_questions_module_day", on: "quiz_questions", columns: ["quiz_module_id", "day"])
            try db.create(index: "idx_quiz_questions_module_age", on: "quiz_questions", columns: ["quiz_module_id", "age_group"])
        }

        // v22: Highlight themes table for color+style meaning associations
        migrator.registerMigration("v22") { db in
            try db.create(table: "highlight_themes", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()  // Composite: {setId}_{color}_{style}
                t.column("set_id", .text).notNull().references("highlight_sets", onDelete: .cascade)
                t.column("color", .text).notNull()  // Hex color code
                t.column("style", .integer).notNull()  // 0=highlight, 1=underlineSolid, etc.
                t.column("name", .text).notNull()  // Short theme name
                t.column("description", .text)  // Optional longer description
            }
            try db.create(index: "idx_highlight_themes_set", on: "highlight_themes", columns: ["set_id"])
            try db.create(index: "idx_highlight_themes_color_style", on: "highlight_themes", columns: ["color", "style"])
        }

        // v23: Hierarchical long-form book modules
        migrator.registerMigration("v23") { db in
            try db.create(table: "book_modules", ifNotExists: true) { t in
                t.column("id", .text).primaryKey().references("modules", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("subtitle", .text)
                t.column("description", .text)
                t.column("author", .text)
                t.column("editor", .text)
                t.column("publisher", .text)
                t.column("year", .integer)
                t.column("edition", .text)
                t.column("isbn", .text)
                t.column("language", .text).notNull()
                t.column("text_direction", .text).notNull().defaults(to: "ltr")
                t.column("copyright", .text)
                t.column("license", .text)
                t.column("version", .text)
                t.column("schema_version", .text).notNull()
                t.column("tags_json", .text)
                t.column("cover_media_id", .text)
                t.column("is_editable", .integer).notNull().defaults(to: 0)
                t.column("created", .integer)
                t.column("last_modified", .integer)
                t.column("footnotes_json", .text)
                t.column("media_json", .text)
            }

            try db.create(table: "book_sections", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("module_id", .text).notNull().references("book_modules", onDelete: .cascade)
                t.column("section_id", .text).notNull()
                t.column("parent_id", .text).references("book_sections", onDelete: .cascade)
                t.column("section_type", .text).notNull()
                t.column("number", .text)
                t.column("title", .text).notNull()
                t.column("subtitle", .text)
                t.column("depth", .integer).notNull()
                t.column("order_index", .integer).notNull()
                t.column("key_scriptures_json", .text)
                t.column("content_json", .text).notNull()
                t.column("search_text", .text).notNull().defaults(to: "")
                t.uniqueKey(["module_id", "section_id"])
            }
            try db.create(index: "idx_book_sections_module", on: "book_sections", columns: ["module_id"])
            try db.create(index: "idx_book_sections_parent", on: "book_sections", columns: ["parent_id", "order_index"])
            try db.create(index: "idx_book_sections_type", on: "book_sections", columns: ["module_id", "section_type"])

            try db.execute(sql: """
                CREATE VIRTUAL TABLE book_sections_fts USING fts5(
                    title,
                    search_text,
                    content='book_sections',
                    content_rowid='rowid'
                )
                """)
            try db.execute(sql: """
                CREATE TRIGGER book_sections_fts_insert AFTER INSERT ON book_sections BEGIN
                    INSERT INTO book_sections_fts(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER book_sections_fts_delete AFTER DELETE ON book_sections BEGIN
                    INSERT INTO book_sections_fts(book_sections_fts, rowid, title, search_text)
                    VALUES ('delete', old.rowid, old.title, old.search_text);
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER book_sections_fts_update AFTER UPDATE ON book_sections BEGIN
                    INSERT INTO book_sections_fts(book_sections_fts, rowid, title, search_text)
                    VALUES ('delete', old.rowid, old.title, old.search_text);
                    INSERT INTO book_sections_fts(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END
                """)
        }

        // This record is local to the module database so the wipe can remove
        // it in the same transaction as the syncable content.
        migrator.registerMigration("v24_backend_transition") { db in
            try db.create(table: "sync_backend_transition") { t in
                t.column("id", .integer).primaryKey()
                t.column("previous_settings_json", .text).notNull()
            }
        }

        migrator.registerMigration("v25_pending_module_conflicts") { db in
            try db.create(table: "sync_pending_module_conflicts") { t in
                t.column("module_id", .text).notNull()
                t.column("type", .text).notNull()
                t.column("entry_key", .text).notNull()
                t.column("payload", .blob).notNull()
                t.primaryKey(["module_id", "type", "entry_key"])
            }
            // Older builds could acknowledge a remote hash while keeping its
            // equal-timestamp conflict only in memory. Re-read editable
            // modules once so those conflicts can enter the durable table.
            try db.execute(sql: """
                UPDATE modules SET file_hash = NULL, last_synced = NULL
                WHERE type IN ('notes', 'devotional')
                """)
        }

        migrator.registerMigration("v26_pending_module_publications") { db in
            try db.create(table: "sync_pending_module_publications") { t in
                t.column("module_id", .text).primaryKey()
                t.column("type", .text).notNull()
            }
        }

        // The search indexes' delete and update triggers removed rows in a way
        // an external-content index cannot act on, so every row ever replaced
        // stayed indexed. Triggers only: the indexes themselves are rebuilt by
        // `SearchIndexRepair`, off the launch path, because one of them had
        // grown to gigabytes.
        migrator.registerMigration("v27_search_index_delete_triggers") { db in
            try ExternalContentSearchIndex.installTriggers(in: db)
        }

        // Design B keeps each module as its own file on the server, and needs
        // to know per file what this device last installed and last uploaded:
        // whether to upload is this device's export compared with its own
        // last upload, never with the server's bytes.
        migrator.registerMigration("v28_sync_file_records") { db in
            // Per sync endpoint: revisions are the provider's, and a switch
            // of provider must start from nothing, not from "already uploaded".
            try db.execute(sql: """
                CREATE TABLE sync_file_records (
                    source TEXT NOT NULL,
                    path TEXT NOT NULL,
                    last_revision TEXT,
                    uploaded_digest TEXT,
                    updated_at INTEGER NOT NULL,
                    PRIMARY KEY (source, path)
                )
                """)
            try db.execute(sql: """
                CREATE TABLE sync_pending_manifest_changes (
                    source TEXT NOT NULL,
                    path TEXT NOT NULL,
                    change TEXT NOT NULL,
                    revision TEXT,
                    replacing TEXT,
                    at INTEGER NOT NULL,
                    PRIMARY KEY (source, path)
                )
                """)
        }

        // When each note, writing or highlight was last saved here and when
        // it was deleted, in the shape the Mac keeps. Sync merges content as
        // a union, so without this a deletion here is undone by the next
        // copy that still has the item.
        migrator.registerMigration("v29_personal_sync_ledger") { db in
            try db.execute(sql: """
                CREATE TABLE personal_sync_ledger (
                    kind TEXT NOT NULL,
                    item_key TEXT NOT NULL,
                    present_since INTEGER,
                    deleted_at INTEGER,
                    PRIMARY KEY (kind, item_key)
                )
                """)
        }

        // v30: The pass engine is core's, and keeps a write the bundle has not
        // named yet apart from what was installed: only a bundle naming that
        // very revision confirms it.
        migrator.registerMigration("v30_sync_pending_revision") { db in
            try db.execute(sql: "ALTER TABLE sync_file_records ADD COLUMN pending_revision TEXT")
        }

        // v31: A user dictionary is searched by its definitions as plain text,
        // as the bundled ones are, not by the JSON they are stored in, whose
        // field names matched every entry. Rebuilt here on lemmas alone, which
        // is quick; the text is filled in off the launch path
        // (`SearchIndexMaintenance`), each row's index entry following it.
        migrator.registerMigration("v31_dictionary_search_text") { db in
            guard try db.tableExists("dictionary_entries") else { return }
            if try !db.columns(in: "dictionary_entries").contains(where: { $0.name == "search_text" }) {
                try db.execute(sql: "ALTER TABLE dictionary_entries ADD COLUMN search_text TEXT")
            }
            let index = ExternalContentSearchIndex.dictionary
            for suffix in ["insert", "update", "delete"] {
                try db.execute(sql: "DROP TRIGGER IF EXISTS \(index.name)_\(suffix)")
            }
            try db.execute(sql: "DROP TABLE IF EXISTS \(index.name)")
            try db.execute(sql: index.createIndexSQL(named: index.name))
            try db.execute(sql: "INSERT INTO \(index.name)(\(index.name)) VALUES ('rebuild')")
            try index.installTriggers(in: db)
        }

        // A commentary's footnotes join its search. The column only: the index
        // is made again with it by `CommentaryFootnoteSearch`, off the launch
        // path, because a commentary's index can run to hundreds of megabytes.
        migrator.registerMigration("v32_commentary_footnotes_text") { db in
            guard try db.tableExists("commentary_units"),
                  try !db.columns(in: "commentary_units").contains(where: { $0.name == "footnotes_text" })
            else { return }
            try db.execute(sql: "ALTER TABLE commentary_units ADD COLUMN footnotes_text TEXT")
        }

        // A book's genre, the id the bundle's `book_genres` names and groups,
        // as a book module built since books had genres carries it.
        migrator.registerMigration("v33_book_genre") { db in
            guard try db.tableExists("book_modules"),
                  try !db.columns(in: "book_modules").contains(where: { $0.name == "genre" })
            else { return }
            try db.execute(sql: "ALTER TABLE book_modules ADD COLUMN genre TEXT")
        }

        // Questions per reading, which a quiz module need not give: core's
        // compiler writes NULL then, and the NOT NULL column refused the
        // whole install. Unknown is kept unknown rather than read as none.
        migrator.registerMigration("v34_quiz_questions_per_reading_optional") { db in
            try Self.allowUnknownQuestionsPerReading(in: db)
        }

        // Somewhere for the rest of what a compiled module carries: a
        // translation's departures from its numbering, a plan's source and
        // licence, a dictionary's bibliography (CompiledModuleLanding).
        migrator.registerMigration("v35_compiled_module_columns") { db in
            let added = [
                ("translations", "versification_mappings", "TEXT"),
                ("plans", "source", "TEXT"), ("plans", "license", "TEXT"),
                ("modules", "editor", "TEXT"), ("modules", "publisher", "TEXT"),
                ("modules", "year", "INTEGER"), ("modules", "isbn", "TEXT"), ("modules", "language", "TEXT"),
            ]
            for (table, column, type) in added {
                guard try db.tableExists(table),
                      try !db.columns(in: table).contains(where: { $0.name == column })
                else { continue }
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
            }
        }

        // A commentary volume's description, which core stores from 4371c95.
        migrator.registerMigration("v36_commentary_book_description") { db in
            guard try db.tableExists("commentary_books"),
                  try !db.columns(in: "commentary_books").contains(where: { $0.name == "description" })
            else { return }
            try db.execute(sql: "ALTER TABLE commentary_books ADD COLUMN description TEXT")
        }

        // A note's pictures, as core keeps them from 7ccea8c.
        migrator.registerMigration("v37_note_media") { db in
            guard try db.tableExists("note_entries"),
                  try !db.columns(in: "note_entries").contains(where: { $0.name == "media_json" })
            else { return }
            try db.execute(sql: "ALTER TABLE note_entries ADD COLUMN media_json TEXT")
        }

        migrator.registerMigration("v38_notes_collection_ids") { db in
            try ModuleDatabase.nameCollectionNotesAsTheMacDoes(in: db)
        }

        migrator.registerMigration("v39_note_presence_follows_its_name") { db in
            try ModuleDatabase.carryPresenceToCollectionNames(in: db)
        }

        migrator.registerMigration("v40_highlight_sets_named_as_the_mac_names_them") { db in
            let renamed = try ModuleDatabase.nameHighlightSetsAsTheMacDoes(in: db)
            guard updatePreferences else { return }
            let activeKey = "highlight_active_set_id"
            if let active = UserDefaults.standard.string(forKey: activeKey), let canonical = renamed[active] {
                UserDefaults.standard.set(canonical, forKey: activeKey)
            }
        }

        migrator.registerMigration("v41_remaining_collection_notes_named_as_the_mac_does") { db in
            try ModuleDatabase.nameRemainingCollectionNotesAsTheMacDoes(in: db)
        }

        // What v40 and v41 left: a verse with a note under both names, the
        // ledger entries of notes with no row left to carry their name, and
        // a set whose Mac name was here already.
        migrator.registerMigration("v42_names_settled") { db in
            try ModuleDatabase.settleCollectionNoteNames(in: db)
            let renamed = try ModuleDatabase.nameHighlightSetsAsTheMacDoes(in: db)
            guard updatePreferences else { return }
            let activeKey = "highlight_active_set_id"
            if let active = UserDefaults.standard.string(forKey: activeKey), let canonical = renamed[active] {
                UserDefaults.standard.set(canonical, forKey: activeKey)
            }
        }

        // Bundle format 4 calls the writing collection `writing` and keeps it
        // at `Writing/writing.lamp`, its media at `WritingMedia/`. The
        // collection takes that name here too, and what this device was yet
        // to tell the server about format 3's paths is carried to format 4's.
        // Neither may throw, since a failed migration can set the database aside.
        // The rename runs again at each launch and sync anyway.
        migrator.registerMigration("v43_writing_collection_named_writing") { db in
            // Each whole or not at all.
            try? db.inSavepoint { try ModuleDatabase.carryPendingSyncToFormatFourPaths(in: db); return .commit }
            try? db.inSavepoint { try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: db); return .commit }
            guard updatePreferences else { return }
            let selectedKey = "selectedDevotionalsModuleId"
            if UserDefaults.standard.string(forKey: selectedKey) == LampSyncFolderLayout.FormatThree.writingCollectionID {
                UserDefaults.standard.set(LampSyncLocalDeletion.writingCollectionID, forKey: selectedKey)
            }
        }

        // A count of the changes to each collection's writings and to its
        // own row, so whether it has changed is known without exporting it
        // (`devotionalCollectionChanges`). A migration that rebuilds either
        // table must create these triggers again.
        migrator.registerMigration("v44_devotional_collection_changes") { db in
            try db.execute(sql: """
                CREATE TABLE devotional_collection_changes (
                    module_id TEXT PRIMARY KEY NOT NULL,
                    changes INTEGER NOT NULL
                )
            """)
            func bump(_ id: String) -> String {
                """
                INSERT INTO devotional_collection_changes (module_id, changes) VALUES (\(id), 1)
                    ON CONFLICT(module_id) DO UPDATE SET changes = changes + 1;
                """
            }
            let triggers = [
                ("devotional_changes_insert", "AFTER INSERT ON devotional_entries", bump("new.module_id")),
                ("devotional_changes_update", "AFTER UPDATE ON devotional_entries",
                 bump("new.module_id") + bump("old.module_id")),
                ("devotional_changes_delete", "AFTER DELETE ON devotional_entries", bump("old.module_id")),
                ("devotional_module_changes_insert", "AFTER INSERT ON modules", bump("new.id")),
                ("devotional_module_changes_update", "AFTER UPDATE ON modules", bump("new.id") + bump("old.id")),
                ("devotional_module_changes_delete", "AFTER DELETE ON modules", bump("old.id")),
            ]
            for (name, event, body) in triggers {
                try db.execute(sql: "CREATE TRIGGER \(name) \(event) BEGIN \(body) END")
            }
        }

        // The same count for the other two editable collections, so a pass
        // exports a collection only when something in it moved. Notes carry
        // their module; a highlight and a theme name a set, which carries
        // one. See `LibrarySyncPass.exportedBytes` and
        // `lamp-bible-core/Documentation/decisions/0002`, which is the Mac's
        // side of the same thing.
        migrator.registerMigration("v45_note_and_highlight_collection_changes") { db in
            func bump(_ id: String) -> String {
                """
                INSERT INTO devotional_collection_changes (module_id, changes) VALUES (\(id), 1)
                    ON CONFLICT(module_id) DO UPDATE SET changes = changes + 1;
                """
            }
            func bumpSet(_ setID: String) -> String {
                """
                INSERT INTO devotional_collection_changes (module_id, changes)
                    SELECT module_id, 1 FROM highlight_sets WHERE id = \(setID)
                    ON CONFLICT(module_id) DO UPDATE SET changes = changes + 1;
                """
            }
            let triggers = [
                ("note_changes_insert", "AFTER INSERT ON note_entries", bump("new.module_id")),
                ("note_changes_update", "AFTER UPDATE ON note_entries",
                 bump("new.module_id") + bump("old.module_id")),
                ("note_changes_delete", "AFTER DELETE ON note_entries", bump("old.module_id")),
                ("highlight_set_changes_insert", "AFTER INSERT ON highlight_sets", bump("new.module_id")),
                ("highlight_set_changes_update", "AFTER UPDATE ON highlight_sets",
                 bump("new.module_id") + bump("old.module_id")),
                ("highlight_set_changes_delete", "AFTER DELETE ON highlight_sets", bump("old.module_id")),
                ("highlight_changes_insert", "AFTER INSERT ON highlights", bumpSet("new.set_id")),
                ("highlight_changes_update", "AFTER UPDATE ON highlights",
                 bumpSet("new.set_id") + bumpSet("old.set_id")),
                ("highlight_changes_delete", "AFTER DELETE ON highlights", bumpSet("old.set_id")),
                ("highlight_theme_changes_insert", "AFTER INSERT ON highlight_themes", bumpSet("new.set_id")),
                ("highlight_theme_changes_update", "AFTER UPDATE ON highlight_themes",
                 bumpSet("new.set_id") + bumpSet("old.set_id")),
                ("highlight_theme_changes_delete", "AFTER DELETE ON highlight_themes", bumpSet("old.set_id")),
            ]
            for (name, event, body) in triggers {
                try db.execute(sql: "CREATE TRIGGER \(name) \(event) BEGIN \(body) END")
            }
        }

        // Commentary format 2.3, as core's compiled schema has it from step 4
        // (c436d82): a volume's media, a unit's blocks and the id its author
        // gave it, and front matter as sections of its own with its own
        // search index. A 2.2 module leaves the columns empty and the table
        // without rows; one built before step 4 has neither.
        migrator.registerMigration("v46_commentary_blocks_media_front_matter") { db in
            let added = [
                ("commentary_books", "media_json"),
                ("commentary_units", "blocks_json"), ("commentary_units", "declared_id"),
            ]
            for (table, column) in added {
                guard try db.tableExists(table),
                      try !db.columns(in: table).contains(where: { $0.name == column })
                else { continue }
                try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) TEXT")
            }
            try Self.createCommentaryFrontMatter(in: db)
        }

        // The translation track's steps 4a and 4b, as core's compiled schema
        // has them: what a heading is, and a verse's cross-references.
        migrator.registerMigration("v47_translation_heading_kinds_and_cross_references") { db in
            try Self.addHeadingKindsAndCrossReferences(in: db)
        }

        // Lexicon 3.1, as core's compiled schema has it from C3 (dee6da68):
        // an entry's article in a table of its own beside the entries, with
        // its own search index. A dictionary compiled before has no such
        // table, and one from 3.0 or earlier an empty one.
        migrator.registerMigration("v48_dictionary_articles") { db in
            try Self.createDictionaryArticles(in: db)
        }

        // As with commentaries at v46, this adds no media to existing rows.
        // Dictionaries installed before C6 show no pictures until their file changes.
        migrator.registerMigration("v49_dictionary_article_media") { db in
            guard try !db.columns(in: "dictionary_articles").contains(where: { $0.name == "media_json" }) else { return }
            try db.execute(sql: "ALTER TABLE dictionary_articles ADD COLUMN media_json TEXT")
        }

        // GRDB identifies migrations by the full name. The dictionary
        // migration above already shipped with the same numeric prefix.
        migrator.registerMigration("v49_library_claims") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS library_claims (
                    kind TEXT PRIMARY KEY,
                    claimed_at INTEGER NOT NULL
                )
                """)
        }
        return migrator
    }

    /// A heading's kind (`translation_headings.kind`, core's
    /// `LampHeadingKind` by name, NULL for a section) and a verse's
    /// cross-references (`translation_verses.cross_references_json`, NULL for
    /// none), each empty until a module that has them is installed again.
    /// A column already there is left as it is.
    static func addHeadingKindsAndCrossReferences(in db: Database) throws {
        let added = [("translation_headings", "kind"), ("translation_verses", "cross_references_json")]
        for (table, column) in added {
            guard try db.tableExists(table),
                  try !db.columns(in: table).contains(where: { $0.name == column })
            else { continue }
            try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) TEXT")
        }
    }

    /// A commentary volume's front-matter sections, one row each, as core
    /// compiles them (`LampModuleCompiledSchema`, `commentary_front_matter`),
    /// with the module they belong to: a series file names none, and its rows
    /// are given it on import. `parent_id` names another row's `id`;
    /// `order_index` runs through the volume in reading order, `depth` from
    /// 0 at the top. Searched by `commentary_front_matter_fts`, the name
    /// core's search looks for.
    static func createCommentaryFrontMatter(in db: Database) throws {
        guard try !db.tableExists("commentary_front_matter") else { return }
        try db.execute(sql: """
            CREATE TABLE commentary_front_matter (
                id TEXT PRIMARY KEY,
                module_id TEXT NOT NULL REFERENCES modules(id) ON DELETE CASCADE,
                book_number INTEGER NOT NULL,
                section_id TEXT NOT NULL,
                parent_id TEXT,
                title TEXT NOT NULL,
                depth INTEGER NOT NULL,
                order_index INTEGER NOT NULL,
                blocks_json TEXT NOT NULL,
                search_text TEXT NOT NULL DEFAULT ''
            );
            CREATE UNIQUE INDEX idx_comm_front_section ON commentary_front_matter(module_id, book_number, section_id);
            CREATE INDEX idx_comm_front_parent ON commentary_front_matter(parent_id, order_index);
            """)
        let index = ExternalContentSearchIndex.commentaryFrontMatter
        try db.execute(sql: index.createIndexSQL(named: index.name))
        try index.installTriggers(in: db)
    }

    /// A dictionary's articles, one row each, as core compiles them
    /// (`LampModuleCompiledSchema`, `dictionary_articles`): an entry's body
    /// as blocks, found by the entry's `key`, listed by `division` and
    /// `order_index`. Kept apart from `dictionary_entries`, so a Strong's
    /// lookup and a search of entries never scan an article's words.
    /// Searched by `dictionary_articles_fts`, the name core gives it.
    static func createDictionaryArticles(in db: Database) throws {
        guard try !db.tableExists("dictionary_articles") else { return }
        try db.execute(sql: """
            CREATE TABLE dictionary_articles (
                id TEXT PRIMARY KEY,
                module_id TEXT NOT NULL REFERENCES modules(id) ON DELETE CASCADE,
                key TEXT NOT NULL,
                title TEXT NOT NULL,
                division TEXT,
                order_index INTEGER NOT NULL,
                blocks_json TEXT NOT NULL,
                search_text TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX idx_dict_article_key ON dictionary_articles(module_id, key);
            CREATE INDEX idx_dict_article_order ON dictionary_articles(module_id, division, order_index);
            """)
        let index = ExternalContentSearchIndex.dictionaryArticles
        try db.execute(sql: index.createIndexSQL(named: index.name))
        try index.installTriggers(in: db)
    }

    /// Renames the writing collection from format 3's `devotionals` to
    /// `writing`, with every row that names it. The module row is copied
    /// under the new ID, its writings and everything else that names it moved
    /// to that, and the old row removed: the writings' foreign key would
    /// refuse the ID changing under them. Its file hash and sync time are
    /// cleared, since the file it was read from was named for the old ID.
    ///
    /// Nothing, when there is no collection under the old name: a module
    /// called `devotionals` that is not this device's own writing, an
    /// installed one or one of another kind, is left alone, since its rows
    /// are not the writings'. Nothing either while a module of any kind is
    /// called `writing`, since this device keeps one module per ID; sync
    /// says so and stops (`LibrarySyncError.writingCollectionNotRenamed`),
    /// and this runs again at each launch and each sync, so removing that
    /// module lets it through. Never throws for a library it doesn't apply
    /// to, since a failed migration can set the database aside.
    static func nameWritingCollectionAsFormatFourDoes(in db: Database) throws {
        let old = LampSyncFolderLayout.FormatThree.writingCollectionID
        let new = LampSyncLocalDeletion.writingCollectionID
        guard try writingCollectionKeepsItsOldName(in: db),
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM modules WHERE id = ?)", arguments: [new]) == false
        else { return }

        let columns = try db.columns(in: "modules").map(\.name)
        var selected: [String] = []
        var arguments = StatementArguments()
        for column in columns {
            switch column {
            case "id":
                selected.append("?")
                arguments += [new]
            case "file_path":
                selected.append("?")
                arguments += ["\(new).lamp"]
            case "file_hash", "last_synced":
                selected.append("NULL")
            default:
                selected.append(column)
            }
        }
        arguments += [old]
        try db.execute(
            sql: "INSERT INTO modules (\(columns.joined(separator: ", "))) SELECT \(selected.joined(separator: ", ")) FROM modules WHERE id = ?",
            arguments: arguments
        )
        for table in [
            "devotional_entries", "devotional_publications", "devotional_media",
            "sync_pending_module_publications", "sync_pending_module_conflicts",
        ] where try db.tableExists(table) {
            try db.execute(sql: "UPDATE \(table) SET module_id = ? WHERE module_id = ?", arguments: [new, old])
        }
        try db.execute(sql: "DELETE FROM modules WHERE id = ?", arguments: [old])
    }

    /// Whether this device's writing collection is still called `devotionals`:
    /// the editable writing module of that name. A database without the
    /// columns to say so has no such collection, rather than an error.
    static func writingCollectionKeepsItsOldName(in db: Database) throws -> Bool {
        guard try db.tableExists("modules") else { return false }
        let columns = Set(try db.columns(in: "modules").map(\.name))
        guard columns.isSuperset(of: ["id", "type", "is_editable"]) else { return false }
        return try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM modules WHERE id = ? AND type = ? AND is_editable = 1)",
            arguments: [LampSyncFolderLayout.FormatThree.writingCollectionID, ModuleType.devotional.rawValue]
        ) == true
    }

    /// The rename, run where nothing may throw: at launch and before a sync.
    /// True when this device can sync format 4's writing: the collection has
    /// its new name, or there is none, and no other module is called
    /// `writing`, which this device, keeping one module per ID, would take
    /// the server's collection into.
    @discardableResult
    func nameWritingCollectionIfItCan() -> Bool {
        (try? write { db in
            try db.inSavepoint { try Self.nameWritingCollectionAsFormatFourDoes(in: db); return .commit }
            return try Self.syncsFormatFourWriting(in: db)
        }) ?? false
    }

    /// Whether the collection has its new name, or there is none, and
    /// nothing else here is called `writing`, in any of the registries a
    /// module's ID is kept in: the modules, books and quizzes, whose rows the
    /// collection's import would replace (`deleteAllEntriesForModule`).
    static func syncsFormatFourWriting(in db: Database) throws -> Bool {
        guard try !writingCollectionKeepsItsOldName(in: db) else { return false }
        let id = LampSyncLocalDeletion.writingCollectionID
        for table in ["book_modules", "quiz_modules"] where try db.tableExists(table) {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) == true {
                return false
            }
        }
        guard let row = try Row.fetchOne(
            db, sql: "SELECT type, is_editable FROM modules WHERE id = ?", arguments: [id]
        ) else { return true }
        return (row["type"] as String?) == ModuleType.devotional.rawValue && (row["is_editable"] as Int?) == 1
    }

    /// During staging the old store still owns the kind. After the flip
    /// those rows are stale, including IDs since removed from the library.
    func claimedModules(in snapshot: Set<ModuleType>? = nil) throws -> [LampInstalledModuleFile] {
        let claims = snapshot ?? claimedKinds
        guard !claims.isEmpty else { return [] }
        let files = try phone.installedModuleFiles ?? phone.installedModules()
        return files.filter { claims.contains($0.module.kind) }
    }

    private static let separateRegistries: [(String, ModuleType)] = [
        ("translations", .translation), ("plans", .plan),
        ("book_modules", .book), ("quiz_modules", .quiz)
    ]

    /// Other modules whose media folders a module of this type must avoid.
    func moduleIDs(otherThan type: ModuleType, claims snapshot: Set<ModuleType>? = nil) throws -> Set<String> {
        let claims = snapshot ?? claimedKinds
        var ids = try read { db in
            var ids = Set<String>()
            for row in try Row.fetchAll(db, sql: "SELECT id, type FROM modules WHERE type != ?", arguments: [type.rawValue]) {
                if let kind = ModuleType(rawValue: row["type"]), claims.contains(kind) { continue }
                ids.insert(row["id"])
            }
            for (table, kind) in Self.separateRegistries where kind != type && !claims.contains(kind) {
                guard try db.tableExists(table) else { continue }
                ids.formUnion(try String.fetchAll(db, sql: "SELECT id FROM \(table)"))
            }
            return ids
        }
        for file in try claimedModules(in: claims) where file.module.kind != type { ids.insert(file.module.id) }
        return ids
    }

    func holdsAnotherKindOfModule(id: String, than type: ModuleType, claims snapshot: Set<ModuleType>? = nil) -> Bool {
        // A main-thread caller can see no snapshot yet. Never authorize
        // replacement on the strength of an inventory we couldn't read.
        (try? checkForAnotherKind(id: id, than: type, claims: snapshot ?? claimedKinds)) ?? true
    }

    func checkForAnotherKind(id: String, than type: ModuleType, claims: Set<ModuleType>) throws -> Bool {
        if try claimedModules(in: claims).contains(where: {
            $0.module.kind != type && LampExactID.same($0.module.id, id)
        }) { return true }
        return oldStoreHoldsAnotherKind(id: id, than: type, claims: claims)
    }

    func oldStoreHoldsAnotherKind(id: String, than type: ModuleType, claims: Set<ModuleType>) -> Bool {
        return (try? read { db in
            if let held = try String.fetchOne(db, sql: "SELECT type FROM modules WHERE id = ?", arguments: [id]),
               held != type.rawValue, ModuleType(rawValue: held).map(claims.contains) != true {
                return true
            }
            for (table, kind) in Self.separateRegistries where kind != type && !claims.contains(kind) {
                // Plans and translations have separate ID spaces in the
                // old store. Only a library install needs those checks too.
                if (kind == .translation || kind == .plan) && !claims.contains(type) { continue }
                guard try db.tableExists(table) else { continue }
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) == true {
                    return true
                }
            }
            return false
        }) ?? false
    }

    /// Whether the writing collection here is called `writing`, and nothing
    /// is still called `devotionals`: so the collection's media folder takes
    /// that name too, and no other module's media is moved under it.
    func writingCollectionHasItsNewName() -> Bool {
        (try? read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM modules WHERE id = ? AND type = ? AND is_editable = 1)
                   AND NOT EXISTS(SELECT 1 FROM modules WHERE id = ?)
                """, arguments: [
                    LampSyncLocalDeletion.writingCollectionID, ModuleType.devotional.rawValue,
                    LampSyncFolderLayout.FormatThree.writingCollectionID,
                ]) == true
        }) ?? false
    }

    /// This device's sync state at format 3's writing paths, carried to
    /// format 4's.
    ///
    /// A record of what was installed or uploaded at an old path is the old
    /// path's revision, which means nothing at the new one, so it goes: the
    /// next pass compares by value, as for any file it has no record of. A
    /// write still to reach a bundle goes with it, for the same reason; the
    /// file it wrote is still here, and the pass publishes it. A deletion
    /// still to reach a bundle is carried, without the revision of the copy
    /// it deleted, which was at the old path: the tombstone then deletes
    /// whatever copy the move made.
    static func carryPendingSyncToFormatFourPaths(in db: Database) throws {
        func isFormatThreeWriting(_ path: String) -> Bool {
            guard let target = LampSyncFolderLayout.formatFourPath(ofFormatThree: path) else { return false }
            return target != path
        }
        if try db.tableExists("sync_file_records") {
            for (source, path) in try Row.fetchAll(db, sql: "SELECT source, path FROM sync_file_records")
                .map({ (String($0["source"]) ?? "", String($0["path"]) ?? "") }) where isFormatThreeWriting(path) {
                try db.execute(
                    sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [source, path]
                )
            }
        }
        guard try db.tableExists("sync_pending_manifest_changes") else { return }
        for change in try SyncPendingManifestChange.fetchAll(db) where isFormatThreeWriting(change.path) {
            _ = try SyncPendingManifestChange.deleteOne(db, key: ["source": change.source, "path": change.path])
            guard change.change == .delete,
                  let target = LampSyncFolderLayout.formatFourPath(ofFormatThree: change.path) else { continue }
            var carried = change
            carried.path = target
            carried.revision = nil
            carried.replacing = nil
            try carried.save(db)
        }
    }

    /// Renames the reader's own notes from `notes:<verse>` to the Mac's
    /// `personal-notes:<verse>` (`NoteEntry.panelID`), so a deletion made on
    /// either device names the same note on both.
    ///
    /// Not where a deletion is already recorded under the new name: the
    /// panel's old save recorded `personal-notes:<verse>` as deleted when it
    /// rewrote a Mac note as `notes:<verse>`, and a note renamed onto that
    /// would be deleted here at the next sync. Those are renamed by v41,
    /// which carries each one's save time with it.
    static func nameCollectionNotesAsTheMacDoes(in db: Database) throws {
        guard try db.tableExists("note_entries"), try db.tableExists("personal_sync_ledger") else { return }
        try db.execute(sql: """
            UPDATE note_entries SET id = ? || ':' || verse_id
            WHERE module_id = ? AND id = ? || ':' || verse_id
              AND NOT EXISTS (
                  SELECT 1 FROM note_entries other WHERE other.id = ? || ':' || note_entries.verse_id
              )
              AND NOT EXISTS (
                  SELECT 1 FROM personal_sync_ledger
                  WHERE kind = ? AND item_key = ? || ':' || note_entries.verse_id AND deleted_at IS NOT NULL
              )
            """, arguments: [
                LampPersonalModule.notes.id,
                LampSyncLocalDeletion.notesCollectionID, LampSyncLocalDeletion.notesCollectionID,
                LampPersonalModule.notes.id,
                LampPersonalItemKind.note.rawValue, LampPersonalModule.notes.id,
            ])
    }

    /// Renames the reader's own notes that v38 left as `notes:<verse>`
    /// because the panel's old save had recorded the Mac's name for them as
    /// deleted. The owner chose (2026-11-11) to rename them and so take back
    /// the notes that save took from the Mac. Each note's own save time goes
    /// with it first: it is later than that deletion, the deletion having
    /// been made by the very save that wrote the note, so the note stands
    /// and the Mac takes it again. A deletion made after the save still
    /// wins. Not where a note already has the new name.
    static func nameRemainingCollectionNotesAsTheMacDoes(in db: Database) throws {
        guard try db.tableExists("note_entries"), try db.tableExists("personal_sync_ledger") else { return }
        let notes = LampSyncLocalDeletion.notesCollectionID
        let mac = LampPersonalModule.notes.id
        let kind = LampPersonalItemKind.note.rawValue
        let remaining = try Row.fetchAll(db, sql: """
            SELECT id, verse_id FROM note_entries n
            WHERE module_id = ? AND id = ? || ':' || verse_id
              AND NOT EXISTS (SELECT 1 FROM note_entries other WHERE other.id = ? || ':' || n.verse_id)
            """, arguments: [notes, notes, mac])
        for row in remaining {
            let old: String = row["id"]
            let new = "\(mac):\(row["verse_id"] as Int)"
            try db.execute(sql: """
                INSERT INTO personal_sync_ledger (kind, item_key, present_since)
                SELECT kind, ?, present_since FROM personal_sync_ledger
                WHERE kind = ? AND item_key = ? AND present_since IS NOT NULL
                ON CONFLICT(kind, item_key) DO UPDATE SET
                    present_since = MAX(COALESCE(present_since, 0), excluded.present_since)
                """, arguments: [new, kind, old])
            try db.execute(sql: "UPDATE note_entries SET id = ? WHERE id = ?", arguments: [new, old])
        }
    }

    /// A note's ledger key as the Mac names the note. An entry for the
    /// reader's collection under its old name, `notes:<verse>`, can still
    /// arrive from the server after this device moved to the new one, and
    /// would match nothing: a note deleted under the old name would come
    /// back. v42 moved the entries already here; this moves those arriving.
    static func canonicalNoteKey(_ key: String) -> String {
        let prefix = "\(LampSyncLocalDeletion.notesCollectionID):"
        guard key.hasPrefix(prefix), let verse = Int(key.dropFirst(prefix.count)) else { return key }
        return NoteEntry.panelID(moduleId: LampSyncLocalDeletion.notesCollectionID, verseId: verse)
    }

    /// Finishes moving the reader's notes to the Mac's names.
    ///
    /// A verse with a note under both names holds one note twice, which the
    /// merge, keying notes by verse, would settle by whichever came first:
    /// the later text stays, under the Mac's name, and the other row goes
    /// without a deletion, since nothing was deleted. Then every ledger entry
    /// still under the old name moves to the new one, deletions as well as
    /// saves, joining whatever is there and keeping the later of each: a note
    /// deleted here before its rename has no row to carry its name, and its
    /// deletion has to reach the Mac's copy all the same.
    static func settleCollectionNoteNames(in db: Database) throws {
        guard try db.tableExists("note_entries"), try db.tableExists("personal_sync_ledger") else { return }
        let notes = LampSyncLocalDeletion.notesCollectionID
        let mac = LampPersonalModule.notes.id
        // Later by the note's time, and within one second by the exact time
        // the ledger has for each save: a note's own time is whole seconds.
        let pairs = try Row.fetchAll(db, sql: """
            SELECT old.id AS old, new.id AS new,
                   (COALESCE(old.last_modified, 0), COALESCE(old_save.present_since, 0))
                       > (COALESCE(new.last_modified, 0), COALESCE(new_save.present_since, 0)) AS older_is_newer
            FROM note_entries old
            JOIN note_entries new ON new.id = ? || ':' || old.verse_id
            LEFT JOIN personal_sync_ledger old_save ON old_save.kind = ? AND old_save.item_key = old.id
            LEFT JOIN personal_sync_ledger new_save ON new_save.kind = ? AND new_save.item_key = new.id
            WHERE old.module_id = ? AND old.id = ? || ':' || old.verse_id
            """, arguments: [mac, LampPersonalItemKind.note.rawValue, LampPersonalItemKind.note.rawValue, notes, notes])
        for pair in pairs {
            let old: String = pair["old"]
            let new: String = pair["new"]
            if pair["older_is_newer"] as Bool {
                try db.execute(sql: """
                    UPDATE note_entries
                    SET (title, content, verse_refs_json, last_modified, footnotes_json, search_text, media_json) = (
                        SELECT title, content, verse_refs_json, last_modified, footnotes_json, search_text, media_json
                        FROM note_entries WHERE id = ?
                    )
                    WHERE id = ?
                    """, arguments: [old, new])
            }
            try db.execute(sql: "DELETE FROM note_entries WHERE id = ?", arguments: [old])
        }
        let arguments: StatementArguments = [
            "kind": LampPersonalItemKind.note.rawValue, "notes": notes, "mac": mac,
        ]
        let match = "kind = :kind AND item_key GLOB :notes || ':[0-9]*'"
        try db.execute(sql: """
            INSERT INTO personal_sync_ledger (kind, item_key, present_since, deleted_at)
            SELECT kind, :mac || substr(item_key, length(:notes) + 1), present_since, deleted_at
            FROM personal_sync_ledger WHERE \(match)
            ON CONFLICT(kind, item_key) DO UPDATE SET
                present_since = CASE
                    WHEN present_since IS NULL THEN excluded.present_since
                    WHEN excluded.present_since IS NULL THEN present_since
                    ELSE MAX(present_since, excluded.present_since)
                END,
                deleted_at = CASE
                    WHEN deleted_at IS NULL THEN excluded.deleted_at
                    WHEN excluded.deleted_at IS NULL THEN deleted_at
                    ELSE MAX(deleted_at, excluded.deleted_at)
                END
            """, arguments: arguments)
        try db.execute(sql: "DELETE FROM personal_sync_ledger WHERE \(match)", arguments: arguments)
    }

    /// Moves each renamed note's recorded save time to its new name, which
    /// v38 left under the old one.
    ///
    /// A note's presence in the ledger is when it was last saved here, to
    /// the millisecond, and is what lets a save beat a deletion made earlier
    /// in the same second: the note's own time is only whole seconds. Left
    /// under `notes:<verse>`, a deletion of `personal-notes:<verse>` made a
    /// moment before an edit here would win over the edit. Only presence is
    /// carried, only to a note that exists under the new name, and the later
    /// of the two times kept, so nothing is invented and a deletion made
    /// after the save still wins.
    static func carryPresenceToCollectionNames(in db: Database) throws {
        guard try db.tableExists("note_entries"), try db.tableExists("personal_sync_ledger") else { return }
        try db.execute(sql: """
            INSERT INTO personal_sync_ledger (kind, item_key, present_since)
            SELECT ?, n.id, old.present_since
            FROM note_entries n
            JOIN personal_sync_ledger old
              ON old.kind = ? AND old.item_key = ? || ':' || n.verse_id
            WHERE n.module_id = ? AND n.id = ? || ':' || n.verse_id
              AND old.present_since IS NOT NULL
            ON CONFLICT(kind, item_key) DO UPDATE SET
                present_since = MAX(COALESCE(present_since, 0), excluded.present_since)
            """, arguments: [
                LampPersonalItemKind.note.rawValue,
                LampPersonalItemKind.note.rawValue, LampSyncLocalDeletion.notesCollectionID,
                LampSyncLocalDeletion.notesCollectionID, LampPersonalModule.notes.id,
            ])
    }

    /// Moves a highlight set's ledger entries from one name to another: the
    /// set's own entry, and its highlights' and themes', whose keys begin
    /// with the set's id. Each joins any entry the new name already has, the
    /// later time of each kind kept.
    static func moveHighlightLedgerKeys(_ db: Database, from old: String, to new: String) throws {
        let moves: [(kind: LampPersonalItemKind, match: String)] = [
            (.highlightSet, "item_key = :old"),
            (.highlight, "substr(item_key, 1, length(:old) + 1) = :old || char(31)"),
            (.highlightTheme, "substr(item_key, 1, length(:old) + 1) = :old || char(31)"),
        ]
        for move in moves {
            let arguments: StatementArguments = ["kind": move.kind.rawValue, "old": old, "new": new]
            try db.execute(sql: """
                INSERT INTO personal_sync_ledger (kind, item_key, present_since, deleted_at)
                SELECT kind, :new || substr(item_key, length(:old) + 1), present_since, deleted_at
                FROM personal_sync_ledger WHERE kind = :kind AND \(move.match)
                ON CONFLICT(kind, item_key) DO UPDATE SET
                    present_since = CASE
                        WHEN present_since IS NULL THEN excluded.present_since
                        WHEN excluded.present_since IS NULL THEN present_since
                        ELSE MAX(present_since, excluded.present_since)
                    END,
                    deleted_at = CASE
                        WHEN deleted_at IS NULL THEN excluded.deleted_at
                        WHEN excluded.deleted_at IS NULL THEN deleted_at
                        ELSE MAX(deleted_at, excluded.deleted_at)
                    END
                """, arguments: arguments)
            try db.execute(sql: "DELETE FROM personal_sync_ledger WHERE kind = :kind AND \(move.match)", arguments: arguments)
        }
    }

    /// The flattened names an older file gave the Mac's default sets that,
    /// here, can mean only one set: `personal-highlights-<translation>`
    /// where this device holds `personal-highlights:<translation>` and
    /// nothing by the flattened name. A ledger key names a set and no
    /// module, so on its own it can't tell the Mac's default set from one
    /// the reader called that; the sets held here can. Flattened to the
    /// Mac's name. Read as core reads them (5a9ff64).
    static func flattenedHighlightSetNames(in db: Database) throws -> [String: String] {
        guard try db.tableExists("highlight_sets") else { return [:] }
        let held = Set(try String.fetchAll(db, sql: "SELECT id FROM highlight_sets"))
        let prefix = "personal-highlights:"
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        var names: [String: String] = [:]
        for id in held where id.hasPrefix(prefix) {
            let translation = String(id.dropFirst(prefix.count))
            let safe = String(translation.unicodeScalars.map { allowed.contains($0) ? Character(String($0)) : "-" })
            let flattened = "personal-highlights-\(safe.isEmpty ? "study-data" : safe)"
            // Core's own guess confirms the pairing, so the two can't drift.
            guard LampLibrary.canonicalHighlightSetID(flattened, translationID: translation) == id,
                  !held.contains(flattened) else { continue }
            names[flattened] = id
            // Its translation's other spellings across the rename of the IDs
            // ending in "s" name the same set: one set per translation.
            for spelling in LampTranslationID.equivalents(of: translation) where spelling != translation {
                let safeSpelling = String(spelling.unicodeScalars.map { allowed.contains($0) ? Character(String($0)) : "-" })
                let alias = "personal-highlights-\(safeSpelling)"
                if !held.contains(alias), names[alias] == nil { names[alias] = id }
            }
        }
        return names
    }

    /// Renames the sets this device holds under a module's id where the Mac
    /// names the set otherwise (`LampLibrary.canonicalHighlightSetID`): its
    /// default set for a translation travels as `personal-highlights-ESV`
    /// but is `personal-highlights:ESV`, and the deletion ledger keys a
    /// highlight by its set. Read back unchanged here, a highlight deleted
    /// on one device was never matched on the other. The set's highlights
    /// and themes go with it, and so do its ledger entries, so a deletion
    /// recorded here before is the Mac's deletion now. Returns what was
    /// renamed, old to new.
    @discardableResult
    static func nameHighlightSetsAsTheMacDoes(in db: Database) throws -> [String: String] {
        guard try db.tableExists("highlight_sets") else { return [:] }
        var renamed: [String: String] = [:]
        // Only a set named for its module, which is how a file that didn't
        // say which set it was left it; a set named otherwise was named so.
        for row in try Row.fetchAll(db, sql: "SELECT id, translation_id FROM highlight_sets WHERE id = module_id") {
            let id: String = row["id"]
            let canonical = LampLibrary.canonicalHighlightSetID(id, translationID: row["translation_id"])
            if canonical != id { renamed[id] = canonical }
        }
        for (old, new) in renamed {
            let modules = try String.fetchAll(db, sql: """
                SELECT module_id FROM highlight_sets WHERE id IN (?, ?) ORDER BY id = ?
                """, arguments: [old, new, new])
            if modules.count == 2 {
                // The Mac's name is here already: the two are one set. What
                // the old name held joins it, a highlight or theme both have
                // kept once, as the new name has it, and the old set goes
                // without a deletion, since nothing was deleted. Only within
                // one module: emptying another would take its file.
                guard modules[0] == modules[1] else { renamed[old] = nil; continue }
                let arguments: StatementArguments = ["old": old, "new": new]
                // Where the old set was changed last, its words stand: its
                // name and description, and its text for a theme both have.
                let oldIsNewer = try Bool.fetchOne(db, sql: """
                    SELECT (SELECT COALESCE(last_modified, 0) FROM highlight_sets WHERE id = :old)
                         > (SELECT COALESCE(last_modified, 0) FROM highlight_sets WHERE id = :new)
                    """, arguments: arguments) ?? false
                if oldIsNewer {
                    try db.execute(sql: """
                        UPDATE highlight_sets SET
                            (name, description, last_modified) = (
                                SELECT name, description, last_modified FROM highlight_sets WHERE id = :old
                            )
                        WHERE id = :new
                        """, arguments: arguments)
                    try db.execute(sql: """
                        UPDATE highlight_themes SET (name, description) = (
                            SELECT older.name, older.description FROM highlight_themes older
                            WHERE older.set_id = :old AND older.color = highlight_themes.color
                              AND older.style = highlight_themes.style
                        )
                        WHERE set_id = :new AND EXISTS (
                            SELECT 1 FROM highlight_themes older
                            WHERE older.set_id = :old AND older.color = highlight_themes.color
                              AND older.style = highlight_themes.style
                        )
                        """, arguments: arguments)
                }
                try db.execute(sql: """
                    DELETE FROM highlights WHERE set_id = :old AND EXISTS (
                        SELECT 1 FROM highlights kept
                        WHERE kept.set_id = :new AND kept.ref = highlights.ref AND kept.sc = highlights.sc
                          AND kept.ec = highlights.ec AND kept.style = highlights.style
                          AND COALESCE(kept.color, '') = COALESCE(highlights.color, '')
                    )
                    """, arguments: arguments)
                try db.execute(sql: """
                    DELETE FROM highlight_themes WHERE set_id = :old AND EXISTS (
                        SELECT 1 FROM highlight_themes kept
                        WHERE kept.set_id = :new AND kept.color = highlight_themes.color AND kept.style = highlight_themes.style
                    )
                    """, arguments: arguments)
                try db.execute(sql: "DELETE FROM highlight_sets WHERE id = :old", arguments: arguments)
            } else {
                try db.execute(sql: "UPDATE highlight_sets SET id = ? WHERE id = ?", arguments: [new, old])
            }
        }
        let hasLedger = try db.tableExists("personal_sync_ledger")
        for (old, new) in renamed {
            try db.execute(sql: "UPDATE highlights SET set_id = ? WHERE set_id = ?", arguments: [new, old])
            try db.execute(sql: """
                UPDATE highlight_themes SET id = ? || substr(id, length(?) + 1), set_id = ? WHERE set_id = ?
                """, arguments: [new, old, new, old])
            guard hasLedger else { continue }
            try moveHighlightLedgerKeys(db, from: old, to: new)
        }
        return renamed
    }

    /// Rebuilds `quiz_modules` without the NOT NULL on
    /// `questions_per_reading`. Run as a migration runs, with foreign keys
    /// off: dropping the table with them on would take every question.
    static func allowUnknownQuestionsPerReading(in db: Database) throws {
        guard try db.tableExists("quiz_modules"),
              try db.columns(in: "quiz_modules")
                .contains(where: { $0.name == "questions_per_reading" && $0.isNotNull })
        else { return }
        try db.create(table: "quiz_modules_new") { t in
            t.column("id", .text).primaryKey()
            t.column("plan_id", .text).notNull()
            t.column("name", .text).notNull()
            t.column("description", .text)
            t.column("questions_per_reading", .integer)
            t.column("age_groups_json", .text)
        }
        try db.execute(sql: """
            INSERT INTO quiz_modules_new (id, plan_id, name, description, questions_per_reading, age_groups_json)
            SELECT id, plan_id, name, description, questions_per_reading, age_groups_json
            FROM quiz_modules
            """)
        try db.drop(table: "quiz_modules")
        try db.rename(table: "quiz_modules_new", to: "quiz_modules")
    }

    // MARK: - Module CRUD

    func replacePendingModuleConflicts<T: Encodable>(
        moduleId: String,
        type: ModuleType,
        conflicts: [T],
        key: (T) -> String
    ) throws {
        let encoded = try conflicts.map { (key($0), try JSONEncoder().encode($0)) }
        try dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ? AND type = ?",
                arguments: [moduleId, type.rawValue]
            )
            for (entryKey, payload) in encoded {
                try db.execute(
                    sql: "INSERT INTO sync_pending_module_conflicts (module_id, type, entry_key, payload) VALUES (?, ?, ?, ?)",
                    arguments: [moduleId, type.rawValue, entryKey, payload]
                )
            }
        }
    }

    func firstPendingModuleConflicts<T: Decodable>(
        type: ModuleType,
        as _: T.Type
    ) throws -> (moduleId: String, conflicts: [T])? {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT module_id, payload FROM sync_pending_module_conflicts WHERE type = ? ORDER BY module_id, entry_key",
                arguments: [type.rawValue]
            )
            guard let first = rows.first else { return nil }
            let moduleId: String = first["module_id"]
            let conflicts = try rows
                .filter { (row: Row) in (row["module_id"] as String) == moduleId }
                .map { (row: Row) in
                    try JSONDecoder().decode(T.self, from: row["payload"] as Data)
                }
            return (moduleId, conflicts)
        }
    }

    func hasPendingModuleConflicts(moduleId: String) throws -> Bool {
        try dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM sync_pending_module_conflicts WHERE module_id = ? LIMIT 1",
                arguments: [moduleId]
            ) != nil
        }
    }

    func pendingModuleConflictExists(moduleId: String, type: ModuleType, key: String) throws -> Bool {
        try dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM sync_pending_module_conflicts WHERE module_id = ? AND type = ? AND entry_key = ? LIMIT 1",
                arguments: [moduleId, type.rawValue, key]
            ) != nil
        }
    }

    func markPendingModulePublication(moduleId: String, type: ModuleType) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO sync_pending_module_publications (module_id, type) VALUES (?, ?)",
                arguments: [moduleId, type.rawValue]
            )
        }
    }

    func pendingModulePublications(type: ModuleType) throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT module_id FROM sync_pending_module_publications WHERE type = ? ORDER BY module_id",
                arguments: [type.rawValue]
            )
        }
    }

    func clearPendingModulePublication(moduleId: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM sync_pending_module_publications WHERE module_id = ?",
                arguments: [moduleId]
            )
        }
    }

    func removePendingModuleConflict(moduleId: String, type: ModuleType, key: String) throws -> Bool {
        try dbQueue.write { db in
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM sync_pending_module_conflicts WHERE module_id = ? AND type = ? AND entry_key = ? LIMIT 1",
                arguments: [moduleId, type.rawValue, key]
            ) != nil
            guard exists else { throw SyncError.conflictDetected }
            try db.execute(
                sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ? AND type = ? AND entry_key = ?",
                arguments: [moduleId, type.rawValue, key]
            )
            let hasMore = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM sync_pending_module_conflicts WHERE module_id = ? LIMIT 1",
                arguments: [moduleId]
            ) != nil
            if !hasMore {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO sync_pending_module_publications (module_id, type) VALUES (?, ?)",
                    arguments: [moduleId, type.rawValue]
                )
            }
            return hasMore
        }
    }

    func saveModule(_ module: Module) throws {
        try dbQueue.write { db in
            try module.save(db)
        }
    }

    func deleteModule(id: String) throws {
        try dbQueue.write { db in
            try Self.deleteModule(id: id, in: db)
        }
    }

    private static func deleteModule(id: String, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ?",
            arguments: [id]
        )
        try db.execute(
            sql: "DELETE FROM sync_pending_module_publications WHERE module_id = ?",
            arguments: [id]
        )
        _ = try Module.deleteOne(db, key: id)
    }

    /// A module and everything in it, in one transaction, so no reader sees
    /// the module listed with its entries gone.
    func deleteModuleAndEntries(id: String) throws {
        try dbQueue.write { db in
            try Self.deleteAllEntriesForModule(moduleId: id, in: db)
            try Self.deleteModule(id: id, in: db)
        }
    }

    /// An editable collection deleted on another device, removed here as
    /// `deleteAllEntriesForModule` and `deleteModule` remove it, in one
    /// transaction, only while its change count is still `changes`: an edit
    /// made here since the pass read the count survives, and false says so.
    func deleteEditableModule(id: String, ifUnchangedSince changes: Int64) throws -> Bool {
        try dbQueue.write { db in
            guard try Self.collectionChanges(moduleID: id, in: db) == changes else { return false }
            try Self.deleteAllEntriesForModule(moduleId: id, in: db)
            try Self.deleteModule(id: id, in: db)
            return true
        }
    }

    // MARK: - Long-form Book CRUD

    func getBookModules() throws -> [BookModule] {
        try dbQueue.read { db in
            try BookModule.order(Column("title").collating(.localizedCaseInsensitiveCompare)).fetchAll(db)
        }
    }

    func getBookModule(id: String) throws -> BookModule? {
        try dbQueue.read { db in
            try BookModule.fetchOne(db, key: id)
        }
    }

    func getBookSections(moduleId: String) throws -> [BookSection] {
        try dbQueue.read { db in
            try BookSection
                .filter(Column("module_id") == moduleId)
                .order(Column.rowID)
                .fetchAll(db)
        }
    }

    /// Each section's row ID and declared ID, without its text: what a link
    /// into the book needs to know is there.
    func getBookSectionKeys(moduleId: String) throws -> [BookSectionKey] {
        try dbQueue.read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, section_id FROM book_sections WHERE module_id = ? ORDER BY rowid",
                arguments: [moduleId]
            ).map { BookSectionKey(id: $0["id"], sectionId: $0["section_id"]) }
        }
    }

    /// One section's title, without the text under it: naming where each
    /// book was left would otherwise read every one of those sections whole.
    func getBookSectionTitle(id: String) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT title FROM book_sections WHERE id = ?", arguments: [id])
        }
    }

    func getBookSection(id: String) throws -> BookSection? {
        try dbQueue.read { db in
            try BookSection.fetchOne(db, key: id)
        }
    }


    // MARK: - Note Entry CRUD

    /// A save made on this device. Sync imports write rows directly and do
    /// not come through here, so they never mask a deletion made elsewhere.
    ///
    /// A note saved with no media says nothing about it — an import of
    /// text, say — so it keeps the pictures the note has: saving the whole
    /// row to change part of it must not empty the rest. The note may have
    /// come from the Mac under its own id, so the verse finds it too.
    /// Saves a note made here, over whatever is stored: dated by core after
    /// the stored copy and any deletion, and recorded present at that time
    /// (`LampPersonalLedgerStore.saveHeld`, as the Mac's notes are). Its own
    /// `lastModified` is not used. `datedAfter` is another copy's second it
    /// must come after too, as a conflict's choice must come after both.
    /// Returns the second it was stored as.
    @discardableResult
    func saveNoteEntry(_ entry: NoteEntry, datedAfter: Int? = nil) throws -> Int {
        try dbQueue.write { db in
            var entry = entry
            try Self.carryMedia(db, into: &entry)
            return try Self.saveNote(db, &entry, datedAfter: datedAfter)
        }
    }

    /// Saves a note the person imported from a file, with the file's time,
    /// recorded present at that time or now, whichever is later: at the
    /// clock, a presence behind the second it's stored as isn't read as its
    /// record, as core keeps an imported note.
    func saveImportedNoteEntry(_ entry: NoteEntry) throws {
        try dbQueue.write { db in
            var entry = entry
            try Self.carryMedia(db, into: &entry)
            try entry.save(db)
            let own = entry.lastModified.map { LampPersonalSaveStamp.stamp(of: Date(timeIntervalSince1970: Double($0))) } ?? 0
            try Self.recordPersonalPresence(db, .note, entry.id, at: max(Self.nowMilliseconds(), own))
        }
    }

    /// The media a note already has, where the one being saved names none.
    private static func carryMedia(_ db: Database, into entry: inout NoteEntry) throws {
        guard entry.mediaJson == nil else { return }
        entry.mediaJson = try String.fetchOne(db, sql: """
            SELECT media_json FROM note_entries
            WHERE id = ? OR (module_id = ? AND verse_id = ?)
            ORDER BY id = ? DESC LIMIT 1
            """, arguments: [entry.id, entry.moduleId, entry.verseId, entry.id])
    }

    /// A note's stored second, for core's stamps.
    static let noteSecondStatement = "SELECT last_modified FROM note_entries WHERE id = ?"

    /// Writes `note` as a save made here, in the caller's transaction,
    /// dated by core's save stamp. Returns the second it was stored as.
    @discardableResult
    private static func saveNote(
        _ db: Database, _ note: inout NoteEntry, datedAfter: Int? = nil, inserting: Bool = false
    ) throws -> Int {
        var written = note
        _ = try LampPersonalLedgerStore.saveHeld(
            db, .note, note.id, storedSecondStatement: noteSecondStatement,
            held: .nothing, datedAfter: datedAfter, now: nowMilliseconds()
        ) { stamp in
            written.lastModified = Int(stamp / 1_000)
            if inserting { try written.insert(db) } else { try written.save(db) }
        }
        note = written
        return written.lastModified ?? 0
    }

    /// Records the deletion of note `id`, made here, after the save it
    /// removes (`deletionStamp`): read before its row goes.
    private static func recordNoteDeletion(_ db: Database, _ id: String) throws {
        try LampPersonalLedgerStore.recordDeletion(
            db, .note, id, storedSecondStatement: noteSecondStatement, now: nowMilliseconds()
        )
    }

    /// Empties a notes or writing module, each entry deleted as if one at a
    /// time: every deletion goes in the ledger, so it reaches the devices
    /// that still hold the entry rather than being merged back from them.
    func resetPersonalModule(moduleId: String) throws {
        try dbQueue.write { db in
            for id in try String.fetchAll(db, sql: "SELECT id FROM note_entries WHERE module_id = ?", arguments: [moduleId]) {
                try Self.recordNoteDeletion(db, id)
            }
            for id in try String.fetchAll(db, sql: "SELECT id FROM devotional_entries WHERE module_id = ?", arguments: [moduleId]) {
                try noteWritingDeletedHere(db, id)
                try Self.recordWritingDeletion(db, id)
            }
            try db.execute(sql: "DELETE FROM note_entries WHERE module_id = ?", arguments: [moduleId])
            try db.execute(sql: "DELETE FROM devotional_entries WHERE module_id = ?", arguments: [moduleId])
        }
    }

    func deleteNoteEntry(id: String) throws {
        try dbQueue.write { db in
            guard try NoteEntry.exists(db, key: id) else { return }
            try Self.recordNoteDeletion(db, id)
            try NoteEntry.deleteOne(db, key: id)
        }
    }

    func getNoteEntry(id: String) throws -> NoteEntry? {
        try dbQueue.read { db in
            try NoteEntry.fetchOne(db, key: id)
        }
    }

    /// Saves a chapter's notes as the notes panel holds them, in one
    /// transaction, changing only what the person changed.
    ///
    /// `base` is the chapter as the panel last loaded or saved it, so what
    /// the person did is the difference between it and `notes`, never
    /// between `notes` and the chapter as it now stands: a sync may have
    /// brought a note, or changed one, while the panel was open, and neither
    /// is the person's doing.
    ///
    /// - A note that differs from its base is written: under the id it
    ///   already has, whichever app named it, keeping a title another app
    ///   gave it, newly dated, and recorded as present.
    /// - A note in the base that the person took out, or emptied, is
    ///   deleted, and only that is recorded as a deletion.
    /// - Anything else is left as it is, including a note with no text of
    ///   its own, only a title or footnotes, that nobody touched.
    ///
    /// The panel once deleted every note in the chapter and wrote them all
    /// back under ids of its own, so each save told the other devices that
    /// every note in the chapter had been deleted, the Mac's own among them,
    /// which the Mac then carried out.
    func saveChapterNotes(
        _ notes: [NoteEntry], base: [NoteEntry], moduleId: String, book: Int, chapter: Int
    ) throws {
        let before = Dictionary(base.map { ($0.verseId, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(notes.map { ($0.verseId, $0) }, uniquingKeysWith: { first, _ in first })
        try dbQueue.write { db in
            var here = Dictionary(grouping: try NoteEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("id"))
                .fetchAll(db), by: \.verseId)
            for var note in notes where !Self.isBlank(note) {
                if let was = before[note.verseId], !Self.noteChanged(from: was, to: note) { continue }
                var rows = here.removeValue(forKey: note.verseId) ?? []
                guard !rows.isEmpty else {
                    // Inserted, never saved over: a note in another module
                    // can hold the same id, and is not this one.
                    try Self.saveNote(db, &note, inserting: true)
                    continue
                }
                // The row the panel names, or failing that the newest. The same
                // note again under a second id, from before notes kept theirs,
                // is removed, but not deleted, so not recorded.
                let current = rows.first { $0.id == note.id }
                    ?? rows.max { ($0.lastModified ?? 0) < ($1.lastModified ?? 0) }!
                for duplicate in rows where duplicate.id != current.id { _ = try duplicate.delete(db) }
                note.id = current.id
                if note.mediaJson == nil { note.mediaJson = current.mediaJson }
                // The panel names a note by its verses; a title another app
                // gave it stays.
                if let title = current.title, !Self.isVerseLabel(title) { note.title = title }
                // Dated after every row on the verse, since it takes the place
                // of the newest, under one id.
                try Self.saveNote(db, &note, datedAfter: rows.compactMap(\.lastModified).max())
            }
            for (verse, was) in before {
                // Taken out of the chapter, or emptied of what it had.
                let removed = after[verse].map { Self.isBlank($0) && !Self.isBlank(was) } ?? true
                guard removed else { continue }
                for row in here.removeValue(forKey: verse) ?? [] {
                    try Self.recordNoteDeletion(db, row.id)
                    _ = try row.delete(db)
                }
            }
        }
    }

    /// A note with nothing in it, which the panel holds for a note taken out.
    static func isBlank(_ note: NoteEntry) -> Bool {
        note.content.isEmpty && (note.footnotes ?? []).isEmpty
    }

    /// Whether a note says something different. Not its title, which the
    /// panel only ever sets to its verses.
    static func noteChanged(from current: NoteEntry, to note: NoteEntry) -> Bool {
        let footnotes = { (entry: NoteEntry) in (entry.footnotes ?? []).map { [$0.id, $0.plainText] } }
        return current.content != note.content
            || (current.verseRefs ?? []) != (note.verseRefs ?? [])
            || footnotes(current) != footnotes(note)
            || (note.mediaJson != nil && !LampSyncJSONComparison.sameValue(current.mediaJson, note.mediaJson))
    }

    /// A title the notes panel made from a note's verses.
    static func isVerseLabel(_ title: String) -> Bool {
        title == "General Notes" || title.wholeMatch(of: #/vv?\.\d+(-\d+)?/#) != nil
    }

    func getNotesForChapter(moduleId: String, book: Int, chapter: Int) throws -> [NoteEntry] {
        try dbQueue.read { db in
            try NoteEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("verse"))
                .fetchAll(db)
        }
    }

    func getNotesForVerse(moduleId: String, verseId: Int) throws -> [NoteEntry] {
        try dbQueue.read { db in
            try NoteEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("verse_id") == verseId)
                .fetchAll(db)
        }
    }

    /// Get all notes for a specific book (all chapters)
    func getAllNotesForBook(moduleId: String, book: Int) throws -> [NoteEntry] {
        try dbQueue.read { db in
            try NoteEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("book") == book)
                .order(Column("chapter"), Column("verse"))
                .fetchAll(db)
        }
    }

    /// Get list of book numbers that have notes for a module
    func getBookNumbersWithNotes(moduleId: String) throws -> [Int] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT book FROM note_entries
                WHERE module_id = ?
                ORDER BY book
                """, arguments: [moduleId])
            return rows.compactMap { $0["book"] as Int? }
        }
    }

    // MARK: - Commentary Book CRUD

    func saveCommentaryBook(_ book: CommentaryBook) throws {
        try dbQueue.write { db in
            try book.save(db)
        }
    }

    func getCommentaryBook(moduleId: String, bookNumber: Int) throws -> CommentaryBook? {
        try dbQueue.read { db in
            try CommentaryBook
                .filter(Column("module_id") == moduleId)
                .filter(Column("book_number") == bookNumber)
                .fetchOne(db)
        }
    }

    func getCommentaryBooks(moduleId: String) throws -> [CommentaryBook] {
        try dbQueue.read { db in
            try CommentaryBook
                .filter(Column("module_id") == moduleId)
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    // MARK: - Commentary Unit CRUD

    func saveCommentaryUnit(_ unit: CommentaryUnit) throws {
        try dbQueue.write { db in
            try unit.save(db)
        }
    }

    func getCommentaryUnitsForVerse(moduleId: String, verseId: Int) throws -> [CommentaryUnit] {
        // verseId is in BBCCCVVV format
        try dbQueue.read { db in
            // Find units where verseId falls within the sv-ev range
            try CommentaryUnit
                .filter(Column("module_id") == moduleId)
                .filter(Column("sv") <= verseId)
                .filter(Column("ev") >= verseId || Column("ev") == nil && Column("sv") == verseId)
                .order(Column("order_index"))
                .fetchAll(db)
        }
    }

    func getCommentaryUnitsForVerseRange(moduleId: String, startVerse: Int, endVerse: Int) throws -> [CommentaryUnit] {
        try dbQueue.read { db in
            // Find units that overlap with the given range
            try CommentaryUnit
                .filter(Column("module_id") == moduleId)
                .filter(Column("sv") <= endVerse)
                .filter(Column("ev") >= startVerse || Column("ev") == nil && Column("sv") >= startVerse && Column("sv") <= endVerse)
                .order(Column("order_index"))
                .fetchAll(db)
        }
    }

    func getChildCommentaryUnits(parentId: String) throws -> [CommentaryUnit] {
        try dbQueue.read { db in
            try CommentaryUnit
                .filter(Column("parent_id") == parentId)
                .order(Column("order_index"))
                .fetchAll(db)
        }
    }

    func getCommentaryUnitsByType(moduleId: String, unitType: CommentaryUnitType) throws -> [CommentaryUnit] {
        try dbQueue.read { db in
            try CommentaryUnit
                .filter(Column("module_id") == moduleId)
                .filter(Column("unit_type") == unitType.rawValue)
                .order(Column("order_index"))
                .fetchAll(db)
        }
    }

    // MARK: - Commentary Series CRUD

    /// Save a commentary series to the database
    func saveCommentarySeries(_ series: CommentarySeries) throws {
        try dbQueue.write { db in
            try series.save(db)
        }
    }

    /// Get a commentary series by ID
    func getCommentarySeries(id: String) throws -> CommentarySeries? {
        try dbQueue.read { db in
            try CommentarySeries.fetchOne(db, key: id)
        }
    }

    /// Get all commentary series
    func getAllCommentarySeries() throws -> [CommentarySeries] {
        try dbQueue.read { db in
            try CommentarySeries
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Delete a commentary series by ID
    func deleteCommentarySeries(id: String) throws {
        try dbQueue.write { db in
            _ = try CommentarySeries.deleteOne(db, key: id)
        }
    }

    /// Get all modules that belong to a specific series
    func getModulesForSeries(seriesId: String) throws -> [Module] {
        try dbQueue.read { db in
            try Module
                .filter(Column("series_id") == seriesId)
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Get all commentary books for a specific series
    func getCommentaryBooksForSeries(seriesId: String) throws -> [CommentaryBook] {
        try dbQueue.read { db in
            // Get all modules that belong to this series
            let moduleIds = try Module
                .filter(Column("series_id") == seriesId)
                .fetchAll(db)
                .map { $0.id }

            guard !moduleIds.isEmpty else { return [] }

            // Get all books for these modules
            return try CommentaryBook
                .filter(moduleIds.contains(Column("module_id")))
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    // MARK: - Commentary Series Queries (Legacy - uses series_full field)

    /// Get all unique series names (full names) from commentary books
    func getCommentarySeriesNames() throws -> [String] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT series_full FROM commentary_books
                WHERE series_full IS NOT NULL
                ORDER BY series_full
            """)
            return rows.compactMap { $0["series_full"] as String? }
        }
    }

    /// The volume a series, by name, has for a book, inside a read.
    static func commentaryBook(seriesFull: String, bookNumber: Int, in db: Database) throws -> CommentaryBook? {
        try CommentaryBook
            .filter(Column("series_full") == seriesFull)
            .filter(Column("book_number") == bookNumber)
            .fetchOne(db)
    }

    /// A module's volume for a book, inside a read: the module compared by
    /// its bytes, as a link names it.
    static func commentaryBook(moduleID: String, bookNumber: Int, in db: Database) throws -> CommentaryBook? {
        // Bound, an id holding a NUL would end at it.
        guard !moduleID.utf8.contains(0) else { return nil }
        return try CommentaryBook.fetchOne(db, sql: """
            SELECT * FROM commentary_books WHERE module_id = ? COLLATE BINARY AND book_number = ?
            """, arguments: [moduleID, bookNumber])
    }

    /// The commentary panel's pages of a series, a chapter range or the
    /// page of no chapter, in one read; none if the series lacks the book.
    func commentaryPanelPages(seriesFull: String, bookNumber: Int, chapters: CommentaryPanelChapters) throws -> CommentaryPanelContent? {
        try dbQueue.read { db in
            guard let book = try Self.commentaryBook(seriesFull: seriesFull, bookNumber: bookNumber, in: db) else { return nil }
            return try CommentaryPanelPages.load(in: db, book: book, series: seriesFull, chapters: chapters)
        }
    }

    /// The commentary panel's pages of a series for a chapter range.
    func commentaryPanelPages(seriesFull: String, bookNumber: Int, chapters: ClosedRange<Int>) throws -> CommentaryPanelContent? {
        try commentaryPanelPages(seriesFull: seriesFull, bookNumber: bookNumber, chapters: .numbered(chapters))
    }

    /// What a front-matter place opens, in one read; nil where this
    /// database has no volume of its module for the book.
    func commentaryFrontMatter(_ place: CommentaryFrontMatterPlace, fontSize: Double) throws -> CommentaryFrontMatterLoad? {
        try dbQueue.read { db in
            guard let book = try Self.commentaryBook(moduleID: place.moduleID, bookNumber: place.bookNumber, in: db) else { return nil }
            return try CommentaryFrontMatterPages.load(in: db, book: book, place: place, fontSize: fontSize)
        }
    }

    /// A series' front-matter sections for a book, in one read; nil if the
    /// series lacks the book.
    func commentaryFrontMatterContents(seriesFull: String, bookNumber: Int) throws -> CommentaryFrontMatterContents? {
        try dbQueue.read { db in
            guard let book = try Self.commentaryBook(seriesFull: seriesFull, bookNumber: bookNumber, in: db) else { return nil }
            return try CommentaryFrontMatterPages.contents(in: db, book: book, series: seriesFull)
        }
    }

    /// Get all commentary books (for module manager grouping)
    func getAllCommentaryBooks() throws -> [CommentaryBook] {
        try dbQueue.read { db in
            try CommentaryBook
                .order(Column("series_full"), Column("book_number"))
                .fetchAll(db)
        }
    }

    // MARK: - Dictionary Entry CRUD

    func saveDictionaryEntry(_ entry: DictionaryEntry) throws {
        try dbQueue.write { db in
            try entry.save(db)
            try Self.writeSearchText(of: entry, in: db)
        }
    }

    /// The record doesn't carry its search text, so a saved entry has it
    /// written beside it, or an edited one would be found by its old senses.
    private static func writeSearchText(of entry: DictionaryEntry, in db: Database) throws {
        try db.execute(
            sql: "UPDATE dictionary_entries SET search_text = ? WHERE id = ?",
            arguments: [DictionarySearchText.text(fromSensesJSON: entry.sensesJson), entry.id]
        )
    }

    func getDictionaryEntry(moduleId: String, key: String) throws -> DictionaryEntry? {
        try dbQueue.read { db in
            try DictionaryEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("key") == key)
                .fetchOne(db)
        }
    }

    /// An entry by its key in any case, as a lexicon's own reference names
    /// one: keys match without regard to case.
    func getDictionaryEntry(moduleId: String, matchingKey key: String) throws -> DictionaryEntry? {
        try dbQueue.read { db in
            try DictionaryEntry.matching(key: key, in: moduleId).fetchOne(db)
        }
    }

    func getDictionaryEntry(id: String) throws -> DictionaryEntry? {
        try dbQueue.read { db in
            try DictionaryEntry
                .filter(Column("id") == id)
                .fetchOne(db)
        }
    }

    func getDictionaryEntries(moduleId: String, keys: [String]) throws -> [DictionaryEntry] {
        try dbQueue.read { db in
            try DictionaryEntry
                .filter(Column("module_id") == moduleId)
                .filter(keys.contains(Column("key")))
                .fetchAll(db)
        }
    }

    // MARK: - Devotional Entry CRUD

    func saveDevotionalEntry(_ entry: DevotionalEntry) throws {
        do {
            // Debug: Log what we're about to save
            print("[ModuleDatabase] Saving entry '\(entry.title)' with mediaJson: \(entry.mediaJson?.prefix(50) ?? "nil")")

            try write { db in
                try entry.save(db)
                try Self.recordPersonalPresence(db, .devotional, entry.id)

                // Debug: Immediately read back to verify
                if let savedEntry = try DevotionalEntry.fetchOne(db, key: entry.id) {
                    print("[ModuleDatabase] Verified save - mediaJson in DB: \(savedEntry.mediaJson?.prefix(50) ?? "nil")")
                } else {
                    print("[ModuleDatabase] WARNING: Could not read back saved entry!")
                }
            }
        } catch {
            print("[ModuleDatabase] Error saving devotional entry: \(error)")
            print("[ModuleDatabase] Entry ID: \(entry.id), Title: \(entry.title)")
            throw error
        }
    }

    /// How a save of a writing held in an editor came out.
    enum HeldWritingSave: Equatable {
        /// Stored as this second.
        case saved(Int)
        /// Stored as this second, putting back a writing deleted on another
        /// device while it was held here.
        case putBack(Int)
        /// A copy saved in a later second is stored: nothing written.
        case newer
        /// Deleted on this device while it was held: nothing written.
        case notStored
    }

    /// A writing's stored second, for core's held save and its deletions.
    static let writingSecondStatement = "SELECT last_modified FROM devotional_entries WHERE id = ?"

    /// Saves an edit of a writing held in an editor, over the copy stored at
    /// `base`, the second it was opened or last saved at. Checked, dated
    /// after the stored copy and any deletion, written and recorded in one
    /// transaction, by core's held save (`LampPersonalLedgerStore.saveHeld`),
    /// as the Mac saves. Its own `lastModified` is not used: the save is
    /// dated by the stamp. Deleted on another device meanwhile, the writing
    /// is put back, as on the Mac: an edit made after a deletion arrived
    /// wins. Deleted on this device, it isn't.
    func saveHeldDevotionalEntry(_ entry: DevotionalEntry, over base: Int?) throws -> HeldWritingSave {
        try write { db in
            let savedAt = base ?? 0
            let deletedHere = writingsDeletedHere[LampExactID(entry.id)].map { savedAt <= $0 } ?? false
            let stored = try DevotionalEntry.exists(db, key: entry.id)
            var second = 0
            let outcome = try LampPersonalLedgerStore.saveHeld(
                db, .devotional, entry.id, storedSecondStatement: Self.writingSecondStatement,
                held: deletedHere ? .copy(savedAt: savedAt) : .copyOrNone(savedAt: savedAt),
                now: Self.nowMilliseconds()
            ) { stamp in
                var dated = entry
                second = Int(stamp / 1_000)
                dated.lastModified = second
                try dated.save(db)
            }
            switch outcome {
            case .saved: return stored ? .saved(second) : .putBack(second)
            case .newer: return .newer
            case .notStored: return .notStored
            }
        }
    }

    /// Saves edits kept beside a newer version again, over the copy they
    /// were kept as, stored at `second`. Nil, writing nothing, where that
    /// copy was edited elsewhere since, or deleted: it's left, and the edits
    /// go to a new copy. Returns the second it was stored as.
    func saveKeptCopyEntry(_ entry: DevotionalEntry, over second: Int) throws -> Int? {
        try write { db in
            var stored = 0
            let outcome = try LampPersonalLedgerStore.saveHeld(
                db, .devotional, entry.id, storedSecondStatement: Self.writingSecondStatement,
                held: .copy(savedAt: second), now: Self.nowMilliseconds()
            ) { stamp in
                var dated = entry
                stored = Int(stamp / 1_000)
                dated.lastModified = stored
                try dated.save(db)
            }
            guard case .saved = outcome else { return nil }
            return stored
        }
    }

    /// Saves a writing made here that no editor held, a new one or a copy:
    /// dated after any copy stored and any deletion, as a held save is.
    /// Returns the second it was stored as. `datedAfter` is another copy's
    /// second it must come after too: a conflict's, which the person is
    /// choosing between. One dated so late that nothing comes after it
    /// throws, writing nothing.
    func saveNewDevotionalEntry(_ entry: DevotionalEntry, datedAfter: Int? = nil) throws -> Int {
        try write { db in
            var second = 0
            _ = try LampPersonalLedgerStore.saveHeld(
                db, .devotional, entry.id, storedSecondStatement: Self.writingSecondStatement,
                held: .nothing, datedAfter: datedAfter, now: Self.nowMilliseconds()
            ) { stamp in
                var dated = entry
                second = Int(stamp / 1_000)
                dated.lastModified = second
                try dated.save(db)
            }
            return second
        }
    }

    /// Deletes a writing the person deleted here. `copySavedAt` is the second
    /// of the copy they deleted, as their list showed it: noted even when sync
    /// took the row away first, so a save still on its way doesn't put back
    /// what they deleted.
    func deleteDevotionalEntry(id: String, copySavedAt: Int? = nil) throws {
        try dbQueue.write { db in
            guard try DevotionalEntry.exists(db, key: id) else {
                if let copySavedAt { noteWritingDeletedHere(db, id, second: copySavedAt) }
                return
            }
            try noteWritingDeletedHere(db, id)
            try Self.recordWritingDeletion(db, id)
            try DevotionalEntry.deleteOne(db, key: id)
        }
    }

    /// Records the deletion of writing `id`, made here, after the save it
    /// removes: read before its row goes.
    static func recordWritingDeletion(_ db: Database, _ id: String) throws {
        try LampPersonalLedgerStore.recordDeletion(
            db, .devotional, id, storedSecondStatement: writingSecondStatement, now: nowMilliseconds()
        )
    }

    /// A writing the person is deleting on this device, noted with the
    /// second of the copy going, inside the write that deletes it. An undated
    /// copy is noted as of now: an editor holding it was given the time it
    /// opened it.
    func noteWritingDeletedHere(_ db: Database, _ id: String) throws {
        let second: Int? = try Row.fetchOne(db, sql: Self.writingSecondStatement, arguments: [id])?[0]
        noteWritingDeletedHere(db, id, second: second ?? Int(Date().timeIntervalSince1970))
    }

    /// Noted once the write commits, so a deletion rolled back leaves no
    /// note; still before any later write, so saves are judged in turn.
    private func noteWritingDeletedHere(_ db: Database, _ id: String, second: Int) {
        db.afterNextTransaction(onCommit: { [weak self] _ in
            guard let self else { return }
            let key = LampExactID(id)
            self.writingsDeletedHere[key] = max(self.writingsDeletedHere[key] ?? .min, second)
        })
    }

    func getDevotionalEntry(id: String) throws -> DevotionalEntry? {
        try dbQueue.read { db in
            try DevotionalEntry.fetchOne(db, key: id)
        }
    }

    func getDevotionalsForDate(moduleId: String, date: String) throws -> [DevotionalEntry] {
        try dbQueue.read { db in
            try DevotionalEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("date") == date)
                .fetchAll(db)
        }
    }

    func getDevotionalsWithTag(moduleId: String, tag: String) throws -> [DevotionalEntry] {
        try dbQueue.read { db in
            try DevotionalEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("tags").like("%\(tag)%"))
                .fetchAll(db)
        }
    }

    /// Get devotionals by subscription ID
    func getDevotionalsForSubscription(subscriptionId: String) throws -> [DevotionalEntry] {
        try dbQueue.read { db in
            try DevotionalEntry
                .filter(Column("subscription_id") == subscriptionId)
                .fetchAll(db)
        }
    }

    /// Delete all devotionals for a subscription
    func deleteDevotionalsForSubscription(subscriptionId: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM devotional_entries WHERE subscription_id = ?", arguments: [subscriptionId])
        }
    }

    // MARK: - Publication CRUD

    func savePublication(_ publication: DevotionalPublication) throws {
        try dbQueue.write { db in
            try publication.save(db)
        }
    }

    func deletePublication(id: String) throws {
        try dbQueue.write { db in
            _ = try DevotionalPublication.deleteOne(db, key: id)
        }
    }

    func getPublication(id: String) throws -> DevotionalPublication? {
        try dbQueue.read { db in
            try DevotionalPublication.fetchOne(db, key: id)
        }
    }

    func getAllPublications() throws -> [DevotionalPublication] {
        try dbQueue.read { db in
            try DevotionalPublication.fetchAll(db)
        }
    }

    func getPublicationsForModule(moduleId: String) throws -> [DevotionalPublication] {
        try dbQueue.read { db in
            try DevotionalPublication
                .filter(Column("module_id") == moduleId)
                .fetchAll(db)
        }
    }

    // MARK: - Subscription CRUD

    func saveSubscription(_ subscription: DevotionalSubscription) throws {
        try dbQueue.write { db in
            try subscription.save(db)
        }
    }

    func deleteSubscription(id: String) throws {
        try dbQueue.write { db in
            _ = try DevotionalSubscription.deleteOne(db, key: id)
        }
    }

    func getSubscription(id: String) throws -> DevotionalSubscription? {
        try dbQueue.read { db in
            try DevotionalSubscription.fetchOne(db, key: id)
        }
    }

    func getAllSubscriptions() throws -> [DevotionalSubscription] {
        try dbQueue.read { db in
            try DevotionalSubscription.fetchAll(db)
        }
    }

    func getEnabledSubscriptions() throws -> [DevotionalSubscription] {
        try dbQueue.read { db in
            try DevotionalSubscription
                .filter(Column("is_enabled") == 1)
                .fetchAll(db)
        }
    }

    func updateSubscriptionLastSynced(id: String, lastSynced: Date, version: Int) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    UPDATE devotional_subscriptions
                    SET last_synced = ?, last_remote_version = ?
                    WHERE id = ?
                """,
                arguments: [Int(lastSynced.timeIntervalSince1970), version, id]
            )
        }
    }

    func toggleSubscriptionEnabled(id: String, enabled: Bool) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE devotional_subscriptions SET is_enabled = ? WHERE id = ?",
                arguments: [enabled ? 1 : 0, id]
            )
        }
    }

    // MARK: - Bulk Operations

    func deleteAllEntriesForModule(moduleId: String) throws {
        try dbQueue.write { db in
            try Self.deleteAllEntriesForModule(moduleId: moduleId, in: db)
        }
    }

    static func deleteAllEntriesForModule(moduleId: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM dictionary_entries WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM dictionary_articles WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM commentary_units WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM commentary_front_matter WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM commentary_books WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM devotional_entries WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM note_entries WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM book_sections WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM book_modules WHERE id = ?", arguments: [moduleId])
        // Delete highlights before their sets because of the foreign key.
        try db.execute(sql: "DELETE FROM highlights WHERE set_id IN (SELECT id FROM highlight_sets WHERE module_id = ?)", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM highlight_sets WHERE module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM quiz_questions WHERE quiz_module_id = ?", arguments: [moduleId])
        try db.execute(sql: "DELETE FROM quiz_modules WHERE id = ?", arguments: [moduleId])
    }

    func importDictionaryEntries(_ entries: [DictionaryEntry]) throws {
        try dbQueue.write { db in
            for entry in entries {
                try entry.save(db)
                try Self.writeSearchText(of: entry, in: db)
            }
        }
    }

    func importCommentaryBook(_ book: CommentaryBook) throws {
        try dbQueue.write { db in
            try book.save(db)
        }
    }

    func importCommentaryUnits(_ units: [CommentaryUnit]) throws {
        try dbQueue.write { db in
            for unit in units {
                try unit.save(db)
            }
        }
    }

    func importDevotionalEntries(_ entries: [DevotionalEntry]) throws {
        try dbQueue.write { db in
            for entry in entries {
                try entry.save(db)
            }
        }
    }

    /// Delete a commentary book and all its units
    func deleteCommentaryBook(moduleId: String) throws {
        try dbQueue.write { db in
            // Delete units first (foreign key constraint)
            try db.execute(sql: "DELETE FROM commentary_units WHERE module_id = ?", arguments: [moduleId])
            try db.execute(sql: "DELETE FROM commentary_front_matter WHERE module_id = ?", arguments: [moduleId])
            // Delete the book record
            try db.execute(sql: "DELETE FROM commentary_books WHERE module_id = ?", arguments: [moduleId])
        }
    }

    // MARK: - Translation CRUD

    func saveTranslation(_ translation: TranslationModule) throws {
        try dbQueue.write { db in
            try translation.save(db)
        }
    }

    func deleteTranslation(id: String) throws {
        try dbQueue.write { db in
            _ = try TranslationModule.deleteOne(db, key: id)
        }
        // Plan metadata is keyed by translation id, which can't see content changes
        PlanMetaDataCache.shared.invalidate(translationID: id)
    }

    func getTranslation(id: String) throws -> TranslationModule? {
        try dbQueue.read { db in
            try TranslationModule.fetchOne(db, key: id)
        }
    }

    func getAllTranslations(bundledOnly: Bool? = nil) throws -> [TranslationModule] {
        try dbQueue.read { db in
            if let bundledOnly = bundledOnly {
                return try TranslationModule
                    .filter(Column("is_bundled") == (bundledOnly ? 1 : 0))
                    .order(Column("name"))
                    .fetchAll(db)
            } else {
                return try TranslationModule
                    .order(Column("name"))
                    .fetchAll(db)
            }
        }
    }

    func getTranslationsByLanguage(_ language: String) throws -> [TranslationModule] {
        try dbQueue.read { db in
            try TranslationModule
                .filter(Column("language") == language)
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    // MARK: - Translation Book CRUD

    func saveTranslationBook(_ book: TranslationBook) throws {
        try dbQueue.write { db in
            try book.save(db)
        }
    }

    func getTranslationBook(translationId: String, bookNumber: Int) throws -> TranslationBook? {
        try dbQueue.read { db in
            try TranslationBook
                .filter(Column("translation_id") == translationId)
                .filter(Column("book_number") == bookNumber)
                .fetchOne(db)
        }
    }

    func getTranslationBooks(translationId: String) throws -> [TranslationBook] {
        try dbQueue.read { db in
            try TranslationBook
                .filter(Column("translation_id") == translationId)
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    // MARK: - Translation Verse CRUD

    func saveTranslationVerse(_ verse: TranslationVerse) throws {
        try dbQueue.write { db in
            try verse.save(db)
        }
    }

    func getVerse(translationId: String, ref: Int) throws -> TranslationVerse? {
        try dbQueue.read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("ref") == ref)
                .fetchOne(db)
        }
    }

    func getVerses(translationIds: [String], ref: Int) throws -> [String: TranslationVerse] {
        try dbQueue.read { db in
            let verses = try TranslationVerse
                .filter(translationIds.contains(Column("translation_id")))
                .filter(Column("ref") == ref)
                .fetchAll(db)
            return Dictionary(uniqueKeysWithValues: verses.map { ($0.translationId, $0) })
        }
    }

    func getChapter(translationId: String, book: Int, chapter: Int) throws -> ChapterContent {
        try dbQueue.read { db in
            let verses = try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("verse"))
                .fetchAll(db)

            let headings = try TranslationHeading
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("before_verse"))
                .fetchAll(db)

            return ChapterContent(verses: verses, headings: headings)
        }
    }

    /// Get multiple consecutive chapters for continuous scrolling
    func getChapters(translationId: String, chapters: [(book: Int, chapter: Int)]) throws -> [ChapterContent] {
        try dbQueue.read { db in
            var results: [ChapterContent] = []
            for (book, chapter) in chapters {
                let verses = try TranslationVerse
                    .filter(Column("translation_id") == translationId)
                    .filter(Column("book") == book)
                    .filter(Column("chapter") == chapter)
                    .order(Column("verse"))
                    .fetchAll(db)

                let headings = try TranslationHeading
                    .filter(Column("translation_id") == translationId)
                    .filter(Column("book") == book)
                    .filter(Column("chapter") == chapter)
                    .order(Column("before_verse"))
                    .fetchAll(db)

                results.append(ChapterContent(verses: verses, headings: headings))
            }
            return results
        }
    }

    func getVerseRange(translationId: String, startRef: Int, endRef: Int) throws -> [TranslationVerse] {
        try dbQueue.read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("ref") >= startRef)
                .filter(Column("ref") <= endRef)
                .order(Column("ref"))
                .fetchAll(db)
        }
    }

    /// Summary statistics for a verse range, without loading the full rows.
    /// See `BundledModuleDatabase.getVerseRangeStats`.
    func getVerseRangeStats(translationId: String, startRef: Int, endRef: Int) throws -> VerseRangeStats {
        try dbQueue.read { db in
            try VerseRangeStats.fetch(db, translationId: translationId, startRef: startRef, endRef: endRef)
        }
    }

    func getChapterCount(translationId: String, book: Int) throws -> Int {
        try dbQueue.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT MAX(chapter) as max_chapter
                FROM translation_verses
                WHERE translation_id = ? AND book = ?
            """, arguments: [translationId, book])
            return row?["max_chapter"] ?? 0
        }
    }

    func getVerseCount(translationId: String, book: Int, chapter: Int) throws -> Int {
        try dbQueue.read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .fetchCount(db)
        }
    }

    /// The titles the translation keeps as verse rows: its verse-0 refs.
    func titleVerses(translationId: String) throws -> Set<Int> {
        try dbQueue.read { db in
            // By `ref`, which the (translation_id, ref) index covers: on
            // `verse` it read every row of the translation (Codex: BSB,
            // 20,387 page misses against 138)
            Set(try Int.fetchAll(db, sql: """
                SELECT ref FROM translation_verses
                WHERE translation_id = ? AND ref % 1000 = 0
                """, arguments: [translationId]))
        }
    }

    func getVerseNumbers(translationId: String, book: Int, chapter: Int) throws -> [Int] {
        try dbQueue.read { db in
            try Int.fetchAll(db, TranslationVerse
                .select(Column("verse"))
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("verse")))
        }
    }

    func getTotalVerseCount(translationId: String) throws -> Int {
        try dbQueue.read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .fetchCount(db)
        }
    }

    func countStrongsOccurrences(
        translationId: String,
        strongsNum: String,
        bookRange: ClosedRange<Int>? = nil
    ) throws -> Int {
        try dbQueue.read { db in
            try StrongsVerseQuery.count(in: db, translationId: translationId, key: strongsNum, bookRange: bookRange)
        }
    }

    func searchVersesByStrongs(
        translationId: String,
        strongsNum: String,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int = 50
    ) throws -> [TranslationSearchResult] {
        try dbQueue.read { db in
            try StrongsVerseQuery.verses(
                in: db, translationId: translationId, key: strongsNum, bookRange: bookRange, limit: limit
            )
        }
    }

    func getLastVerseRef(translationId: String, book: Int, chapter: Int) throws -> Int {
        try dbQueue.read { db in
            let ref = try Int.fetchOne(db, sql: """
                SELECT MAX(ref) FROM translation_verses
                WHERE translation_id = ? AND book = ? AND chapter = ?
            """, arguments: [translationId, book, chapter])
            return ref ?? 0
        }
    }

    func verseExists(translationId: String, ref: Int) throws -> Bool {
        try dbQueue.read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("ref") == ref)
                .fetchCount(db) > 0
        }
    }

    // MARK: - Translation Heading CRUD

    func saveTranslationHeading(_ heading: TranslationHeading) throws {
        try dbQueue.write { db in
            try heading.save(db)
        }
    }

    func getHeadingsForChapter(translationId: String, book: Int, chapter: Int) throws -> [TranslationHeading] {
        try dbQueue.read { db in
            try TranslationHeading
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("before_verse"))
                .fetchAll(db)
        }
    }

    // MARK: - Translation FTS Search

    func searchVerses(
        query: String,
        translationIds: Set<String>? = nil,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int = 50
    ) throws -> [TranslationSearchResult] {
        return try dbQueue.read { db in
            try TranslationVerseSearch.results(
                in: db,
                query: LampSearchQuery(query),
                translationIds: translationIds,
                bookRange: bookRange,
                limit: limit
            )
        }
    }

    // MARK: - Translation Bulk Operations

    /// Import a complete translation with batched inserts for performance
    func importTranslation(
        _ translation: TranslationModule,
        books: [TranslationBook],
        verses: [TranslationVerse],
        headings: [TranslationHeading]
    ) throws {
        try dbQueue.write { db in
            // Retire the previous translation in the same transaction as its
            // replacement. A failed child insert restores metadata and rows.
            try db.execute(
                sql: "DELETE FROM translation_headings WHERE translation_id = ?",
                arguments: [translation.id]
            )
            try db.execute(
                sql: "DELETE FROM translation_verses WHERE translation_id = ?",
                arguments: [translation.id]
            )
            try db.execute(
                sql: "DELETE FROM translation_books WHERE translation_id = ?",
                arguments: [translation.id]
            )
            try db.execute(sql: "DELETE FROM translations WHERE id = ?", arguments: [translation.id])
            try translation.insert(db)

            // Batch insert books
            for book in books {
                try book.insert(db)
            }

            // Batch insert verses (in chunks for memory efficiency)
            let verseChunkSize = 1000
            for chunk in verses.chunked(into: verseChunkSize) {
                for verse in chunk {
                    try verse.insert(db)
                }
            }

            // Batch insert headings
            for heading in headings {
                try heading.insert(db)
            }
        }
        // Plan metadata is keyed by translation id, which can't see content changes
        PlanMetaDataCache.shared.invalidate(translationID: translation.id)
    }

    // MARK: - Plan Queries (User Plans)

    /// Get all user plans
    func getAllPlans() throws -> [Plan] {
        try dbQueue.read { db in
            try Plan.order(Column("name")).fetchAll(db)
        }
    }

    /// Plans taken in from a file, with that file: what the library holds of
    /// them. A plan keeps its file in its own row, as a translation does,
    /// and has no row in `modules`.
    func installedPlanFiles() throws -> [(id: String, filePath: String, fileHash: String?)] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, file_path, file_hash FROM plans
                WHERE file_path IS NOT NULL AND file_path != ''
                """).map { (id: $0["id"], filePath: $0["file_path"], fileHash: $0["file_hash"]) }
        }
    }

    /// Get a specific plan by ID
    func getPlan(id: String) throws -> Plan? {
        try dbQueue.read { db in
            try Plan.fetchOne(db, key: id)
        }
    }

    /// Get a plan day for a specific plan and day number
    func getPlanDay(planId: String, day: Int) throws -> PlanDay? {
        try dbQueue.read { db in
            try PlanDay
                .filter(Column("plan_id") == planId)
                .filter(Column("day") == day)
                .fetchOne(db)
        }
    }

    /// Get all days for a plan
    func getPlanDays(planId: String) throws -> [PlanDay] {
        try dbQueue.read { db in
            try PlanDay
                .filter(Column("plan_id") == planId)
                .order(Column("day"))
                .fetchAll(db)
        }
    }

    /// Get the count of user plans
    func getPlanCount() throws -> Int {
        try dbQueue.read { db in
            try Plan.fetchCount(db)
        }
    }

    /// Save a plan
    func savePlan(_ plan: Plan) throws {
        try dbQueue.write { db in
            try plan.save(db)
        }
    }

    /// Save plan days
    func savePlanDays(_ days: [PlanDay]) throws {
        try dbQueue.write { db in
            for day in days {
                try day.save(db)
            }
        }
    }

    /// Delete a plan by ID
    func deletePlan(id: String) throws {
        try dbQueue.write { db in
            _ = try Plan.deleteOne(db, key: id)
        }
    }

    /// Import a complete plan with all days
    func importPlan(_ plan: Plan, days: [PlanDay]) throws {
        try dbQueue.write { db in
            try plan.save(db)
            for day in days {
                try day.save(db)
            }
        }
    }

    // MARK: - Quiz Module CRUD

    /// Get all user quiz modules
    func getAllQuizModules() throws -> [QuizModule] {
        try dbQueue.read { db in
            try QuizModule.order(Column("name")).fetchAll(db)
        }
    }

    /// Get a quiz module by ID
    func getQuizModule(id: String) throws -> QuizModule? {
        try dbQueue.read { db in
            try QuizModule.fetchOne(db, key: id)
        }
    }

    /// Get quiz modules for a specific plan
    func getQuizModulesForPlan(planId: String) throws -> [QuizModule] {
        try dbQueue.read { db in
            try QuizModule
                .filter(Column("plan_id") == planId)
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Save a quiz module
    func saveQuizModule(_ module: QuizModule) throws {
        try dbQueue.write { db in
            var module = module
            try module.save(db)
        }
    }

    /// Delete a quiz module by ID
    func deleteQuizModule(id: String) throws {
        try conversionGate.beginEdit(.quiz)
        defer { conversionGate.endEdit(.quiz) }
        try dbQueue.write { db in
            _ = try QuizModule.deleteOne(db, key: id)
        }
    }

    /// Get quiz questions for a specific day and age group
    func getQuizQuestions(moduleId: String, day: Int, ageGroup: String) throws -> [QuizQuestion] {
        try dbQueue.read { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .filter(Column("day") == day)
                .filter(Column("age_group") == ageGroup)
                .order(Column("question_index"))
                .fetchAll(db)
        }
    }

    /// Get quiz questions for a specific reading
    func getQuizQuestionsForReading(moduleId: String, day: Int, sv: Int, ev: Int, ageGroup: String) throws -> [QuizQuestion] {
        try dbQueue.read { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .filter(Column("day") == day)
                .filter(Column("sv") == sv)
                .filter(Column("ev") == ev)
                .filter(Column("age_group") == ageGroup)
                .order(Column("question_index"))
                .fetchAll(db)
        }
    }

    /// Get all quiz questions for a day
    func getQuizQuestionsForDay(moduleId: String, day: Int) throws -> [QuizQuestion] {
        try dbQueue.read { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .filter(Column("day") == day)
                .order(Column("sv"), Column("age_group"), Column("question_index"))
                .fetchAll(db)
        }
    }

    /// Get distinct age groups used in quiz questions for a module
    func getQuizQuestionAgeGroups(moduleId: String) throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT age_group FROM quiz_questions
                WHERE quiz_module_id = ?
                ORDER BY age_group
            """, arguments: [moduleId])
        }
    }

    /// Get distinct days that have quiz questions for a module
    func getQuizDays(moduleId: String) throws -> [Int] {
        try dbQueue.read { db in
            try Int.fetchAll(db, sql: """
                SELECT DISTINCT day FROM quiz_questions
                WHERE quiz_module_id = ?
                ORDER BY day
            """, arguments: [moduleId])
        }
    }

    /// Get question count for a module
    func getQuizQuestionCount(moduleId: String) throws -> Int {
        try dbQueue.read { db in
            try QuizQuestion
                .filter(Column("quiz_module_id") == moduleId)
                .fetchCount(db)
        }
    }

    /// Import quiz questions (bulk insert)
    func importQuizQuestions(_ questions: [QuizQuestion]) throws {
        try dbQueue.write { db in
            for var question in questions {
                try question.insert(db)
            }
        }
    }

    /// Delete all quiz questions for a module
    func deleteAllQuizQuestions(moduleId: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM quiz_questions WHERE quiz_module_id = ?",
                arguments: [moduleId]
            )
        }
    }

    // MARK: - Highlight Set CRUD

    /// Save a highlight set
    func saveHighlightSet(_ set: HighlightSet) throws {
        try dbQueue.write { db in
            try set.save(db)
            try Self.recordPersonalPresence(db, .highlightSet, set.id)
        }
    }

    /// Names a highlights module's set as the module is named. A rename is
    /// an edit, so the set's time moves with it: both devices keep the name
    /// of whichever copy changed last, and one renamed without saying when
    /// would be kept here and passed over everywhere else.
    func renameHighlightSets(forModule moduleId: String, name: String, description: String?) throws {
        try dbQueue.write { db in
            for var set in try HighlightSet.filter(Column("module_id") == moduleId).fetchAll(db)
            where set.name != name || set.description != description {
                set.name = name
                set.description = description
                set.lastModified = max(Int(Date().timeIntervalSince1970), set.lastModified + 1)
                try set.update(db)
            }
        }
    }

    /// Delete a highlight set by ID
    func deleteHighlightSet(id: String) throws {
        try dbQueue.write { db in
            if try HighlightSet.deleteOne(db, key: id) {
                try Self.recordPersonalDeletion(db, .highlightSet, id)
            }
        }
    }

    /// Get a highlight set by ID
    func getHighlightSet(id: String) throws -> HighlightSet? {
        try dbQueue.read { db in
            try HighlightSet.fetchOne(db, key: id)
        }
    }

    /// Get all highlight sets for a translation
    /// Under either spelling across the rename of the IDs ending in "s": a
    /// set records its translation's first ID, "BSBs", read as "BSB" too.
    func getHighlightSets(forTranslation translationId: String) throws -> [HighlightSet] {
        let spellings = LampTranslationID.equivalents(of: translationId)
        return try dbQueue.read { db in
            try HighlightSet
                .filter(spellings.contains(Column("translation_id")))
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Get all highlight sets
    func getAllHighlightSets() throws -> [HighlightSet] {
        try dbQueue.read { db in
            try HighlightSet
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Get highlight sets for a module
    func getHighlightSets(forModule moduleId: String) throws -> [HighlightSet] {
        try dbQueue.read { db in
            try HighlightSet
                .filter(Column("module_id") == moduleId)
                .order(Column("name"), Column("id"))
                .fetchAll(db)
        }
    }

    // MARK: - Highlight Entry CRUD

    /// Save a highlight entry and return it with the assigned ID
    @discardableResult
    func saveHighlight(_ highlight: HighlightEntry) throws -> HighlightEntry {
        try dbQueue.write { db in
            var entry = highlight
            try entry.insert(db)
            try Self.recordPersonalPresence(db, .highlight, Self.ledgerKey(entry))
            return entry
        }
    }

    /// Update a highlight entry's character offsets
    ///
    /// A highlight is known by where it is, so moving one deletes the old
    /// one and saves a new one as far as other devices can tell.
    func updateHighlight(id: Int64, sc: Int, ec: Int) throws {
        try dbQueue.write { db in
            guard var entry = try HighlightEntry.fetchOne(db, key: id) else { return }
            try Self.recordPersonalDeletion(db, .highlight, Self.ledgerKey(entry))
            entry.sc = sc
            entry.ec = ec
            try entry.update(db)
            try Self.recordPersonalPresence(db, .highlight, Self.ledgerKey(entry))
        }
    }

    /// Delete a highlight entry by ID
    func deleteHighlight(id: Int64) throws {
        try dbQueue.write { db in
            try Self.deleteRecordingHighlights(db, HighlightEntry.filter(key: id))
        }
    }

    /// Get a highlight entry by ID
    func getHighlight(id: Int64) throws -> HighlightEntry? {
        try dbQueue.read { db in
            try HighlightEntry.fetchOne(db, key: id)
        }
    }

    /// Get all highlights for a set and chapter (all verses in the chapter)
    func getHighlights(setId: String, book: Int, chapter: Int) throws -> [HighlightEntry] {
        // Calculate ref range for the chapter: BBCCC001 to BBCCC999
        let startRef = book * 1_000_000 + chapter * 1000 + 1
        let endRef = book * 1_000_000 + chapter * 1000 + 999

        return try dbQueue.read { db in
            try HighlightEntry
                .filter(Column("set_id") == setId)
                .filter(Column("ref") >= startRef)
                .filter(Column("ref") <= endRef)
                .order(Column("ref"), Column("sc"))
                .fetchAll(db)
        }
    }

    /// Get all highlights for a set and specific verse
    func getHighlights(setId: String, ref: Int) throws -> [HighlightEntry] {
        try dbQueue.read { db in
            try HighlightEntry
                .filter(Column("set_id") == setId)
                .filter(Column("ref") == ref)
                .order(Column("sc"))
                .fetchAll(db)
        }
    }

    /// Get all highlights for a set
    func getAllHighlights(setId: String) throws -> [HighlightEntry] {
        try dbQueue.read { db in
            try HighlightEntry
                .filter(Column("set_id") == setId)
                // A total order: the highlights export is compared byte for byte
                // with the last upload, and ties left to storage would move.
                .order(Column("ref"), Column("sc"), Column("ec"), Column("style"), Column("color"), Column("id"))
                .fetchAll(db)
        }
    }

    /// Delete all highlights for a specific verse in a set
    func deleteHighlights(setId: String, ref: Int) throws {
        try dbQueue.write { db in
            try Self.deleteRecordingHighlights(db, HighlightEntry
                .filter(Column("set_id") == setId)
                .filter(Column("ref") == ref))
        }
    }

    /// Delete a highlight that overlaps with given character range
    func deleteHighlight(setId: String, ref: Int, sc: Int, ec: Int) throws {
        try dbQueue.write { db in
            try Self.deleteRecordingHighlights(db, HighlightEntry
                .filter(Column("set_id") == setId)
                .filter(Column("ref") == ref)
                .filter(Column("sc") == sc)
                .filter(Column("ec") == ec))
        }
    }

    private static func deleteRecordingHighlights(
        _ db: Database, _ request: QueryInterfaceRequest<HighlightEntry>
    ) throws {
        for entry in try request.fetchAll(db) {
            _ = try entry.delete(db)
            try recordPersonalDeletion(db, .highlight, ledgerKey(entry))
        }
    }

    static func ledgerKey(_ entry: HighlightEntry) -> String {
        LampPersonalDeletionLedger.highlightKey(
            setID: entry.setId, reference: entry.ref, start: entry.sc, end: entry.ec,
            style: entry.style, color: entry.color
        )
    }

    static func ledgerKey(_ theme: HighlightTheme) -> String {
        LampPersonalDeletionLedger.highlightThemeKey(
            setID: theme.setId, color: theme.color, style: theme.style
        )
    }

    /// Get highlight count for a set
    func getHighlightCount(setId: String) throws -> Int {
        try dbQueue.read { db in
            try HighlightEntry
                .filter(Column("set_id") == setId)
                .fetchCount(db)
        }
    }

    /// Import highlights for a set (bulk insert)
    func importHighlights(_ highlights: [HighlightEntry]) throws {
        // A file the user chose to import: its highlights are saved here now.
        try dbQueue.write { db in
            for var highlight in highlights {
                try highlight.insert(db)
                try Self.recordPersonalPresence(db, .highlight, Self.ledgerKey(highlight))
            }
        }
    }

    /// Delete all highlights for a set
    func deleteAllHighlights(setId: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM highlights WHERE set_id = ?",
                arguments: [setId]
            )
        }
    }

    /// Update highlight set's last_modified timestamp
    func updateHighlightSetModified(id: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE highlight_sets SET last_modified = ? WHERE id = ?",
                arguments: [Int(Date().timeIntervalSince1970), id]
            )
        }
    }

    /// Get all unique highlight colors used across all highlight sets
    func getUniqueHighlightColors() throws -> [String] {
        try dbQueue.read { db in
            let sql = "SELECT DISTINCT color FROM highlights WHERE color IS NOT NULL"
            let rows = try Row.fetchAll(db, sql: sql)
            var colors: [String] = []
            for row in rows {
                if let colorHex: String = row["color"] {
                    colors.append(colorHex.uppercased())
                }
            }
            // Add default yellow for highlights without explicit color
            if !colors.contains("FFCC00") {
                colors.append("FFCC00")
            }
            return colors
        }
    }

    // MARK: - Highlight Theme CRUD

    /// Save a highlight theme. It leaves its set's time alone, so a theme
    /// renamed after another device deleted the set goes with the set: a
    /// Mac's deletion takes each highlight with it, so a set kept for a
    /// theme would be kept empty, and the set's time also decides whose name
    /// wins when copies merge.
    func saveHighlightTheme(_ theme: HighlightTheme) throws {
        try dbQueue.write { db in
            try theme.save(db)
            try Self.recordPersonalPresence(db, .highlightTheme, Self.ledgerKey(theme))
        }
    }

    /// Delete a highlight theme by ID
    func deleteHighlightTheme(id: String) throws {
        try dbQueue.write { db in
            guard let theme = try HighlightTheme.fetchOne(db, key: id) else { return }
            _ = try theme.delete(db)
            try Self.recordPersonalDeletion(db, .highlightTheme, Self.ledgerKey(theme))
        }
    }

    /// Get a highlight theme by ID
    func getHighlightTheme(id: String) throws -> HighlightTheme? {
        try dbQueue.read { db in
            try HighlightTheme.fetchOne(db, key: id)
        }
    }

    /// Every set's themes
    func getAllHighlightThemes() throws -> [HighlightTheme] {
        try dbQueue.read { db in
            try HighlightTheme.order(Column("name")).fetchAll(db)
        }
    }

    /// Get all themes for a highlight set
    func getHighlightThemes(setId: String) throws -> [HighlightTheme] {
        try dbQueue.read { db in
            try HighlightTheme
                .filter(Column("set_id") == setId)
                .order(Column("style"), Column("color"))
                .fetchAll(db)
        }
    }

    /// Get theme for a specific color+style combination in a set
    func getHighlightTheme(setId: String, color: String, style: Int) throws -> HighlightTheme? {
        let normalizedColor = color.uppercased().replacingOccurrences(of: "#", with: "")
        let id = "\(setId)_\(normalizedColor)_\(style)"
        return try getHighlightTheme(id: id)
    }

    /// Import themes for a set (bulk insert/update)
    func importHighlightThemes(_ themes: [HighlightTheme]) throws {
        try dbQueue.write { db in
            for theme in themes {
                try theme.save(db)
            }
        }
    }

    /// Delete all themes for a set
    func deleteAllHighlightThemes(setId: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "DELETE FROM highlight_themes WHERE set_id = ?",
                arguments: [setId]
            )
        }
    }

    // MARK: - Wipe All Syncable Data

    func prepareBackendTransition(previousSettings: SyncSettings) throws {
        let json = try JSONEncoder().encode(previousSettings)
        guard let value = String(data: json, encoding: .utf8) else {
            throw DatabaseError(message: "Failed to encode previous sync settings")
        }
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO sync_backend_transition (id, previous_settings_json) VALUES (1, ?)",
                arguments: [value]
            )
        }
    }

    func pendingBackendTransition() throws -> SyncSettings? {
        try dbQueue.read { db in
            guard let value = try String.fetchOne(
                db,
                sql: "SELECT previous_settings_json FROM sync_backend_transition WHERE id = 1"
            ) else { return nil }
            return try JSONDecoder().decode(SyncSettings.self, from: Data(value.utf8))
        }
    }

    func clearPendingBackendTransition() throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM sync_backend_transition WHERE id = 1")
        }
    }

    /// Wipe all user-syncable data from the local database.
    /// This includes notes, devotionals, and highlights.
    /// Used when switching sync backends to start fresh.
    func wipeAllSyncableData() throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM sync_pending_module_conflicts")
            try db.execute(sql: "DELETE FROM sync_pending_module_publications")
            // Delete all notes
            try db.execute(sql: "DELETE FROM note_entries")

            // Delete all devotionals
            try db.execute(sql: "DELETE FROM devotional_entries")

            // Delete all highlights, themes, and highlight sets
            try db.execute(sql: "DELETE FROM highlights")
            try db.execute(sql: "DELETE FROM highlight_themes")
            try db.execute(sql: "DELETE FROM highlight_sets")

            // The rows no longer match these module snapshots. Force the next
            // provider import even when its file has the old provider's hash.
            try db.execute(sql: """
                UPDATE modules SET file_hash = NULL, last_synced = NULL
                WHERE type IN ('notes', 'devotional', 'highlights')
                """)

            // A committed wipe makes the new provider choice safe to use.
            try db.execute(sql: "DELETE FROM sync_backend_transition WHERE id = 1")

            print("[ModuleDatabase] Wiped all syncable data (notes, devotionals, highlights, themes)")
        }
    }
}

// MARK: - Array Chunking Extension

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

// MARK: - Translation verse search

/// The one verse-search query, used against whichever translation database
/// holds the translation being searched.
///
/// Bundled translations and installed ones live in two databases with the same
/// schema, and each used to carry its own copy of this SQL and its own row
/// mapping. They agreed only by having been written at the same time: a change
/// to the ranking, or to the `<mark>` snippet the results list renders, would
/// have made a bundled translation's results look and sort differently from an
/// installed one's.
/// Verses matching a query, as core searches them for both apps
/// (`LampModuleSearch.verses`): each translation's best ranked, at most
/// `limit` of each, so that one using the words more often can't crowd out
/// another; or, where the index can't answer, as for `*faith` without a list
/// of its words, found by reading the text.
enum TranslationVerseSearch {
    /// `translationIds` nil or empty searches every translation in `db`.
    static func results(
        in db: Database,
        query: LampSearchQuery,
        translationIds: Set<String>?,
        bookRange: ClosedRange<Int>?,
        limit: Int
    ) throws -> [TranslationSearchResult] {
        let names = Dictionary(
            try Row.fetchAll(db, sql: "SELECT id, name, abbreviation FROM translations").map {
                ($0["id"] as String, (name: $0["name"] as String, abbreviation: $0["abbreviation"] as String))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let hits = try LampModuleSearch.verses(
            in: db,
            translations: translationIds.flatMap { $0.isEmpty ? nil : $0.sorted() },
            query: query, bookRange: bookRange, limit: limit
        )
        var place: [String: Int] = [:]
        return hits.map { hit in
            place[hit.translationID, default: 0] += 1
            return TranslationSearchResult(
                id: "\(hit.translationID):\(hit.reference)",
                translationId: hit.translationID,
                translationName: names[hit.translationID]?.name ?? hit.translationID,
                translationAbbrev: names[hit.translationID]?.abbreviation ?? hit.translationID,
                ref: hit.reference,
                book: hit.book,
                chapter: hit.chapter,
                verse: hit.verse,
                snippet: query.markedSnippet(hit.text, limit: 200),
                // Its place in its translation, the best highest, as the
                // results lists sort on rank descending.
                rank: -Double(place[hit.translationID] ?? 0)
            )
        }
    }
}

// MARK: - Sync File Records

/// What this device last did with one file at one sync endpoint.
struct SyncFileRecord: Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "sync_file_records"

    /// The endpoint, as the settings sync names it (`webdav:<url>|<user>`).
    var source: String
    /// The file's path there, as `LampSyncFolderLayout` names it.
    var path: String
    /// The provider's revision of the copy this device last installed or
    /// wrote, whichever came last.
    var lastRevision: String?
    /// SHA-256 of this device's own export when it last uploaded the file, or
    /// right after it installed one with nothing of its own pending. Never
    /// the digest of what was downloaded: a copy equal in value but not in
    /// bytes must not read as a local change, or both devices re-upload it
    /// forever.
    var uploadedDigest: String?
    var updatedAt: Int64
    /// A revision this device wrote that no settings bundle has named yet.
    var pendingRevision: String? = nil

    enum CodingKeys: String, CodingKey {
        case source, path
        case lastRevision = "last_revision"
        case uploadedDigest = "uploaded_digest"
        case updatedAt = "updated_at"
        case pendingRevision = "pending_revision"
    }

}

/// A change to the library's membership made here, kept until a settings
/// bundle this device wrote carries it, so a pass cut short still tells the
/// other devices.
struct SyncPendingManifestChange: Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "sync_pending_manifest_changes"

    enum Change: String, Codable { case write, delete }

    var source: String
    var path: String
    var change: Change
    /// For a write: the revision it produced, and the one it replaced.
    var revision: String?
    var replacing: String?
    /// Milliseconds since 1970, as the manifest records times.
    var at: Int64
}

extension ModuleDatabase {
    func syncFileRecord(source: String, path: String) throws -> SyncFileRecord? {
        try read { try SyncFileRecord.fetchOne($0, key: ["source": source, "path": path]) }
    }

    func syncFileRecords(source: String) throws -> [SyncFileRecord] {
        try read {
            try SyncFileRecord.filter(Column("source") == source).order(Column("path")).fetchAll($0)
        }
    }

    /// The files synced for one module. IDs that differ only in Unicode
    /// form are distinct in the database and on the server.
    func syncFileRecords(source: String, type: ModuleType, moduleID: String) throws -> [SyncFileRecord] {
        let prefix = type.libraryFolder + "/"
        return try syncFileRecords(source: source).filter {
            LampPath.removingPrefix(prefix, from: $0.path) != nil
                && LampExactID.same(LampSyncFolderLayout.remoteModuleID(of: $0.path), moduleID)
        }
    }

    /// After uploading this device's export: recorded here, and queued for
    /// the pass's settings bundle.
    func recordSyncUpload(
        source: String, path: String, digest: String?, revision: String?, replacing: String?,
        at time: Date = Date()
    ) throws {
        let now = Self.nowMilliseconds(time)
        try write { db in
            try SyncFileRecord(
                source: source, path: path, lastRevision: revision,
                uploadedDigest: digest, updatedAt: now
            ).save(db)
            try SyncPendingManifestChange(
                source: source, path: path, change: .write,
                revision: revision, replacing: replacing, at: now
            ).save(db)
        }
    }

    /// Highlights modules left with no set, as a set deleted on another
    /// device leaves them: removed, with any publication pending for them.
    /// Such a module has nothing to export, and kept would stop every pass.
    func removeHighlightModulesWithoutSets() throws -> [String] {
        try write { db in
            let ids = try String.fetchAll(db, sql: """
                SELECT id FROM modules WHERE type = ?
                  AND id NOT IN (SELECT module_id FROM highlight_sets)
                """, arguments: [ModuleType.highlights.rawValue])
            for id in ids {
                try db.execute(sql: "DELETE FROM sync_pending_module_publications WHERE module_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM modules WHERE id = ?", arguments: [id])
            }
            return ids
        }
    }

    /// The endpoints this device has a record of a file at: where it was
    /// sent or taken.
    func syncSources(recording path: String) throws -> [String] {
        try read { db in
            try String.fetchAll(
                db, sql: "SELECT DISTINCT source FROM sync_file_records WHERE path = ?", arguments: [path]
            )
        }
    }

    /// A file this device deleted. The tombstone records which copy it
    /// deleted, so a copy put back later is told apart from it.
    func recordSyncLocalDeletion(source: String, path: String, at time: Date = Date()) throws {
        try write { db in
            let deleted = try SyncFileRecord.fetchOne(db, key: ["source": source, "path": path])
            _ = try SyncFileRecord.deleteOne(db, key: ["source": source, "path": path])
            try SyncPendingManifestChange(
                source: source, path: path, change: .delete,
                revision: deleted?.pendingRevision ?? deleted?.lastRevision, at: Self.nowMilliseconds(time)
            ).save(db)
        }
    }

    /// How many times a collection's rows or its own row have changed,
    /// counted by triggers: equal counts mean nothing in it has.
    ///
    /// Writings since v44, notes and highlights since v45 — so this answers
    /// for any of the three editable collections, under the name the first
    /// of them gave the table.
    func devotionalCollectionChanges(moduleID: String) throws -> Int64 {
        try read { db in try Self.collectionChanges(moduleID: moduleID, in: db) }
    }

    /// `devotionalCollectionChanges`, asked inside a transaction, so a write
    /// that would erase an edit checks for one where nothing can land
    /// between the check and the write.
    static func collectionChanges(moduleID: String, in db: Database) throws -> Int64 {
        try Int64.fetchOne(
            db, sql: "SELECT changes FROM devotional_collection_changes WHERE module_id = ?",
            arguments: [moduleID]
        ) ?? 0
    }

    func pendingManifestChanges(source: String) throws -> [SyncPendingManifestChange] {
        try read {
            try SyncPendingManifestChange.filter(Column("source") == source)
                .order(Column("path")).fetchAll($0)
        }
    }

    /// When taking in a document, check for a local deletion since the
    /// pass gathered it. Equivalent spellings share the latest time here
    /// but keep their separate rows in the queue.
    func pendingManifestDeletions(source: String) throws -> [String: Int64] {
        Dictionary(try pendingManifestChanges(source: source)
            .filter { $0.change == .delete }.map { ($0.path, $0.at) }, uniquingKeysWith: max)
    }

    /// Once a written bundle carries them. Matched on time as well as path,
    /// so a newer change to the same file, made while the pass ran, stays.
    ///
    /// `forgetting`: deletions whose record was kept only to date them,
    /// which a carried deletion has done. Each record goes with its
    /// deletion, unless a newer deletion of the path, made while the pass
    /// ran, still waits and needs it.
    func clearPendingManifestChanges(
        _ carried: [SyncPendingManifestChange], forgetting: [SyncPendingManifestChange] = []
    ) throws {
        guard !carried.isEmpty else { return }
        try write { db in
            for change in carried {
                try db.execute(sql: """
                    DELETE FROM sync_pending_manifest_changes
                    WHERE source = ? AND path = ? AND at = ?
                    """, arguments: [change.source, change.path, change.at])
            }
            for change in forgetting {
                try db.execute(sql: """
                    DELETE FROM sync_file_records
                    WHERE source = ? AND path = ? AND NOT EXISTS (
                        SELECT 1 FROM sync_pending_manifest_changes
                        WHERE source = ? AND path = ? AND change = 'delete'
                    )
                    """, arguments: [change.source, change.path, change.source, change.path])
            }
        }
    }

    /// Writes made outside a pass, as importing a module file makes one,
    /// still to reach a bundle.
    func pendingManifestWrites(source: String) throws -> [SyncPendingManifestChange] {
        try pendingManifestChanges(source: source).filter { $0.change == .write }
    }

    // MARK: Core's records

    /// This endpoint's records as core's pass engine keeps them.
    func libraryRecords(source: String) throws -> LampSyncFileRecords {
        try read { try Self.libraryRecords(source: source, in: $0) }
    }

    static func libraryRecords(source: String, in db: Database) throws -> LampSyncFileRecords {
        var records = LampSyncFileRecords()
        var files: [String: LampSyncFileRecords.Record] = [:]
        // Core has one String key per canonical spelling group. Take the
        // newest whole row (binary path order breaks ties) so the path,
        // digest and revisions always come from the same file.
        let rows = try SyncFileRecord.filter(Column("source") == source)
            .order(Column("updated_at").desc, Column("path")).fetchAll(db)
        for row in rows where files[row.path] == nil {
            files[row.path] = LampSyncFileRecords.Record(
                uploadedDigest: row.uploadedDigest,
                installedRevision: row.lastRevision,
                pendingRevision: row.pendingRevision
            )
        }
        records.sources[source, default: LampSyncFileRecords.Source()].files = files
        return records
    }

    /// What a pass left in `records` for this endpoint, replacing what was
    /// kept for it before: a path the pass forgot is forgotten here too.
    func saveLibraryRecords(_ records: LampSyncFileRecords, source: String, at time: Date = Date()) throws {
        let files = records.sources[source]?.files ?? [:]
        let now = Self.nowMilliseconds(time)
        try write { db in
            // Read pending deletions inside this write transaction. Reading
            // them before it let the pass put back a record deleted in
            // between. Suppress only the exact path. A document keeps its
            // record so the next pass can date its deletion after the upload.
            let deletions = try SyncPendingManifestChange.filter(Column("source") == source)
                .filter(Column("change") == "delete").fetchAll(db)
            let deleted = Set(deletions.compactMap { change in
                LampSyncFolderLayout.kind(of: change.path) == .writingDocument ? nil : LampExactID(change.path)
            })
            let kept = try SyncFileRecord.filter(Column("source") == source).fetchAll(db)
            let before = Dictionary(uniqueKeysWithValues: kept.map { (LampExactID($0.path), $0) })
            // Absence from core forgets the whole group. While it is
            // present, update only the spelling core returned and leave
            // the other SQLite rows intact.
            for row in kept where files[row.path] == nil || deleted.contains(LampExactID(row.path)) {
                _ = try row.delete(db)
            }
            for (path, record) in files where !deleted.contains(LampExactID(path)) {
                let previous = before[LampExactID(path)]
                var row = previous ?? SyncFileRecord(source: source, path: path, updatedAt: now)
                let changed = row.lastRevision != record.installedRevision
                    || row.uploadedDigest != record.uploadedDigest
                    || row.pendingRevision != record.pendingRevision
                guard changed || previous == nil else { continue }
                row.lastRevision = record.installedRevision
                row.uploadedDigest = record.uploadedDigest
                row.pendingRevision = record.pendingRevision
                row.updatedAt = now
                try row.save(db)
            }
        }
    }
}

// MARK: - Personal Deletion Ledger

extension ModuleDatabase {
    static func nowMilliseconds(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }

    /// Records a save of the item, as core records it (`stampSet`).
    static func recordPersonalPresence(
        _ db: Database, _ kind: LampPersonalItemKind, _ key: String,
        at time: Int64 = nowMilliseconds()
    ) throws {
        try LampPersonalLedgerStore.recordSave(db, kind, key, at: time)
    }

    /// Records a deletion of the item, as core records it (`stampCleared`).
    static func recordPersonalDeletion(
        _ db: Database, _ kind: LampPersonalItemKind, _ key: String,
        at time: Int64 = nowMilliseconds()
    ) throws {
        try LampPersonalLedgerStore.recordDeletion(db, kind, key, at: time)
    }

    static func personalDeletionLedger(in db: Database) throws -> LampPersonalDeletionLedger {
        var ledger = LampPersonalDeletionLedger()
        for row in try Row.fetchAll(db, sql: """
            SELECT kind, item_key, present_since, deleted_at FROM personal_sync_ledger
            """) {
            guard let kind = LampPersonalItemKind(rawValue: row["kind"]) else { continue }
            ledger.set(
                .init(presentSince: row["present_since"], deletedAt: row["deleted_at"]),
                kind: kind, key: row["item_key"]
            )
        }
        return ledger
    }

    func personalDeletionLedger() throws -> LampPersonalDeletionLedger {
        try read { try Self.personalDeletionLedger(in: $0) }
    }

    /// Takes in another device's record: per item, the later save and the
    /// later deletion.
    func mergePersonalDeletionLedger(_ incoming: LampPersonalDeletionLedger) throws {
        try write { db in
            for (kind, entries) in incoming.entries {
                for (stated, entry) in entries {
                    let key = kind == .note ? Self.canonicalNoteKey(stated) : stated
                    try db.execute(sql: """
                        INSERT INTO personal_sync_ledger (kind, item_key, present_since, deleted_at)
                        VALUES (?, ?, ?, ?)
                        ON CONFLICT(kind, item_key) DO UPDATE SET
                            present_since = CASE
                                WHEN present_since IS NULL THEN excluded.present_since
                                WHEN excluded.present_since IS NULL THEN present_since
                                ELSE MAX(present_since, excluded.present_since) END,
                            deleted_at = CASE
                                WHEN deleted_at IS NULL THEN excluded.deleted_at
                                WHEN excluded.deleted_at IS NULL THEN deleted_at
                                ELSE MAX(deleted_at, excluded.deleted_at) END
                        """, arguments: [kind.rawValue, key, entry.presentSince, entry.deletedAt])
                }
            }
            // Entries under a flattened set name, which the server still
            // holds from devices that didn't know the set's own, taken under
            // the set's name where only one set here can be meant.
            for (flattened, name) in try Self.flattenedHighlightSetNames(in: db) {
                try Self.moveHighlightLedgerKeys(db, from: flattened, to: name)
            }
        }
    }

    /// Removes notes, writings, highlight sets, highlights and themes the
    /// ledger records as deleted since this device's copy was saved, and
    /// returns the modules they were in, which now need publishing without
    /// them. Nothing new is recorded.
    @discardableResult
    func applyPersonalDeletionLedger() throws -> [String] {
        try write { db in
            let ledger = try Self.personalDeletionLedger(in: db)
            guard ledger.hasDeletions else { return [] }
            var touched = Set<LampExactID>()
            for (table, kind) in [("note_entries", LampPersonalItemKind.note),
                                  ("devotional_entries", .devotional)] {
                for row in try Row.fetchAll(db, sql: "SELECT id, module_id, last_modified FROM \(table)") {
                    let id: String = row["id"]
                    guard ledger.isDeleted(kind, id, itemModified: row["last_modified"]) else { continue }
                    try db.execute(sql: "DELETE FROM \(table) WHERE id = ?", arguments: [id])
                    touched.insert(LampExactID(row["module_id"]))
                }
            }
            for row in try Row.fetchAll(db, sql: "SELECT id, module_id, last_modified FROM highlight_sets") {
                let id: String = row["id"]
                guard ledger.isDeleted(.highlightSet, id, itemModified: row["last_modified"]) else { continue }
                try db.execute(sql: "DELETE FROM highlights WHERE set_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM highlight_themes WHERE set_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM highlight_sets WHERE id = ?", arguments: [id])
                touched.insert(LampExactID(row["module_id"]))
            }
            let setModules = Dictionary(uniqueKeysWithValues: try Row.fetchAll(
                db, sql: "SELECT id, module_id FROM highlight_sets"
            ).map { (LampExactID($0["id"]), LampExactID($0["module_id"])) })
            for entry in try HighlightEntry.fetchAll(db)
            where ledger.isDeleted(.highlight, Self.ledgerKey(entry), itemModified: nil) {
                _ = try entry.delete(db)
                if let module = setModules[LampExactID(entry.setId)] { touched.insert(module) }
            }
            for theme in try HighlightTheme.fetchAll(db)
            where ledger.isDeleted(.highlightTheme, Self.ledgerKey(theme), itemModified: nil) {
                _ = try theme.delete(db)
                if let module = setModules[LampExactID(theme.setId)] { touched.insert(module) }
            }
            for module in touched {
                let moduleId = module.string
                let type = try String.fetchOne(db, sql: "SELECT type FROM modules WHERE id = ?", arguments: [moduleId])
                try db.execute(sql: """
                    INSERT OR REPLACE INTO sync_pending_module_publications (module_id, type)
                    VALUES (?, ?)
                    """, arguments: [moduleId, type ?? ModuleType.notes.rawValue])
            }
            return touched.sorted().map(\.string)
        }
    }
}

// MARK: - Search Index Maintenance

/// A full-text index that reads its text from another table
/// (`content='…'`) rather than keeping a copy.
///
/// Such an index cannot look up what a row said once the row is gone, so
/// removing one has to be told: the `'delete'` command, given the old values.
/// The original triggers issued a plain `DELETE` and an `UPDATE` instead,
/// which leave the old entries in place. Every translation reinstalled by sync
/// stayed indexed: one phone held 84.5 million index entries for 155,591
/// verses, 7.5 GB of a database whose live content was under 1 GB, and
/// searches matched text that had been deleted or replaced.
struct ExternalContentSearchIndex: Equatable {
    let name: String
    let content: String
    /// The content table's row identifier, as the index refers to it.
    let rowid: String
    let columns: [String]
    let tokenize: String?

    /// A user dictionary's entries by lemma and their definitions as plain
    /// text (`DictionarySearchText`), not the JSON they are stored in.
    static let dictionary = ExternalContentSearchIndex(
        name: "dictionary_fts", content: "dictionary_entries", rowid: "rowid",
        columns: ["lemma", "search_text"], tokenize: nil
    )

    /// A commentary unit by its title, its text and its footnotes, each as
    /// plain text (`CommentaryFootnoteSearchText`).
    static let commentary = ExternalContentSearchIndex(
        name: "commentary_units_fts", content: "commentary_units", rowid: "rowid",
        columns: ["title", "search_text", "footnotes_text"], tokenize: nil
    )

    /// A commentary volume's front-matter sections by title and text, as
    /// core names the index and its columns.
    static let commentaryFrontMatter = ExternalContentSearchIndex(
        name: "commentary_front_matter_fts", content: "commentary_front_matter", rowid: "rowid",
        columns: ["title", "search_text"], tokenize: nil
    )

    /// A dictionary's articles by title and text, as core names the index
    /// and its columns.
    static let dictionaryArticles = ExternalContentSearchIndex(
        name: "dictionary_articles_fts", content: "dictionary_articles", rowid: "rowid",
        columns: ["title", "search_text"], tokenize: nil
    )

    static let all: [ExternalContentSearchIndex] = [
        .init(name: "translation_verses_fts", content: "translation_verses", rowid: "id",
              columns: ["text"], tokenize: "unicode61 remove_diacritics 2"),
        dictionary,
        dictionaryArticles,
        commentary,
        commentaryFrontMatter,
        .init(name: "note_fts", content: "note_entries", rowid: "rowid",
              columns: ["title", "search_text"], tokenize: nil),
    ]

    /// Replaces each index's triggers with ones that keep it exact. Indexes
    /// whose tables this database does not have are left alone.
    static func installTriggers(in db: Database) throws {
        for index in all where try index.exists(in: db) {
            try index.installTriggers(in: db)
        }
    }

    /// Whether the index and its content are here, with every column it
    /// indexes in both: a migration before the one adding a column must leave
    /// the index alone, or its triggers would name a column not yet made, and
    /// so must anything before the index is made again with it.
    func exists(in db: Database) throws -> Bool {
        guard try db.tableExists(name), try db.tableExists(content) else { return false }
        let present = Set(try db.columns(in: content).map(\.name))
        let indexed = Set(try db.columns(in: name).map(\.name))
        return columns.allSatisfy { present.contains($0) && indexed.contains($0) }
    }

    /// The indexes a module of this kind can leave stale. An index whose
    /// triggers were never dropped is exact, so a kind that touches no
    /// indexed rows rebuilds nothing. Exhaustive on purpose: a new kind
    /// should be a compile error here.
    static func indexes(touchedBy kind: LampModuleKind) -> [ExternalContentSearchIndex] {
        switch kind {
        case .translation: all.filter { $0.content == "translation_verses" }
        // Articles keep their triggers, as front matter does: one row per
        // article, few beside a lexicon's entries.
        case .dictionary: all.filter { $0.content == "dictionary_entries" }
        // Commentary stays out until measured: its index can run to hundreds
        // of megabytes, and a rebuild inside the import's transaction is the
        // long main-thread write `SearchIndexRepair` exists to avoid.
        case .commentary: []
        case .book, .plan, .highlights, .quiz: []
        // Reconciled as records, never copied: they do not reach this path.
        case .notes, .devotional: []
        }
    }

    /// Takes a bulk import out of the per-row triggers and rebuilds once.
    ///
    /// All three triggers, not only the insert one: dropping that alone
    /// leaves rows the index never received, and the update trigger then
    /// tells FTS5 to delete an entry it does not have, which corrupts an
    /// external-content index.
    static func acrossABulkImport<T>(
        in db: Database,
        touching indexes: [ExternalContentSearchIndex],
        _ body: () throws -> T
    ) throws -> T {
        let present = try indexes.filter { try $0.exists(in: db) }
        for index in present {
            for suffix in ["insert", "update", "delete"] {
                try db.execute(sql: "DROP TRIGGER IF EXISTS \(index.name)_\(suffix)")
            }
        }
        let result = try body()
        for index in present {
            try db.execute(sql: "INSERT INTO \(index.name)(\(index.name)) VALUES ('rebuild')")
            try index.installTriggers(in: db)
        }
        return result
    }

    func installTriggers(in db: Database) throws {
        let target = name
        let columnList = columns.joined(separator: ", ")
        let newValues = columns.map { "new.\($0)" }.joined(separator: ", ")
        let oldValues = columns.map { "old.\($0)" }.joined(separator: ", ")
        // Named for the index they serve, as the originals were.
        for suffix in ["insert", "update", "delete"] {
            try db.execute(sql: "DROP TRIGGER IF EXISTS \(name)_\(suffix)")
        }
        try db.execute(sql: """
            CREATE TRIGGER \(name)_insert AFTER INSERT ON \(content) BEGIN
                INSERT INTO \(target)(rowid, \(columnList))
                VALUES (new.\(rowid), \(newValues));
            END
            """)
        try db.execute(sql: """
            CREATE TRIGGER \(name)_update AFTER UPDATE ON \(content) BEGIN
                INSERT INTO \(target)(\(target), rowid, \(columnList))
                VALUES ('delete', old.\(rowid), \(oldValues));
                INSERT INTO \(target)(rowid, \(columnList))
                VALUES (new.\(rowid), \(newValues));
            END
            """)
        try db.execute(sql: """
            CREATE TRIGGER \(name)_delete AFTER DELETE ON \(content) BEGIN
                INSERT INTO \(target)(\(target), rowid, \(columnList))
                VALUES ('delete', old.\(rowid), \(oldValues));
            END
            """)
    }

    func createIndexSQL(named indexName: String) -> String {
        var options = columns + ["content='\(content)'", "content_rowid='\(rowid)'"]
        if let tokenize { options.append("tokenize='\(tokenize)'") }
        return "CREATE VIRTUAL TABLE \(indexName) USING fts5(\(options.joined(separator: ", ")))"
    }
}

/// Rebuilds the search indexes once, now that their triggers keep them exact,
/// and gives back the space the stale entries held.
///
/// It works on its own connection, because the app reads this database on the
/// main thread and a long write there would freeze it. An index far larger
/// than its content is rebuilt into a fresh table in batches and swapped in,
/// so search keeps working throughout; only dropping the old one is a single
/// long write. The rest are small enough for SQLite's own `'rebuild'`.
///
/// A run cut short leaves `<index>_rebuild` or `<index>_stale` behind, and the
/// next run clears them before anything else.
enum SearchIndexRepair {
    struct Options {
        var batchRows = 5_000
        /// Compact when at least this much is free, and it is a quarter of the file.
        var vacuumThreshold: Int64 = 256 * 1024 * 1024
    }

    struct Report: Equatable {
        var rebuilt: [String] = []
        var swapped: [String] = []
        var bytesBefore: Int64 = 0
        var bytesAfter: Int64 = 0
        var vacuumed = false
    }

    static func repair(
        _ queue: DatabaseQueue,
        indexes: [ExternalContentSearchIndex] = ExternalContentSearchIndex.all,
        options: Options = Options()
    ) throws -> Report {
        var report = Report()
        report.bytesBefore = try fileBytes(queue)
        for index in indexes {
            guard try queue.read({ try index.exists(in: $0) }) else { continue }
            try clearLeftovers(of: index, in: queue, options: options)

            let (entries, rows) = try queue.read { db in
                (try Int.fetchOne(db, sql: "SELECT count(*) FROM \(index.name)_docsize") ?? 0,
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM \(index.content)") ?? 0)
            }
            if entries > rows + max(1_000, rows / 5) {
                try rebuildBySwapping(index, in: queue, options: options)
                report.swapped.append(index.name)
            } else {
                try queue.write { db in
                    try index.installTriggers(in: db)
                    try db.execute(sql: "INSERT INTO \(index.name)(\(index.name)) VALUES ('rebuild')")
                }
            }
            report.rebuilt.append(index.name)
        }

        let (pages, free, pageSize) = try queue.read { db in
            (try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0,
             try Int64.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0,
             try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 4096)
        }
        if free * pageSize >= options.vacuumThreshold, free * 4 >= pages {
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM")
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            report.vacuumed = true
        }
        report.bytesAfter = try fileBytes(queue)
        return report
    }

    /// Makes the index again in its own columns, in batches, and swaps it in
    /// for the one there, whatever that one indexed.
    static func replace(
        _ index: ExternalContentSearchIndex,
        in queue: DatabaseQueue,
        options: Options = Options()
    ) throws {
        try clearLeftovers(of: index, in: queue, options: options)
        try rebuildBySwapping(index, in: queue, options: options)
    }

    private static func rebuildBySwapping(
        _ index: ExternalContentSearchIndex,
        in queue: DatabaseQueue,
        options: Options
    ) throws {
        let fresh = "\(index.name)_rebuild"
        let columnList = index.columns.joined(separator: ", ")
        try queue.write { db in
            try db.execute(sql: index.createIndexSQL(named: fresh))
        }
        var last = Int64.min
        while true {
            let copied: Int64? = try queue.write { db in
                guard let through = try Int64.fetchOne(db, sql: """
                    SELECT max(\(index.rowid)) FROM (
                        SELECT \(index.rowid) FROM \(index.content)
                        WHERE \(index.rowid) > ? ORDER BY \(index.rowid) LIMIT ?
                    )
                    """, arguments: [last, options.batchRows]) else { return nil }
                try db.execute(sql: """
                    INSERT INTO \(fresh)(rowid, \(columnList))
                    SELECT \(index.rowid), \(columnList) FROM \(index.content)
                    WHERE \(index.rowid) > ? AND \(index.rowid) <= ?
                    """, arguments: [last, through])
                return through
            }
            guard let copied else { break }
            last = copied
        }

        // The content may have moved while the copy ran; if it did, the
        // fresh index is put right before it goes live. Cheap now: what made
        // the old one slow was its stale entries, which this one never had.
        try queue.write { db in
            let entries = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(fresh)_docsize") ?? 0
            let rows = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(index.content)") ?? 0
            if entries != rows {
                try db.execute(sql: "INSERT INTO \(fresh)(\(fresh)) VALUES ('rebuild')")
            }
            for suffix in ["insert", "update", "delete"] {
                try db.execute(sql: "DROP TRIGGER IF EXISTS \(index.name)_\(suffix)")
            }
            try db.execute(sql: "ALTER TABLE \(index.name) RENAME TO \(index.name)_stale")
            try db.execute(sql: "ALTER TABLE \(fresh) RENAME TO \(index.name)")
            try index.installTriggers(in: db)
        }
        try drainStale(index, in: queue, options: options)
    }

    static func clearLeftovers(
        of index: ExternalContentSearchIndex,
        in queue: DatabaseQueue,
        options: Options = Options()
    ) throws {
        // A copy that never went live: it holds no more than the content.
        if try queue.read({ try $0.tableExists("\(index.name)_rebuild") }) {
            try queue.write { db in
                try db.execute(sql: "DROP TABLE \(index.name)_rebuild")
            }
        }
        try drainStale(index, in: queue, options: options)
    }

    /// Drops a replaced index.
    ///
    /// The one long write in the repair, for the index that grew: freeing its
    /// pages cannot be split up, because iOS's SQLite refuses writes to an
    /// index's own tables. The app's reads carry on meanwhile, sync is waiting
    /// on this, and it happens once.
    private static func drainStale(
        _ index: ExternalContentSearchIndex,
        in queue: DatabaseQueue,
        options: Options
    ) throws {
        let stale = "\(index.name)_stale"
        guard try queue.read({ try $0.tableExists(stale) }) else { return }
        try queue.write { db in
            try db.execute(sql: "DROP TABLE \(stale)")
        }
    }

    private static func fileBytes(_ queue: DatabaseQueue) throws -> Int64 {
        try queue.read { db in
            let pages = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let size = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 4096
            return pages * size
        }
    }
}

/// Runs `SearchIndexRepair` once per install, fills in any user dictionary
/// entry's search text not yet written, and brings footnotes into the
/// commentary index, in the background, and lets sync wait for it: sync is
/// what writes the content these indexes read. Then, and after each sync or
/// import, makes the word lists of the indexes written since (`SearchWordLists`).
@MainActor
enum SearchIndexMaintenance {
    private static let completedKey = "SearchIndexRepair.completed.v1"
    private static var task: Task<Void, Never>?
    private static var wordListTask: Task<Void, Never>?

    /// The word lists of the indexes written since they were made, after any
    /// maintenance running or refresh asked for before, one at a time.
    static func refreshWordLists() {
        let previous = wordListTask ?? task
        wordListTask = Task.detached(priority: .utility) {
            await previous?.value
            do {
                var config = Configuration()
                config.busyMode = .timeout(10)
                let queue = try DatabaseQueue(path: ModuleDatabase.shared.fileURL.path, configuration: config)
                defer { try? queue.close() }
                let started = Date()
                let kept = try SearchWordLists.refresh(queue)
                if kept > 0 { print("[SearchIndex] listed the words of \(kept) indexes in \(Int(Date().timeIntervalSince(started) * 1000)) ms") }
            } catch {
                print("[SearchIndex] word lists stopped: \(error)")
            }
        }
    }

    static func start(defaults: UserDefaults = .standard) {
        guard task == nil else { return }
        let needsRepair = !defaults.bool(forKey: completedKey)
        task = Task.detached(priority: .utility) {
            let url = ModuleDatabase.shared.fileURL
            do {
                var config = Configuration()
                config.busyMode = .timeout(10)
                let queue = try DatabaseQueue(path: url.path, configuration: config)
                defer { try? queue.close() }
                if needsRepair {
                    let started = Date()
                    let report = try SearchIndexRepair.repair(queue)
                    print("[SearchIndex] repaired \(report.rebuilt) (swapped \(report.swapped)) in \(Int(Date().timeIntervalSince(started)))s: \(report.bytesBefore / 1_000_000) MB -> \(report.bytesAfter / 1_000_000) MB\(report.vacuumed ? ", compacted" : "")")
                    defaults.set(true, forKey: completedKey)
                }
                // Nothing to do, and one quick query, once every entry has it.
                let filled = try DictionarySearchText.fillMissing(in: queue)
                if filled > 0 { print("[SearchIndex] wrote search text for \(filled) dictionary entries") }
                let started = Date()
                if try CommentaryFootnoteSearch.upgrade(queue) {
                    print("[SearchIndex] added footnotes to the commentary index in \(Int(Date().timeIntervalSince(started)))s")
                }
                let listing = Date()
                let kept = try SearchWordLists.refresh(queue)
                if kept > 0 { print("[SearchIndex] listed the words of \(kept) indexes in \(Int(Date().timeIntervalSince(listing) * 1000)) ms") }
            } catch {
                // Not marked done: the next launch picks up where this stopped.
                print("[SearchIndex] maintenance stopped: \(error)")
            }
        }
    }

    static func waitUntilFinished() async {
        await task?.value
    }
}

/// The words of each of the phone's full-text indexes, for a search for part
/// of a word (`*faith`), kept as core keeps a module's (`LampSearchWords`):
/// read with nothing held, then kept in a write as short as the inserts, and
/// only for an index still as it was read. An index written since, as the
/// notes' is whenever one is edited, is read as text by such a search until
/// its list is made again.
enum SearchWordLists {
    /// Makes the list of each index without one as it now is; how many.
    @discardableResult
    static func refresh(_ queue: DatabaseQueue) throws -> Int {
        let stale = try queue.read { db in
            try LampSearchWords.indexes(in: db).filter { try !LampSearchWords.isCurrent(index: $0, in: db) }
        }
        var kept = 0
        for index in stale {
            guard let vocabulary = try queue.writeWithoutTransaction({ try LampSearchWords.vocabulary(of: index, in: $0) })
            else { continue }
            if try queue.write({ try LampSearchWords.write(vocabulary, in: $0) }) { kept += 1 }
        }
        return kept
    }
}

/// A user dictionary entry's definitions as plain text, for its search index:
/// each sense's definition, short definition and gloss at every level, in
/// print order, as core's dictionary compiler writes `search_text` into a
/// module file, and parted as it parts them, so a quoted phrase is found
/// within one text and not across two.
enum DictionarySearchText {
    static func text(fromSensesJSON json: String?) -> String {
        DictionarySense.outline(DictionarySense.senses(fromJSON: json))
            .flatMap { [$0.definitionText, $0.shortDefinitionText, $0.gloss].compactMap { $0 } }
            .filter { !$0.isEmpty }
            .joined(separator: LampModuleCompiler.searchTextBoundary)
    }

    /// Writes the text of each entry without it, a module's or every one's.
    /// An entry with no text gets an empty one, so it isn't read again.
    @discardableResult
    static func fill(in db: Database, moduleId: String? = nil) throws -> Int {
        guard try db.columns(in: "dictionary_entries").contains(where: { $0.name == "search_text" }) else {
            return 0
        }
        var sql = "SELECT rowid, senses_json FROM dictionary_entries WHERE search_text IS NULL"
        var arguments: StatementArguments = []
        if let moduleId {
            sql += " AND module_id = ?"
            arguments = [moduleId]
        }
        let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        for row in rows {
            try db.execute(
                sql: "UPDATE dictionary_entries SET search_text = ? WHERE rowid = ?",
                arguments: [text(fromSensesJSON: row["senses_json"]), row["rowid"] as Int64]
            )
        }
        return rows.count
    }

    /// In batches, so the app's own writes get between them.
    static func fillMissing(in queue: DatabaseQueue, batch: Int = 500) throws -> Int {
        guard try queue.read({ try $0.tableExists("dictionary_entries") }) else { return 0 }
        var total = 0
        while true {
            let written: Int = try queue.write { db in
                guard try db.columns(in: "dictionary_entries").contains(where: { $0.name == "search_text" }) else {
                    return 0
                }
                let rows = try Row.fetchAll(db, sql: """
                    SELECT rowid, senses_json FROM dictionary_entries
                    WHERE search_text IS NULL LIMIT ?
                    """, arguments: [batch])
                for row in rows {
                    try db.execute(
                        sql: "UPDATE dictionary_entries SET search_text = ? WHERE rowid = ?",
                        arguments: [text(fromSensesJSON: row["senses_json"]), row["rowid"] as Int64]
                    )
                }
                return rows.count
            }
            total += written
            if written < batch { return total }
        }
    }
}

/// A commentary unit's footnotes as plain text, for its search index: each
/// note's text, as a commentary module carries it in `footnotes_text`. A
/// module built before that column gets it written here, as core's compiler
/// writes it (`JSONSupport.plainText`, which core keeps to itself).
enum CommentaryFootnoteSearchText {
    static func text(fromFootnotesJSON json: String?) -> String {
        guard let json, let data = json.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) else { return "" }
        return plainText(value)
    }

    private static func plainText(_ value: Any) -> String {
        if let string = value as? String { return string }
        if let array = value as? [Any] {
            return array.map(plainText).filter { !$0.isEmpty }.joined(separator: " ")
        }
        if let object = value as? [String: Any] {
            if let text = object["text"] as? String { return text }
            let textKeys = [
                "title", "content", "children", "introduction", "sections",
                "blocks", "subsections", "conclusion", "caption", "items",
                "tableData", "headers", "rows",
            ]
            return textKeys
                .compactMap { object[$0] }
                .map(plainText)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        return ""
    }

    /// Writes the text of each unit without it, among those after `rowid`:
    /// the ones an import has just added.
    @discardableResult
    static func fill(in db: Database, after rowid: Int64) throws -> Int {
        let rows = try Row.fetchAll(db, sql: """
            SELECT rowid, footnotes_json FROM commentary_units
            WHERE rowid > ? AND footnotes_text IS NULL
            """, arguments: [rowid])
        for row in rows {
            try db.execute(
                sql: "UPDATE commentary_units SET footnotes_text = ? WHERE rowid = ?",
                arguments: [text(fromFootnotesJSON: row["footnotes_json"]), row["rowid"] as Int64]
            )
        }
        return rows.count
    }

    /// Every unit's, in batches, so the app's own writes get between them.
    /// In rowid order: a unit's text comes after its JSON, so a scan from the
    /// start each batch would read the whole commentary again every time.
    static func fillMissing(in queue: DatabaseQueue, batch: Int = 500) throws -> Int {
        var total = 0
        var last = Int64.min
        while true {
            let written: (count: Int, last: Int64?) = try queue.write { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT rowid, footnotes_json FROM commentary_units
                    WHERE rowid > ? AND footnotes_text IS NULL ORDER BY rowid LIMIT ?
                    """, arguments: [last, batch])
                for row in rows {
                    try db.execute(
                        sql: "UPDATE commentary_units SET footnotes_text = ? WHERE rowid = ?",
                        arguments: [text(fromFootnotesJSON: row["footnotes_json"]), row["rowid"] as Int64]
                    )
                }
                return (rows.count, rows.last?["rowid"])
            }
            total += written.count
            guard written.count == batch, let through = written.last else { return total }
            last = through
        }
    }
}

/// Brings footnotes into the commentary search index once v32 has given
/// each unit a `footnotes_text`, by filling it in and making the index again
/// with it. Off the launch path, on the maintenance connection: a commentary's
/// index can run to hundreds of megabytes.
///
/// The old index stays live and exact until the new one is swapped in. Its
/// update trigger is first kept to the columns it indexes, so that writing
/// each unit's notes doesn't index its body over again: that made the upgrade
/// take nearly four times as long, on a copy of the NIC.
enum CommentaryFootnoteSearch {
    /// Whether it had anything to do. A run cut short is finished by the next.
    @discardableResult
    static func upgrade(
        _ queue: DatabaseQueue,
        options: SearchIndexRepair.Options = SearchIndexRepair.Options(),
        batch: Int = 500
    ) throws -> Bool {
        let index = ExternalContentSearchIndex.commentary
        let needed: Bool = try queue.read { db in
            guard try db.tableExists(index.name), try db.tableExists(index.content),
                  try db.columns(in: index.content).contains(where: { $0.name == "footnotes_text" })
            else { return false }
            return try !index.exists(in: db)
        }
        guard needed else {
            // A swap whose old index was still being dropped.
            if try queue.read({ try $0.tableExists(index.name) }) {
                try SearchIndexRepair.clearLeftovers(of: index, in: queue, options: options)
            }
            return false
        }

        // The index as v4 made it. Its triggers are put right too, as v27 only
        // did that for an index already in every column it now indexes.
        let old = ExternalContentSearchIndex(
            name: index.name, content: index.content, rowid: index.rowid,
            columns: ["title", "search_text"], tokenize: nil
        )
        try queue.write { db in
            guard try db.columns(in: index.name).map(\.name) == old.columns else { return }
            try old.installTriggers(in: db)
            try db.execute(sql: "DROP TRIGGER \(index.name)_update")
            try db.execute(sql: """
                CREATE TRIGGER \(index.name)_update AFTER UPDATE OF title, search_text ON \(index.content) BEGIN
                    INSERT INTO \(index.name)(\(index.name), rowid, title, search_text)
                    VALUES ('delete', old.rowid, old.title, old.search_text);
                    INSERT INTO \(index.name)(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END
                """)
        }
        _ = try CommentaryFootnoteSearchText.fillMissing(in: queue, batch: batch)
        try SearchIndexRepair.replace(index, in: queue, options: options)
        return true
    }
}

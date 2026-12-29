import Foundation
import GRDB
import LampCore
import LampModuleKit
@testable import Lamp_Bible

// What tests fill an old store with. The app no longer calls any of it.

extension ModuleDatabase {
    func replacePendingModuleConflicts<T: Encodable>(
        moduleId: String,
        type: ModuleType,
        conflicts: [T],
        key: (T) -> String
    ) throws {
        let encoded = try conflicts.map { (key($0), try JSONEncoder().encode($0)) }
        try writePersonal(type) { db in
            try Self.requireUnclaimedModule(moduleId, in: db)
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
                .filter { (row: Row) in LampExactID.same(row["module_id"] as String, moduleId) }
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

    func markPendingModulePublication(moduleId: String, type: ModuleType) throws {
        try writePersonal(type) { db in
            try Self.markPendingModulePublication(moduleId: moduleId, type: type, in: db)
        }
    }

    private static func markPendingModulePublication(moduleId: String, type: ModuleType, in db: Database) throws {
        try requireUnclaimedModule(moduleId, in: db)
        try db.execute(
            sql: "INSERT OR REPLACE INTO sync_pending_module_publications (module_id, type) VALUES (?, ?)",
            arguments: [moduleId, type.rawValue]
        )
    }

    func clearPendingModulePublication(moduleId: String) throws {
        try dbQueue.write { db in
            try Self.requireUnclaimedModule(moduleId, in: db)
            try db.execute(
                sql: "DELETE FROM sync_pending_module_publications WHERE module_id = ?",
                arguments: [moduleId]
            )
        }
    }

    enum ModuleCreation {
        case new                 // The user asked for a separate collection.
        case ifMissing           // An import names the collection to use.
    }

    /// A first pass can install the collection while we look up claimed IDs.
    /// Only the writer that creates it should publish it as new.
    @discardableResult
    @concurrent func insertModule(_ module: Module, creation: ModuleCreation = .new) async throws -> Bool {
        try Task.checkCancellation()
        let claims = claimedKinds
        let taken = try claimedModules(in: claims).contains { LampExactID.same($0.module.id, module.id) }
        try Task.checkCancellation()
        return try writePersonal(module.type) { db in
            let conflict = ModuleSyncError.importFailed("Another module already uses \(module.id).")
            guard !taken else { throw conflict }
            // Module's display decoder treats unknown types as notes. An
            // import may reuse only the exact type recorded in the registry.
            if let type = try String.fetchOne(db, sql: "SELECT type FROM modules WHERE id = ?", arguments: [module.id]),
               !claims.contains(where: { $0.rawValue == type }) {
                guard creation == .ifMissing, type == module.type.rawValue else { throw conflict }
                return false
            }
            // A retained row of a claimed kind still blocks the insert.
            try Self.requireUnclaimedModule(module.id, in: db)
            try module.insert(db)
            return true
        }
    }

    func saveModule(_ module: Module) throws {
        try writePersonal(module.type) { db in
            try Self.requireUnclaimedModule(module.id, in: db)
            try module.save(db)
        }
    }

    func deleteModule(id: String) throws {
        try dbQueue.write { db in
            try Self.deleteModule(id: id, in: db)
        }
    }

    private static func deleteModule(id: String, in db: Database) throws {
        try requireUnclaimedModule(id, in: db)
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
        try writePersonal(.notes) { db in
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
        try writePersonal(.notes) { db in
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

    func deleteNoteEntry(id: String) throws {
        try writePersonal(.notes) { db in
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

    func saveDevotionalEntry(_ entry: DevotionalEntry) throws {
        do {
            // Debug: Log what we're about to save
            print("[ModuleDatabase] Saving entry '\(entry.title)' with mediaJson: \(entry.mediaJson?.prefix(50) ?? "nil")")

            try writePersonal(.devotional) { db in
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

    /// A writing's stored second, for core's held save and its deletions.
    static let writingSecondStatement = "SELECT last_modified FROM devotional_entries WHERE id = ?"

    /// Saves a writing made here that no editor held, a new one or a copy:
    /// dated after any copy stored and any deletion, as a held save is.
    /// Returns the second it was stored as. `datedAfter` is another copy's
    /// second it must come after too: a conflict's, which the person is
    /// choosing between. One dated so late that nothing comes after it
    /// throws, writing nothing.
    func saveNewDevotionalEntry(_ entry: DevotionalEntry, datedAfter: Int? = nil) throws -> Int {
        try writePersonal(.devotional) { db in
            try Self.saveNewDevotionalEntry(entry, datedAfter: datedAfter, in: db)
        }
    }

    static func saveNewDevotionalEntry(_ entry: DevotionalEntry, datedAfter: Int? = nil, in db: Database) throws -> Int {
        try requireUnclaimed(.devotional, in: db)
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

    /// Deletes a writing the person deleted here. `copySavedAt` is the second
    /// of the copy they deleted, as their list showed it: noted even when sync
    /// took the row away first, so a save still on its way doesn't put back
    /// what they deleted.
    func deleteDevotionalEntry(id: String, copySavedAt: Int? = nil) throws {
        try writePersonal(.devotional) { db in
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
        try requireUnclaimed(.devotional, in: db)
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
            self?.noteWritingDeletedHere(id, second: second)
        })
    }

    func getDevotionalEntry(id: String) throws -> DevotionalEntry? {
        try dbQueue.read { db in
            try DevotionalEntry.fetchOne(db, key: id)
        }
    }

    func deleteAllEntriesForModule(moduleId: String) throws {
        try dbQueue.write { db in
            try Self.deleteAllEntriesForModule(moduleId: moduleId, in: db)
        }
    }

    static func deleteAllEntriesForModule(moduleId: String, in db: Database) throws {
        try requireUnclaimedModule(moduleId, in: db)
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

    func saveTranslation(_ translation: TranslationModule) throws {
        try dbQueue.write { db in
            try translation.save(db)
        }
    }

    func getTranslation(id: String) throws -> TranslationModule? {
        try read { try TranslationRows.getTranslation($0, id: id) }
    }

    /// Delete a plan by ID
    func deletePlan(id: String) throws {
        try dbQueue.write { db in
            _ = try Plan.deleteOne(db, key: id)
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

    /// Save a highlight set
    func saveHighlightSet(_ set: HighlightSet) throws {
        try writePersonal(.highlights) { db in
            try set.save(db)
            try Self.recordPersonalPresence(db, .highlightSet, set.id)
        }
    }

    /// Names a highlights module's set as the module is named. A rename is
    /// an edit, so the set's time moves with it: both devices keep the name
    /// of whichever copy changed last, and one renamed without saying when
    /// would be kept here and passed over everywhere else.
    func renameHighlightSets(forModule moduleId: String, name: String, description: String?) throws {
        try writePersonal(.highlights) { db in
            for var set in try HighlightSet.filter(Column("module_id") == moduleId).fetchAll(db)
            where set.name != name || set.description != description {
                set.name = name
                set.description = description
                set.lastModified = max(Int(Date().timeIntervalSince1970), set.lastModified + 1)
                try set.update(db)
            }
        }
    }

    /// Get a highlight set by ID
    func getHighlightSet(id: String) throws -> HighlightSet? {
        try dbQueue.read { db in
            try HighlightSet.fetchOne(db, key: id)
        }
    }

    /// Save a highlight entry and return it with the assigned ID
    @discardableResult
    func saveHighlight(_ highlight: HighlightEntry) throws -> HighlightEntry {
        try writePersonal(.highlights) { db in
            var entry = highlight
            try entry.insert(db)
            try Self.recordPersonalPresence(db, .highlight, Self.ledgerKey(entry))
            return entry
        }
    }

    /// Delete a highlight entry by ID
    func deleteHighlight(id: Int64) throws {
        try writePersonal(.highlights) { db in
            try Self.deleteRecordingHighlights(db, HighlightEntry.filter(key: id))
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

    private static func deleteRecordingHighlights(
        _ db: Database, _ request: QueryInterfaceRequest<HighlightEntry>
    ) throws {
        for entry in try request.fetchAll(db) {
            _ = try entry.delete(db)
            try recordPersonalDeletion(db, .highlight, ledgerKey(entry))
        }
    }

    /// Get highlight count for a set
    func getHighlightCount(setId: String) throws -> Int {
        try dbQueue.read { db in
            try HighlightEntry
                .filter(Column("set_id") == setId)
                .fetchCount(db)
        }
    }

    /// Save a highlight theme. It leaves its set's time alone, so a theme
    /// renamed after another device deleted the set goes with the set: a
    /// Mac's deletion takes each highlight with it, so a set kept for a
    /// theme would be kept empty, and the set's time also decides whose name
    /// wins when copies merge.
    func saveHighlightTheme(_ theme: HighlightTheme) throws {
        try writePersonal(.highlights) { db in
            try theme.save(db)
            try Self.recordPersonalPresence(db, .highlightTheme, Self.ledgerKey(theme))
        }
    }
}

extension ModuleSyncManager {
    /// Copies a commentary module's units, with the footnote text a module
    /// carries for search; one from before it gets its text written here. A
    /// standalone module's units are named for it (`standaloneModuleId`),
    /// having no module of their own.
    static func copyCommentaryUnits(
        from dbAlias: String,
        standaloneModuleId: String?,
        in db: Database
    ) throws {
        let carriesFootnotesText = try Row.fetchAll(db, sql: "PRAGMA \(dbAlias).table_info(commentary_units)")
            .contains { ($0["name"] as String?) == "footnotes_text" }
        let lastRowid = try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM commentary_units") ?? 0
        try copyCompiled(
            "commentary_units", of: .commentary, from: dbAlias,
            filling: standaloneModuleId == nil ? [:] : [
                "id": ":module || ':' || id", "module_id": ":module",
                // The parent named as its unit now is; none stays none.
                "parent_id": ":module || ':' || parent_id",
            ],
            arguments: ["module": standaloneModuleId], in: db
        )
        if !carriesFootnotesText {
            try CommentaryFootnoteSearchText.fill(in: db, after: lastRowid)
        }
    }

    /// Copies a commentary volume's front-matter sections, where it has
    /// them: one built before core's step 4 has no such table, and a 2.2
    /// volume's is empty. A series file's rows are named for the module
    /// they're installed as, as its units are, and so is the parent each
    /// names.
    static func copyCommentaryFrontMatter(
        from dbAlias: String,
        standaloneModuleId: String?,
        in db: Database
    ) throws {
        let present = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(dbAlias).sqlite_master WHERE type = 'table' AND name = 'commentary_front_matter')
            """) ?? false
        guard present else { return }
        try copyCompiled(
            "commentary_front_matter", of: .commentary, from: dbAlias,
            filling: standaloneModuleId == nil ? [:] : [
                "id": ":module || ':' || id", "module_id": ":module",
                "parent_id": ":module || ':' || parent_id",
            ],
            order: "rowid",
            arguments: ["module": standaloneModuleId], in: db
        )
    }

    /// Copies a dictionary's articles, where it has them: one compiled before
    /// core's lexicon 3.1 has no such table, and a 3.0 or earlier one an
    /// empty one. Each row names its module, as its entries do.
    static func copyDictionaryArticles(from dbAlias: String, in db: Database) throws {
        let present = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(dbAlias).sqlite_master WHERE type = 'table' AND name = 'dictionary_articles')
            """) ?? false
        guard present else { return }
        try copyCompiled("dictionary_articles", of: .dictionary, from: dbAlias, order: "rowid", in: db)
    }

    /// A dictionary's own account of its publication, kept beside its
    /// entry in `modules`.
    static let dictionaryBibliography = ["editor", "publisher", "year", "isbn", "language"]

    /// Copies one table of an attached module: every column it shares with
    /// this database's `destination`, so a column both have arrives without
    /// a list to edit, less those this database numbers itself
    /// (`excluding`), and with `filling` giving, as SQL over the source row,
    /// the columns this database sets for itself. Named arguments in
    /// `filling` and `filter` bind from `arguments`.
    private static func copyRows(
        from alias: String,
        table: String,
        into destination: String,
        excluding: Set<String> = [],
        filling: [String: String] = [:],
        filter: String? = nil,
        order: String? = nil,
        arguments: [String: (any DatabaseValueConvertible)?] = [:],
        in db: Database
    ) throws {
        func columns(_ schema: String, _ table: String) throws -> [String] {
            try Row.fetchAll(db, sql: "PRAGMA \(schema).table_info(\(table))").compactMap { $0["name"] as String? }
        }
        let held = Set(try columns("main", destination))
        let shared = try columns(alias, table).filter {
            held.contains($0) && !excluding.contains($0) && filling[$0] == nil
        }
        let filled = filling.sorted { $0.key < $1.key }
        let sql = """
            INSERT INTO \(destination) (\((shared + filled.map(\.key)).joined(separator: ", ")))
            SELECT \((shared + filled.map(\.value)).joined(separator: ", "))
            FROM \(alias).\(table)
            \(filter.map { "WHERE \($0)" } ?? "")
            \(order.map { "ORDER BY \($0)" } ?? "")
            """
        // Only the arguments the statement names: SQLite refuses others.
        let named = arguments.filter { sql.contains(":\($0.key)") }
        try db.execute(sql: sql, arguments: StatementArguments(named))
    }

    /// `copyRows` for a table core says a compiled module holds, into where
    /// `CompiledModuleLanding` says this database keeps it.
    static func copyCompiled(
        _ table: String,
        of kind: ModuleType,
        from alias: String,
        filling: [String: String] = [:],
        filter: String? = nil,
        order: String? = nil,
        arguments: [String: (any DatabaseValueConvertible)?] = [:],
        in db: Database
    ) throws {
        guard let landing = CompiledModuleLanding.table(table, of: kind) else {
            throw ModuleSyncError.importFailed("No place here for a \(kind.rawValue) module's \(table)")
        }
        try ModuleDatabase.requireUnclaimed(kind, in: db)
        try copyRows(
            from: alias, table: table, into: landing.destination,
            excluding: Set(landing.notKept.keys), filling: filling, filter: filter, order: order,
            arguments: arguments, in: db
        )
    }

    /// Whether two copies of a note say the same thing.
    static func sameNoteContent(_ local: NoteEntry, _ cloud: NoteEntry) -> Bool {
        local.title == cloud.title
            && local.content == cloud.content
            && LampSyncJSONComparison.sameValue(local.verseRefsJson, cloud.verseRefsJson)
            && LampSyncJSONComparison.sameValue(local.footnotesJson, cloud.footnotesJson)
            && LampSyncJSONComparison.sameValue(local.mediaJson, cloud.mediaJson)
    }

    /// A peer may already have converted this writing. Compare the two
    /// spellings here so an equal-time match keeps the exact local row.
    static func sameDevotionalContent(_ local: DevotionalEntry, _ cloud: DevotionalEntry) -> Bool {
        func storedTags(_ tags: String?) -> [String] {
            LampDevotional.storedTags((tags ?? "").split(separator: ",").map(String.init))
        }
        // The library has no separate series ID. It writes the name in
        // both columns. A distinct ID on the phone still matters.
        func independentSeriesID(_ entry: DevotionalEntry) -> String? {
            LampExactID.same(entry.seriesId, entry.seriesName) ? nil : entry.seriesId
        }
        func emptyOrRepeated(_ entry: DevotionalEntry) -> Bool {
            guard let field = entry.footnotesJson else { return true }
            if LampSyncJSONComparison.sameValue(field, nil) { return true }
            if let text = try? JSONDecoder().decode(String.self, from: Data(field.utf8)),
               text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            return LampPersonalWritingFile.Row.footnotesRepeatBody(field, content: entry.contentJson)
        }
        let sameSecond = (local.lastModified ?? 0) == (cloud.lastModified ?? 0)
        func sameMedia() -> Bool {
            if LampSyncJSONComparison.sameValue(local.mediaJson, cloud.mediaJson) { return true }
            guard sameSecond else { return false }
            if let rebuilt = local.rebuiltMediaJSON {
                return LampSyncJSONComparison.sameValue(rebuilt, cloud.mediaJson)
            }
            if let rebuilt = cloud.rebuiltMediaJSON {
                return LampSyncJSONComparison.sameValue(rebuilt, local.mediaJson)
            }
            return false
        }
        // A save can supply a title for a blank. A real edit advances lastModified.
        let sameTitle = sameWritingField(local.title, cloud.title)
            || (sameSecond && (LampExactID.same(LampDevotional.storedTitle(local.title), cloud.title)
                || LampExactID.same(local.title, LampDevotional.storedTitle(cloud.title))))
        return sameTitle
            && sameWritingField(local.subtitle, cloud.subtitle)
            && sameWritingField(local.author, cloud.author)
            && sameWritingField(local.date, cloud.date)
            && storedTags(local.tags).elementsEqual(storedTags(cloud.tags)) { LampExactID.same($0, $1) }
            && sameWritingField(local.category, cloud.category)
            && LampExactID.same(independentSeriesID(local), independentSeriesID(cloud))
            && sameWritingField(local.seriesName, cloud.seriesName)
            && local.seriesOrder == cloud.seriesOrder
            && LampSyncJSONComparison.sameValue(local.keyScripturesJson, cloud.keyScripturesJson)
            && sameWritingSummary(local.summaryJson, cloud.summaryJson)
            && (LampSyncJSONComparison.sameValue(local.contentJson, cloud.contentJson)
                || LampExactID.same(LampPortableDevotionalMedia.plainMarkdown(from: local.contentJson), cloud.contentJson)
                || LampExactID.same(LampPortableDevotionalMedia.plainMarkdown(from: cloud.contentJson), local.contentJson))
            && (LampSyncJSONComparison.sameValue(local.footnotesJson, cloud.footnotesJson)
                || (emptyOrRepeated(local) && emptyOrRepeated(cloud)))
            && sameMedia()
            && LampExactID.same(local.relatedIds ?? "", cloud.relatedIds ?? "")
    }

    /// Only accept a difference if one side is exactly what
    /// writePersonalDevotional would store for the other.
    private static func sameWritingField(_ a: String?, _ b: String?) -> Bool {
        func stored(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        }
        return LampExactID.same(a, b) || LampExactID.same(stored(a), b) || LampExactID.same(a, stored(b))
    }

    /// A summary can arrive as a JSON string for the phone's plain text
    /// object. Never discard annotations, references or unknown fields.
    private static func sameWritingSummary(_ a: String?, _ b: String?) -> Bool {
        if LampSyncJSONComparison.sameValue(a, b) { return true }
        func exports(_ original: String?, as other: String?) -> Bool {
            guard let original, let value = try? JSONSerialization.jsonObject(
                with: Data(original.utf8), options: .fragmentsAllowed
            ) else { return false }
            let text: String
            if let string = value as? String {
                text = string
            } else if let object = value as? [String: Any], let string = object["text"] as? String,
                      object.allSatisfy({ key, value in
                          key == "text" || (["annotations", "footnote_refs"].contains(key) && (value as? [Any])?.isEmpty == true)
                      }) {
                text = string
            } else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let other else { return trimmed.isEmpty }
            guard !trimmed.isEmpty, let plain = try? JSONDecoder().decode(String.self, from: Data(other.utf8))
            else { return false }
            return LampExactID.same(trimmed, plain)
        }
        return exports(a, as: b) || exports(b, as: a)
    }
}

extension DictionarySearchText {
    /// Writes the text of each entry without it, in batches, so the app's own
    /// writes get between them. An entry with no text gets an empty one, so it
    /// isn't read again.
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

extension CommentaryFootnoteSearchText {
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

/// The words of each of the phone's full-text indexes, for a search for part
/// of a word (`*faith`), kept as core keeps a module's (`LampSearchWords`):
/// read with nothing held, then kept in a write as short as the inserts, and
/// only for an index still as it was read. The app no longer makes them:
/// nothing searches the old store.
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

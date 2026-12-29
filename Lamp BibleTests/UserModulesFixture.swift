import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

/// A phone store for migration tests. Its parent stands in for Documents,
/// including the media folders. Nothing is registered with a sync manager.
enum UserModulesFixture {
    static let source = "webdav:https://fixture.invalid/Lamp|reader"
    static let otherSource = "webdav:https://archive.invalid/Lamp|reader"
    static let extraNotes = "\u{301}study\u{200D}group\u{600}"
    static let verse = 1_001_001
    private static let second = 1_730_000_000
    private static let digest = String(repeating: "ab", count: 32)

    static func legacySwitch(in store: ModuleDatabase, previous: SyncSettings) throws {
        let json = String(decoding: try JSONEncoder().encode(previous), as: UTF8.self)
        try store.write { db in
            try db.execute(sql: "INSERT INTO sync_backend_transition VALUES (1, ?)", arguments: [json])
        }
    }

    static func empty(
        in test: XCTestCase, files: FileManager = .default, probe: (@Sendable (String) throws -> Bool)? = nil
    ) throws -> ModuleDatabase {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        test.addTeardownBlock { assertSharedLibraryIsEmpty() }
        test.addTeardownBlock { try await remove(folder) }
        let root = folder.appendingPathComponent("Support/Library")
        let phone = probe.map { check in PhoneLibrary(rootURL: root, probe: { _, id in try check(id) }) }
            ?? PhoneLibrary(rootURL: root, fileManager: files)
        return try ModuleDatabase(at: folder.appendingPathComponent("usermodules.db"), phone: phone)
    }

    /// An empty store with every kind claimed but `unclaimed`, whose old rows
    /// a test still writes itself. With none left out it is as the app opens.
    /// An unclaimed kind refuses an import.
    static func claimed(in test: XCTestCase, except unclaimed: Set<ModuleType> = []) async throws -> ModuleDatabase {
        let store = try empty(in: test)
        try claimCollections(store, except: unclaimed)
        try await store.phone.load()
        try await store.phone.refreshEditableNotes()
        try await store.phone.refreshEditableWriting()
        return store
    }

    /// Moves `kinds` out of the old store, whose rows a test wrote, as the
    /// app does. All of them must arrive: a module the conversion set aside
    /// would leave the test reading nothing.
    @concurrent static func move(_ kinds: [ModuleType], in store: ModuleDatabase) async throws {
        let held = try await store.read { db in
            try kinds.flatMap {
                switch $0 {
                // A bundled row stays in the bundle.
                case .translation: try String.fetchAll(db, sql: "SELECT id FROM translations WHERE is_bundled = 0")
                case .highlights: try String.fetchAll(db, sql: "SELECT id FROM highlight_sets")
                // My Notes is there without a row, and a verse has one note.
                case .notes: try String.fetchAll(db, sql: """
                    SELECT id FROM modules WHERE type = 'notes' AND id <> 'notes'
                    UNION SELECT module_id || '/' || verse_id FROM note_entries
                    """)
                // So is My Writing.
                case .devotional: try String.fetchAll(db, sql: """
                    SELECT id FROM modules WHERE type = 'devotional' AND id <> ?
                    UNION SELECT module_id || '/' || id FROM devotional_entries
                    """, arguments: [WritingCollection.id])
                default: try String.fetchAll(db, sql: "SELECT id FROM modules WHERE type = ?", arguments: [$0.rawValue])
                }
            }
        }
        let exceptions = TemporaryDefaults()
        await LibraryConversion(
            database: store, phone: store.phone, support: store.documentsURL.appendingPathComponent("Support"),
            kinds: kinds, exceptionDefaults: exceptions.defaults, availableBytes: { _ in .max }
        ).run(nil)
        XCTAssertTrue(store.claimedKinds.isSuperset(of: kinds))
        var moved = try store.phone.installedModules().filter { kinds.contains($0.module.kind) }.map(\.module.id)
        if kinds.contains(.highlights) { moved += try await store.phone.library.highlightSets().map(\.id) }
        if kinds.contains(.notes) {
            let library = store.phone.library
            moved += try await library.editableModules(kind: .notes).map(\.id)
            for id in [LampPersonalModule.notes.id] + moved {
                let module = LampExactID.same(id, LampPersonalModule.notes.id) ? "notes" : id
                moved += try await library.verseNotes(moduleID: id).map { "\(module)/\($0.reference)" }
            }
        }
        if kinds.contains(.devotional) {
            let library = store.phone.library, mine = LampPersonalModule.writing.id
            let editable = try await library.editableModules(kind: .devotional).map(\.id)
            let installed = try store.phone.installedModules().filter { $0.module.kind == .devotional }.map(\.module.id)
            moved += editable
            moved += try await library.devotionals(
                moduleIDs: Set([mine] + editable + installed), preferringEditable: Set((editable + [mine]).map { LampExactID($0) })
            ).map { "\(LampExactID.same($0.moduleID, mine) ? WritingCollection.id : $0.moduleID)/\($0.id)" }
        }
        XCTAssertEqual(Set(moved.map { LampExactID($0) }), Set(held.map { LampExactID($0) }))
    }

    /// Installs a translation of just these verses, or none. The store must
    /// have moved its translations already.
    @concurrent static func installTranslation(
        _ id: String, name: String = "Test", versification: String? = nil, departures: [String]? = nil,
        verses: [Int: String], in store: ModuleDatabase
    ) async throws {
        XCTAssertTrue(store.isClaimed(.translation))
        var meta: [String: Any] = ["schemaVersion": "1.0", "type": "translation", "id": id, "name": name,
                                   "abbreviation": String(name.prefix(4)).uppercased(), "language": "en"]
        meta["versification"] = versification
        meta["versificationMappings"] = departures
        let books = Dictionary(grouping: verses.keys) { $0 / 1_000_000 }.sorted { $0.key < $1.key }.map { number, refs in
            let chapters = Dictionary(grouping: refs) { $0 / 1_000 % 1_000 }.sorted { $0.key < $1.key }.map { chapter, refs in
                ["chapter": chapter, "verses": refs.sorted().map { ["v": $0 % 1_000, "content": verses[$0]!] }] as [String: Any]
            }
            return ["number": number, "id": "B\(number)", "name": LampBibleReferenceFormatter.bookName(number),
                    "testament": number < 40 ? "OT" : "NT", "chapters": chapters] as [String: Any]
        }
        let folder = store.documentsURL.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let result = try LampModuleCompiler().compile(
            data: JSONSerialization.data(withJSONObject: ["meta": meta, "books": books]),
            sourceFilename: "\(id).json", destinationURL: folder.appendingPathComponent("\(id).lamp")
        )
        _ = try await store.phone.conversionLibrary.install(from: result.outputURL)
        try await store.phone.load()
    }

    /// Changes an installed module's own file, to hold what no import here
    /// would leave in it.
    static func alter(
        _ id: String, in store: ModuleDatabase, _ change: @escaping @Sendable (Database) throws -> Void
    ) async throws {
        let files = try store.phone.installedModules()
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id))
        let writer = try DatabaseQueue(path: url.path)
        try await writer.write(change)
        try writer.close()
        try await store.phone.load { files }
    }

    /// A library of dictionaries, each with an entry for every key.
    static func dictionaries(
        _ dictionaries: [(id: String, keyType: String?, entries: KeyValuePairs<String, String>)], in test: XCTestCase
    ) async throws -> ModuleDatabase {
        let store = try empty(in: test)
        for (id, keyType, entries) in dictionaries {
            try store.saveModule(Module(id: id, type: .dictionary, name: id, filePath: "\(id).lamp", keyType: keyType))
            try await store.write { db in
                for (key, lemma) in entries { try DictionaryEntry(moduleId: id, key: key, lemma: lemma).insert(db) }
            }
        }
        try await move([.dictionary], in: store)
        return store
    }

    /// A sync manager reads its conflicts in the background as it's made, and
    /// a test can end first. macOS answers a file that appears during a
    /// folder's removal with "not permitted", so try again until the read ends.
    private static func remove(_ folder: URL) async throws {
        for _ in 0..<40 {
            do { return try FileManager.default.removeItem(at: folder) }
            catch CocoaError.fileWriteNoPermission { try await Task.sleep(for: .milliseconds(50)) }
        }
        try FileManager.default.removeItem(at: folder)
    }

    /// Keep the other endpoint's agreement, but none of the invented
    /// revisions or unfinished work at the endpoint the pass will use.
    static func settled(
        in test: XCTestCase, editableBook: Bool = true, compiled: (ModuleCompilationResult) throws -> Void = { _ in }
    ) throws -> ModuleDatabase {
        let store = try make(in: test, editableBook: editableBook, compiled: compiled)
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM sync_backend_transition;
                DELETE FROM sync_pending_module_conflicts;
                DELETE FROM sync_pending_module_publications;
                DELETE FROM sync_pending_manifest_changes;
                DELETE FROM sync_file_records WHERE source = ?;
                """, arguments: [source])
        }
        return store
    }

    private static func archived(
        _ kind: LampModuleKind, id: String, schema: String, populate: (Database) throws -> Void
    ) throws -> Data {
        try LampPersonalFile.archive(kind: kind, moduleID: id, schema: LampPersonalFile.metaSchema + schema) { db in
            try db.execute(sql: "INSERT INTO module_meta (id, name, is_editable) VALUES (?, ?, 0)", arguments: [id, id])
            try populate(db)
        }
    }

    static func readOnlyNotes(id: String = "class", mediaJSON: String? = nil) throws -> Data {
        try archived(.notes, id: id, schema: LampPersonalNotesFile.schema) { db in
            try NoteEntry(id: NoteEntry.panelID(moduleId: id, verseId: verse), moduleId: id,
                          verseId: verse, content: "Opening words.", lastModified: second, mediaJson: mediaJSON).insert(db)
        }
    }

    /// A convertible collection, editable module and read-only file for
    /// each of notes and writing. Keep the two pictures and deletion history.
    /// The server supplies the read-only files.
    static func personal(in test: XCTestCase, myNotesOnly: Bool = false) throws -> (ModuleDatabase, [(String, Data)]) {
        let store = try empty(in: test)
        try notes(in: store, extraNotes: myNotesOnly ? nil : "group")
        try writings(in: store)
        try highlights(in: store)
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM sync_pending_module_conflicts;
                UPDATE devotional_entries SET related_ids = NULL, series_id = series_name;
                """)
        }
        try store.saveModule(Module(id: "journal", type: .devotional, name: "Journal",
                                    filePath: "journal.lamp", isEditable: true))
        _ = try store.saveNewDevotionalEntry(DevotionalEntry(
            id: "evening", moduleId: "journal", title: "Evening", content: "Read John."
        ))
        // A set with no marks still publishes its own module ID.
        try store.saveModule(Module(id: "empty", type: .highlights, name: "Empty",
                                    filePath: "empty.lamp", isEditable: true))
        try store.saveHighlightSet(HighlightSet(id: "blank", moduleId: "empty", name: "Empty", translationId: "OTHER"))

        let notes = try readOnlyNotes()
        let writing = try archived(.devotional, id: "daily", schema: LampPersonalWritingFile.schema) { db in
            try DevotionalEntry(id: "morning", moduleId: "daily", title: "Morning",
                                content: "Read Genesis.", lastModified: second).insert(db)
        }
        return (store, (myNotesOnly ? [] : [("Notes/class.lamp", notes)]) + [("Writing/daily.lamp", writing)])
    }

    static func make(
        in test: XCTestCase, editableBook: Bool = true, compiled: (ModuleCompilationResult) throws -> Void = { _ in }
    ) throws -> ModuleDatabase {
        let store = try empty(in: test)
        try installedModules(in: store, editableBook: editableBook, compiled: compiled)
        try notes(in: store)
        try writings(in: store)
        try readOnlyCollections(in: store)
        try highlights(in: store)
        try sync(in: store)
        return store
    }

    // A hand import can publish files.
    // Compile real sources and call its static copiers on this store instead.
    // Write the registry rows the old import wrote, including which dates and
    // bibliography fields it left NULL.
    private static func installedModules(
        in store: ModuleDatabase, editableBook: Bool, compiled: (ModuleCompilationResult) throws -> Void
    ) throws {
        let folder = store.fileURL.deletingLastPathComponent().appendingPathComponent("build")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guide = editableBook ? book : book.replacingOccurrences(of: #""isEditable":true"#, with: #""isEditable":false"#)
        for (id, json) in [
            ("HEB1", translation), ("roots", roots), ("terms", terms), ("beginnings", volume),
            ("guide", guide), ("start", plan), ("review", quiz), ("practice", practice)
        ] {
            let result = try LampModuleCompiler().compile(
                data: Data(json.utf8), sourceFilename: "\(id).json",
                destinationURL: folder.appendingPathComponent("\(id).lamp")
            )
            try copy(result, into: store)
            try compiled(result)
        }
        let series = try compileSeries(in: folder)
        try copy(series, into: store)
        try compiled(series)
        let cache = store.fileURL.deletingLastPathComponent().appendingPathComponent("ModuleMediaCache")
        for (id, kind) in [("guide", LampBookMediaFiles.Kind.book), ("beginnings", .commentary), ("origins", .commentary)] {
            let folders = LampBookMediaFiles.cacheFolders(
                cacheRootURL: cache, moduleID: id, kind: kind, otherModulesOfKind: kind == .book ? [] : ["origins", "beginnings"]
            )
            _ = try picture(at: folders.install.appendingPathComponent("map.png"))
        }
    }

    static func compileSeries(in folder: URL, includeExodus: Bool = true) throws -> ModuleCompilationResult {
        let manifest = folder.appendingPathComponent("series.json")
        try Data(series(includeExodus: includeExodus).utf8).write(to: manifest)
        try Data(genesis.utf8).write(to: folder.appendingPathComponent("OR_Gen.json"))
        if includeExodus {
            try Data(exodus.utf8).write(to: folder.appendingPathComponent("OR_Exod.json"))
        }
        return try LampModuleCompiler().compileSeries(seriesURL: manifest, volumesDirectory: folder)
    }

    /// A case of an older Lamp's import that `keep` doesn't reproduce.
    struct NotReproduced: Error { let why: String }

    /// Leaves the old store as an older Lamp's import of this file did, where
    /// - a translation, commentary or quiz wasn't there yet, or
    /// - each note or writing was new there or later than the one held, or
    ///   had been deleted there since, and so stayed out.
    /// Those the file lacks stay, and a module that then says other than its
    /// file is one to publish. Throws for anything else, such as two versions
    /// saved in one second, which were set aside as a conflict.
    static func keep(_ archive: Data, id: String, type: ModuleType, in store: ModuleDatabase) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let unpacked = folder.appendingPathComponent("unpacked.sqlite"), digest = LampSyncContentRevision.digest(for: archive)
        try LampZlib.decompress(archive, to: unpacked)
        let queue = try DatabaseQueue(path: unpacked.path)
        defer { try? queue.close() }
        guard [.notes, .devotional].contains(type) else {
            let tables: [ModuleType: String] = [.translation: "translations", .commentary: "modules", .quiz: "quiz_modules"]
            guard let table = tables[type] else { throw NotReproduced(why: "a \(type.rawValue) file") }
            guard try store.read({ try Row.fetchOne($0, sql: "SELECT 1 FROM \(table) WHERE id = ?", arguments: [id]) }) == nil
            else { throw NotReproduced(why: "\(id) is there already") }
            let file = folder.appendingPathComponent("\(id).lamp")
            try archive.write(to: file)
            // How many it has of these tells a series file from a volume.
            let counts = try queue.read { db in
                try ["series_meta", "commentary_books"].reduce(into: [String: Int]()) { counts, table in
                    if try db.tableExists(table) { counts[table] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") }
                }
            }
            return try copy(ModuleCompilationResult(
                outputURL: file, moduleID: id, kind: type, formatVersion: "", tableCounts: counts,
                uncompressedByteCount: 0, compressedByteCount: archive.count, sha256: digest
            ), into: store)
        }
        // Its notes took the panel's names on the way in.
        guard !LampExactID.same(id, LampSyncLocalDeletion.notesCollectionID) else { throw NotReproduced(why: "My Notes") }
        let (meta, notes, writings) = try queue.read { db in
            (try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM module_meta WHERE id = ?", arguments: [id])),
             type == .notes ? try NoteEntry.fetchAll(db) : [], type == .devotional ? try DevotionalEntry.fetchAll(db) : [])
        }
        try store.write { db in
            let deletions = try ModuleDatabase.personalDeletionLedger(in: db)
            /// What the module then holds, and whether that is other than the file.
            func joined<Entry: FetchableRecord & TableRecord>(
                _ file: [Entry], _ kind: LampPersonalItemKind, key: (Entry) -> String, modified: (Entry) -> Int?
            ) throws -> (rows: [Entry], differs: Bool) {
                func isLive(_ entry: Entry) -> Bool { !deletions.isDeleted(kind, key(entry), itemModified: modified(entry)) }
                let held = try Entry.filter(Column("module_id") == id).fetchAll(db), live = file.filter(isLive)
                guard held.allSatisfy(isLive) else { throw NotReproduced(why: "one held is older than its deletion") }
                let theirs = Dictionary(uniqueKeysWithValues: live.map { (LampExactID(key($0)), $0) })
                for mine in held {
                    if let new = theirs[LampExactID(key(mine))], (modified(new) ?? 0) <= (modified(mine) ?? 0) {
                        throw NotReproduced(why: "the \(key(mine)) held is as late as the file's")
                    }
                }
                let kept = held.filter { theirs[LampExactID(key($0))] == nil }
                return (kept + live, !kept.isEmpty || live.count < file.count)
            }
            var (notes, notesDiffer) = try joined(notes, .note, key: \.id, modified: \.lastModified)
            var (writings, writingsDiffer) = try joined(writings, .devotional, key: \.id, modified: \.lastModified)
            // They were matched by verse, which this name holds.
            guard notes.allSatisfy({ $0.id == NoteEntry.panelID(moduleId: id, verseId: $0.verseId) }) else {
                throw NotReproduced(why: "a note under another name than the panel's")
            }
            for i in notes.indices {
                notes[i].searchText = NoteEntry.searchText(content: notes[i].content, footnotes: notes[i].footnotes)
            }
            for i in writings.indices {
                writings[i].searchText = writings[i].toDevotional()?.searchText ?? writings[i].searchText
            }
            try Module(id: id, type: type, name: meta["name"], description: meta["description"], author: meta["author"],
                       version: meta["version"], filePath: "\(id).lamp", fileHash: digest,
                       lastSynced: second, isEditable: meta["is_editable"]).save(db)
            try ModuleDatabase.deleteAllEntriesForModule(moduleId: id, in: db)
            for note in notes { try note.insert(db) }
            for writing in writings { try writing.insert(db) }
            if notesDiffer || writingsDiffer {
                try db.execute(sql: "INSERT OR REPLACE INTO sync_pending_module_publications (module_id, type) VALUES (?, ?)",
                               arguments: [id, type.rawValue])
            }
            try db.execute(sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ?", arguments: [id])
        }
    }

    static func copy(_ result: ModuleCompilationResult, into store: ModuleDatabase) throws {
        let sqlite = result.outputURL.deletingPathExtension().appendingPathExtension("sqlite")
        try LampZlib.decompress(fileAt: result.outputURL, to: sqlite)
        try store.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS compiled", arguments: [sqlite.path])
            defer { try? db.execute(sql: "DETACH DATABASE compiled") }
            try db.inTransaction {
                try copyRows(result, in: db)
                return .commit
            }
        }
    }

    private static func copyRows(_ result: ModuleCompilationResult, in db: Database) throws {
        let id = result.moduleID
        let path = result.outputURL.lastPathComponent
        let install = ["file_path": ":path", "file_hash": ":hash", "last_synced": ":now"]
        let dated = install.merging(["created_at": ":now", "updated_at": ":now"]) { _, new in new }
        let arguments: [String: (any DatabaseValueConvertible)?] = [
            "module": id, "path": path, "hash": result.sha256, "now": second
        ]
        func copy(_ table: String, filling: [String: String] = [:], order: String? = nil) throws {
            try ModuleSyncManager.copyCompiled(
                table, of: result.kind, from: "compiled", filling: filling, order: order, arguments: arguments, in: db
            )
        }
        switch result.kind {
        case .translation:
            var metadata = dated
            metadata["is_bundled"] = "0"
            try copy("translation_meta", filling: metadata)
            try copy("books", filling: ["id": ":module || ':' || id", "translation_id": ":module", "book_number": "id"])
            try copy("verses", filling: ["translation_id": ":module"])
            try copy("headings", filling: ["translation_id": ":module"])
        case .plan:
            try copy("plans", filling: dated)
            try copy("plan_days")
        case .quiz:
            try copy("quiz_modules")
            try copy("quiz_questions")
        case .dictionary:
            let row = try XCTUnwrap(Row.fetchOne(
                db, sql: "SELECT * FROM compiled.module_metadata WHERE id = ?", arguments: [id]
            ))
            try Module(
                id: id, type: .dictionary, name: row["name"] ?? id, description: row["description"],
                author: row["author"], version: row["version"], filePath: path, fileHash: result.sha256,
                lastSynced: second, isEditable: false, keyType: row["key_type"],
                seriesFull: row["series_full"], seriesAbbrev: row["series_abbrev"]
            ).save(db)
            let columns = ModuleSyncManager.dictionaryBibliography
            let bibliography: [(any DatabaseValueConvertible)?] = columns.map { row[$0] as DatabaseValue? }
            try db.execute(
                sql: "UPDATE modules SET " + columns.map { "\($0) = ?" }.joined(separator: ", ") + " WHERE id = ?",
                arguments: StatementArguments(bibliography + [id])
            )
            try copy("dictionary_entries")
            try ModuleSyncManager.copyDictionaryArticles(from: "compiled", in: db)
        case .book:
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, description, author, version, file_path, file_hash, last_synced, is_editable)
                SELECT id, 'book', title, description, author, version, ?, ?, ?, is_editable FROM compiled.book_modules
                """, arguments: [path, result.sha256, second])
            try copy("book_modules")
            try copy("book_sections", order: "rowid")
        case .commentary:
            let isSeries = result.tableCounts["series_meta"] != nil
            if isSeries {
                let columns = UserModulesInventory.seriesColumns.joined(separator: ", ")
                try db.execute(sql: """
                    INSERT INTO commentary_series (\(columns))
                    SELECT \(columns) FROM compiled.series_meta WHERE id = ?
                    """, arguments: [id])
            }
            let book = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM compiled.commentary_books LIMIT 1"))
            let series = try Row.fetchOne(db, sql: "SELECT * FROM commentary_series WHERE id = ?", arguments: [id])
            let name: String? = isSeries ? series?["name"] : book["series_full"]
            let abbreviation: String? = isSeries ? series?["abbreviation"] : book["series_abbrev"]
            let seriesTitle = isSeries && (result.tableCounts["commentary_books"] ?? 0) > 1 ? name : nil
            try Module(
                id: id, type: .commentary, name: seriesTitle ?? book["title"] ?? "Unknown", description: name, author: book["author"],
                filePath: path, fileHash: result.sha256, lastSynced: second,
                seriesFull: isSeries ? nil : name, seriesAbbrev: isSeries ? nil : abbreviation,
                seriesId: isSeries ? id : nil, createdAt: second, updatedAt: second
            ).save(db)
            if isSeries {
                try ModuleSyncManager.copyCompiled(
                    "commentary_books", of: .commentary, from: "compiled",
                    filling: ["id": ":module || ':' || book_number", "module_id": ":module",
                              "series_full": ":name", "series_abbrev": ":abbr"],
                    arguments: ["module": id, "name": name, "abbr": abbreviation], in: db
                )
            } else {
                try copy("commentary_books")
            }
            let prefix = isSeries ? id : nil
            try ModuleSyncManager.copyCommentaryUnits(from: "compiled", standaloneModuleId: prefix, in: db)
            try ModuleSyncManager.copyCommentaryFrontMatter(from: "compiled", standaloneModuleId: prefix, in: db)
        case .notes, .devotional, .highlights:
            XCTFail("Personal modules have their own save paths")
        }
    }

    static let translation = #"""
        {"meta":{"schemaVersion":"1.0","type":"translation","id":"HEB1","name":"בראשית","abbreviation":"HEB1",
          "language":"he","languageName":"Hebrew","textDirection":"rtl","description":"Genesis in Hebrew",
          "translationPhilosophy":"literal","year":2024,"publisher":"Study Press","copyright":"Study Press",
          "copyrightYear":2024,"license":"CC0","sourceTexts":{"ot":["Masoretic Text"]},"features":{"footnotes":true},
          "versification":"org","versificationMappings":["GEN 1:1 = GEN 1:1"]},
         "books":[{"number":1,"id":"Gen","name":"בראשית","testament":"OT","chapters":[{"chapter":1,
          "headings":[{"beforeVerse":1,"level":2,"text":"הבריאה","kind":"division"}],
          "verses":[{"v":1,"ref":1001001,"content":{"text":"בראשית ברא אלהים",
            "annotations":[{"type":"italic","start":7,"end":10}],"footnoteRefs":[{"id":"a","offset":6}]},
            "footnotes":[{"id":"a","content":"In the beginning."}],"paragraph":true,"poetry":{"indent":1},
            "crossReferences":[{"offset":6,"refs":[{"sv":43001001}]}]}]}]}]}
        """#

    private static let roots = #"""
        {"meta":{"schemaVersion":"2.1","id":"roots","type":"dictionary","name":"Hebrew roots","keyType":"strongs-hebrew",
          "description":"A short lexicon","author":"J. Smith","editor":"A. Reader","publisher":"Study Press","year":2024,
          "isbn":"9780306406157","language":"he","version":"1.0","seriesFull":"Word studies","seriesAbbrev":"WS"},
         "entries":[{"key":"H1254","lemma":"ברא","transliteration":"bara","pronunciation":"baw-raw","language":"he",
          "senses":[{"id":"1","partOfSpeech":"verb","definition":"to create"}]}]}
        """#

    static let terms = #"""
        {"meta":{"schemaVersion":"3.1","id":"terms","type":"dictionary","name":"Themes","keyType":"headword","language":"english"},
         "entries":[{"key":"creation","lemma":"Creation","division":"C",
          "blocks":[{"type":"paragraph","content":{"text":"Making the world."}}]},
          {"key":"light","lemma":"Light","division":"L",
          "blocks":[{"type":"paragraph","content":{"text":"The first light."}},{"type":"image","mediaId":"dawn"}]}],
         "media":[{"id":"dawn","type":"image","filename":"dawn.png","mimeType":"image/png"}]}
        """#

    private static func series(includeExodus: Bool) -> String {
        let secondVolume = includeExodus ? #",{"id":"OR_Exod","book":"Exod","bookNumber":2,"title":"Exodus","author":"J. Smith"}"# : ""
        return #"""
        {"meta":{"schemaVersion":"1.0","id":"origins","type":"commentary-series","name":"Origins","abbreviation":"OR",
          "description":"Studies in Genesis","editor":"A. Reader","publisher":"Study Press","testament":"OT",
          "language":"en","website":"https://fixture.invalid/origins"},
         "editorPreface":"For readers.","introduction":{"text":"The beginning."},
         "abbreviations":[{"abbrev":"LXX","expansion":"Septuagint"}],
         "bibliography":[{"subsection":"General","content":{"text":"A book."}}],
         "volumes":[{"id":"OR_Gen","book":"Gen","bookNumber":1,"title":"Genesis","author":"J. Smith"}\#(secondVolume)]}
        """#
    }

    // Keep the legacy unit tree and exercise the series compiler's 2.3
    // block, section and picture paths in the same file.
    private static let exodus = #"""
        {"meta":{"schemaVersion":"2.3","id":"OR_Exod","type":"commentary","title":"Exodus",
          "seriesFull":"Origins","seriesAbbrev":"OR","author":"J. Smith"},
         "book":"Exod","bookNumber":2,"media":[{"id":"map","type":"image","filename":"map.png","mimeType":"image/png"}],
         "frontMatter":{"sections":[{"id":"intro","title":"Introduction","sections":[{"id":"places","title":"Places",
          "blocks":[{"type":"image","mediaId":"map"}]}]}]},
         "chapters":[{"chapter":1,"sections":[{"id":"opening","title":"Egypt","sv":2001001,"ev":2001031,
          "blocks":[{"type":"paragraph","content":{"text":"Compare Moses."}}]}]}]}
        """#

    private static let genesis = #"""
        {"meta":{"schemaVersion":"2.2","id":"OR_Gen","type":"commentary","seriesAbbrev":"OR","seriesFull":"Origins",
          "title":"Genesis","author":"J. Smith","editor":"A. Reader","publisher":"Study Press","year":2024},
         "book":"Gen","bookNumber":1,"abbreviations":[{"abbrev":"MT","expansion":"Masoretic Text"}],
         "frontMatter":{"dedication":"For the reader."},"indices":{"subjects":{"creation":["1:1"]}},
         "chapters":[{"chapter":1,"sections":[{"title":"Creation","sv":1001001,"ev":1001031,"level":1,
          "introduction":{"text":"The first chapter."},"subsections":[{"title":"The week","sv":1001001,"ev":1001031,
          "pericopae":[{"title":"Days","sv":1001001,"ev":1001031,
            "translation":{"text":"In the beginning."},"verses":[{"sv":1001001,"suffix":"a",
              "commentary":{"text":"The opening sentence.","footnote_refs":[{"id":"1","offset":20}]},
              "footnotes":[{"id":"1","content":{"text":"Compare John."}}]}]}]}]}]}]}
        """#

    static let volume = #"""
        {"meta":{"schemaVersion":"2.3","id":"beginnings","type":"commentary","title":"Beginnings",
          "description":"A guide to Genesis.","seriesFull":"First things","seriesAbbrev":"FT"},
         "book":"Gen","bookNumber":1,"media":[{"id":"map","type":"image","filename":"map.png","mimeType":"image/png"}],
         "frontMatter":{"sections":[{"id":"intro","title":"Introduction","sections":[{"id":"places","title":"Places",
          "blocks":[{"type":"image","mediaId":"map"}]}]}]},
         "chapters":[{"chapter":1,"sections":[{"id":"opening","title":"First things","sv":1001001,"ev":1001031,
          "blocks":[{"type":"paragraph","content":{"text":"Compare John 1."}}]}]}]}
        """#

    static let book = #"""
        {"meta":{"schemaVersion":"1.0","id":"guide","type":"book","title":"Study guide","subtitle":"Beginnings",
          "description":"Reading Genesis","author":"J. Smith","editor":"A. Reader","publisher":"Study Press","year":2024,
          "edition":"First","isbn":"9780306406157","language":"he","textDirection":"rtl","isEditable":true,
          "copyright":"Study Press","license":"CC0",
          "version":"1.0","tags":["study"],"coverMediaId":"map","created":1730000000,"lastModified":1730000001,"genre":"theology"},
         "media":[{"id":"map","type":"image","filename":"map.png","mimeType":"image/png"}],
         "footnotes":[{"id":"1","content":"Compare John."}],
         "sections":[{"id":"first","type":"chapter","number":"1","title":"Connections","subtitle":"John",
          "keyScriptures":[{"sv":1001001}],"sections":[{"id":"read","type":"section","title":"Read","order":1,
            "content":[{"type":"paragraph","content":{"text":"קראו את בראשית לצד יוחנן."}}]}]}]}
        """#

    static let plan = #"""
        {"meta":{"schemaVersion":"1.0","id":"start","type":"plan","name":"Beginnings","description":"Genesis",
          "author":"J. Smith","fullDescription":"Read the opening verse.","source":"Study guide","license":"CC0"},
         "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001}]}]}
        """#

    static let quiz = #"""
        {"meta":{"schemaVersion":"1.0","id":"review","type":"quiz","planId":"start","name":"Day one",
          "description":"Creation","ageGroups":[{"id":"adult","label":"Adult","ageRange":"18+"}]},
         "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001,"quizzes":{"adult":[
          {"question":{"text":"Who was with God in the beginning?"},"answer":{"text":"The Word."},"theme":"narrative",
           "christFocused":true,"references":[1001001],"crossReferences":[43001001]},
          {"question":"Who created the heavens?","answer":"God.","theme":"narrative",
           "christFocused":false,"references":[1001001]}]}}]}]}
        """#

    // Keep review's unknown question count beside a quiz that declares one.
    static let practice = #"""
        {"meta":{"schemaVersion":"1.0","id":"practice","type":"quiz","planId":"start","name":"Practice",
          "questionsPerReading":1,"ageGroups":[{"id":"adult","label":"Adult","ageRange":"18+"}]},
         "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001,"quizzes":{"adult":[
          {"question":"What did God create?","answer":"The heavens and the earth.","theme":"narrative",
           "christFocused":false,"references":[1001001]}]}}]}]}
        """#

    // Only notes and writings mirror their sync paths under Documents.
    static func picture(in store: ModuleDatabase, path: String) throws -> DevotionalMediaReference {
        try picture(at: store.fileURL.deletingLastPathComponent().appendingPathComponent(path))
    }

    private static func picture(at url: URL) throws -> DevotionalMediaReference {
        let bytes = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        return DevotionalMediaReference(
            id: "map", type: .image, filename: url.lastPathComponent, mimeType: "image/png",
            size: bytes.count, width: 1, height: 1, alt: "Map", created: second
        )
    }

    private static func notes(in store: ModuleDatabase, extraNotes: String? = extraNotes) throws {
        let notes = LampSyncLocalDeletion.notesCollectionID
        try store.saveModule(Module(
            id: notes, type: .notes, name: "My Notes", filePath: "\(notes).lamp",
            fileHash: digest, lastSynced: second, isEditable: true, updatedAt: second + 1
        ))
        let image = try picture(in: store, path: NoteMedia.remotePath(filename: "map.png", moduleId: notes, verseId: verse))
        let note = NoteEntry(
            id: NoteEntry.panelID(moduleId: notes, verseId: verse), moduleId: notes, verseId: verse,
            title: "The beginning", content: "In the beginning.[^1]\n![Map](media/map)", verseRefs: [43_001_001],
            lastModified: second, footnotes: [UserNotesFootnote(id: "1", content: .text("Compare John."))],
            mediaJson: StoredJSON.string([image])
        )
        try store.saveImportedNoteEntry(note)
        try store.deleteNoteEntry(id: note.id)
        try store.saveNoteEntry(note) // Restored after deletion, even within a single clock tick.
        let local = try XCTUnwrap(store.getNoteEntry(id: note.id))
        var remote = local
        remote.content = "At the beginning.[^1]\n![Map](media/map)"
        remote.searchText = NoteEntry.searchText(content: remote.content, footnotes: remote.footnotes)
        try store.replacePendingModuleConflicts(
            moduleId: notes, type: .notes,
            conflicts: [NoteConflict(id: String(verse), verseId: verse, localEntry: local, cloudEntry: remote)],
            key: { $0.id }
        )
        let removed = NoteEntry(
            id: NoteEntry.panelID(moduleId: notes, verseId: verse + 1), moduleId: notes,
            verseId: verse + 1, content: "An earlier draft."
        )
        try store.saveNoteEntry(removed)
        try store.deleteNoteEntry(id: removed.id)

        try store.saveNoteEntry(NoteEntry(
            id: NoteEntry.panelID(moduleId: notes, verseId: verse + 2), moduleId: notes,
            verseId: verse + 2, content: "Pictures removed.", mediaJson: "[]"
        ))

        guard let extraNotes else { return }
        // The one pending re-import, as v25 left notes and writing modules.
        try store.saveModule(Module(
            id: extraNotes, type: .notes, name: "\u{301}Study\u{200D} group\u{600}",
            description: "Group reading notes", author: "A. Reader", version: "1.0",
            filePath: "\(extraNotes).lamp", isEditable: true
        ))
        try store.saveImportedNoteEntry(NoteEntry(
            id: NoteEntry.panelID(moduleId: extraNotes, verseId: verse), moduleId: extraNotes,
            verseId: verse, content: "Read together.", lastModified: second
        ))
    }

    // Only a hand-built file can make these modules read-only. Every notes
    // and writing compiler sets is_editable to 1, but the old import accepted
    // 0 from module_meta. It inserted the merged rows directly, without
    // stamping them as local edits.
    private static func readOnlyCollections(in store: ModuleDatabase) throws {
        try store.write { db in
            try Module(
                id: "class", type: .notes, name: "Class notes", filePath: "class.lamp",
                fileHash: digest, lastSynced: second, isEditable: false
            ).save(db)
            try NoteEntry(
                id: NoteEntry.panelID(moduleId: "class", verseId: verse), moduleId: "class",
                verseId: verse, content: "Opening words.", lastModified: second
            ).insert(db)

            try Module(
                id: "daily", type: .devotional, name: "Daily readings", filePath: "daily.lamp",
                fileHash: digest, lastSynced: second, isEditable: false
            ).save(db)
            try DevotionalEntry(
                id: "morning", moduleId: "daily", title: "Morning", content: "Read Genesis.", lastModified: second
            ).insert(db)
        }
    }

    static func prepareEditableWriting(in store: ModuleDatabase) throws -> [String] {
        // Give Daily an editable copy and omit the deliberate loss cases in My Writing.
        try store.write { db in
            try db.execute(sql: """
                UPDATE modules SET is_editable = 1 WHERE id = 'daily';
                UPDATE devotional_entries SET related_ids = NULL, series_id = series_name, footnotes_json = NULL;
                """)
        }
        let path = try LampSyncFolderLayout.devotionalMediaPath(
            moduleID: "daily", devotionalID: "evening", filename: "map.png"
        )
        let image = try picture(in: store, path: path)
        let body = "Read.[^1]\n\n![Map](media/map)\n\n[^1]: First"
        var entry = DevotionalEntry(id: "evening", moduleId: "daily", title: "Evening", content: body)
        entry.contentJson = body
        entry.footnotesJson = #"[{"id":"1","content":"First"}]"#
        entry.mediaJson = StoredJSON.string([image])
        _ = try store.saveNewDevotionalEntry(entry)
        let documents = LampWritingDocumentStore(rootURL: store.documentsURL.appendingPathComponent("WritingWorkspaces"))
        XCTAssertTrue(try documents.write(Data("Draft".utf8), writingID: entry.id, name: "outline.md", replacing: nil))
        let reviews = LampWritingReviewStore(rootURL: store.documentsURL)
        try reviews.save(LampWritingReview(writingID: entry.id).markingAssistantChange(from: "Read.", to: body))
        return ["Writing/daily.lamp", path,
                try LampWritingWorkspaceLayout.documentPath(writingID: entry.id, name: "outline.md"),
                try LampSyncFolderLayout.writingReviewPath(writingID: entry.id)]
    }

    private static func writings(in store: ModuleDatabase) throws {
        let module = WritingCollection.id
        try store.saveModule(Module(
            id: module, type: .devotional, name: "My Writing", description: "Studies in Genesis",
            author: "A. Reader", version: "1.0", filePath: "\(module).lamp",
            fileHash: digest, lastSynced: second, isEditable: true, updatedAt: second + 1
        ))
        // Never put these two keys through a Swift Set<String> or Dictionary.
        let first = "Caf\u{e9}"
        let secondID = "Cafe\u{301}"
        let image = try picture(in: store, path: LampSyncFolderLayout.devotionalMediaPath(
            moduleID: module, devotionalID: first, filename: "map.png"
        ))
        let writing = Devotional(
            meta: DevotionalMeta(
                id: first, title: first, subtitle: "First light", author: "A. Reader",
                date: "2024-10-27", tags: ["creation", "study"], category: "study",
                series: DevotionalSeriesInfo(id: "mornings", name: "Mornings", order: 1),
                keyScriptures: [DevotionalKeyScripture(sv: verse)], created: second, lastModified: second
            ),
            summary: .plain("Reading Genesis."),
            content: .blocks([
                .heading("A beginning", level: 2), .paragraph("Read the first verse slowly."),
                DevotionalContentBlock(type: .image, mediaId: image.id)
            ]),
            footnotes: [DevotionalFootnote(id: "1", content: .plain("See John 1."))],
            relatedDevotionals: [secondID], media: [image]
        )
        _ = try store.saveNewDevotionalEntry(DevotionalEntry(from: writing, moduleId: module))
        let local = try XCTUnwrap(store.getDevotionalEntry(id: first)?.toDevotional())
        var cloud = local
        cloud.meta.title = "Opening words"
        try store.replacePendingModuleConflicts(
            moduleId: module, type: .devotional,
            conflicts: [DevotionalConflict(id: first, localEntry: local, cloudEntry: cloud)], key: { $0.id }
        )

        // On APFS these byte-distinct writing IDs share one picture file.
        // Both paths resolve to it, so write the same bytes through each.
        let otherImage = try picture(in: store, path: LampSyncFolderLayout.devotionalMediaPath(
            moduleID: module, devotionalID: secondID, filename: "map.png"
        ))
        let followUp = Devotional(
            meta: DevotionalMeta(
                id: secondID, title: secondID, date: "2024-10-28",
                series: DevotionalSeriesInfo(id: "mornings", name: "Mornings", order: 2),
                created: second + 86_400, lastModified: second + 86_400
            ),
            media: [otherImage],
            markdownContent: "![Map](media/map)\n\n"
                + String(repeating: "Read the first verse again.\n\n", count: 4096) + "End of study."
        )
        _ = try store.saveNewDevotionalEntry(DevotionalEntry(from: followUp, moduleId: module))
        let savedAt = try store.saveNewDevotionalEntry(DevotionalEntry(
            id: "forgotten", moduleId: module, title: "Draft", content: "A first attempt."
        ))
        try store.deleteDevotionalEntry(id: "forgotten", copySavedAt: savedAt)
    }

    private static func highlights(in store: ModuleDatabase) throws {
        // The default set has a different ID from the module that carries it.
        for (module, set, name) in [
            ("personal-highlights-HEB1", "personal-highlights:HEB1", "My Highlights"),
            ("verbs", "verbs", "Verbs"),
            // HighlightManager.createHighlightSet numbers the module independently of the UUID.
            ("heb1-highlights-2", "19F03EA2-FEF6-43B3-9F30-1E9421CD150A", "Places")
        ] {
            try store.saveModule(Module(
                id: module, type: .highlights, name: name, description: "Study marks", filePath: "\(module).lamp",
                fileHash: digest, lastSynced: second, isEditable: true, createdAt: second, updatedAt: second
            ))
            try store.saveHighlightSet(HighlightSet(
                id: set, moduleId: module, name: name, description: "Study marks",
                translationId: "HEB1", created: second, lastModified: second
            ))
            try store.saveHighlight(HighlightEntry(setId: set, ref: verse, sc: 7, ec: 10, color: .yellow))
            try store.saveHighlight(HighlightEntry(setId: set, ref: verse, sc: 0, ec: 6, style: .underlineSolid, color: nil))
            try store.saveHighlightTheme(HighlightTheme(
                setId: set, color: .yellow, style: .highlight, name: "Action", description: "Verbs of creation"
            ))
            try store.saveHighlightTheme(HighlightTheme(
                setId: set, color: .yellow, style: .underlineSolid, name: "Time"
            ))
        }
    }

    private static func sync(in store: ModuleDatabase) throws {
        let time = Date(timeIntervalSince1970: Double(second))
        let documents = try ["Caf\u{e9}", "Cafe\u{301}"].map {
            try LampWritingWorkspaceLayout.documentPath(writingID: $0, name: "\u{301}outline.md")
        }
        // directoryName hashes the ID's UTF-8, so each writing has its own folder.
        guard documents[0] != documents[1] else {
            XCTFail("The two writing IDs must have distinct workspace directories")
            return
        }
        let extra = try LampSyncFolderLayout.modulePath(kind: .notes, moduleID: extraNotes)
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files = [
            extra: .init(),
            "Quizzes/review.lamp": .init(uploadedDigest: digest, installedRevision: "q1"),
            "Notes/notes.lamp": {
                var record = LampSyncFileRecords.Record(uploadedDigest: digest, pendingRevision: "n1")
                record.offered = ["row": "mark"]
                return record
            }(),
            "Writing/writing.lamp": .init(uploadedDigest: digest, installedRevision: "w1", pendingRevision: "w2"),
            "Books/removed.lamp": .init(installedRevision: "b1")
        ]
        try store.saveLibraryRecords(records, source: source, at: time)
        for (index, path) in documents.enumerated() {
            let revision = "d\(index + 1)"
            try store.recordSyncUpload(
                source: source, path: path, digest: digest, revision: revision, replacing: nil, at: time
            )
            records.sources[source, default: .init()].files[path] = .init(uploadedDigest: digest, installedRevision: revision)
        }
        for path in ["Books/removed.lamp"] + documents {
            try store.recordSyncLocalDeletion(source: source, path: path, at: time.addingTimeInterval(1))
        }
        // A pass finishing after deletion retains the documents' revisions
        // until the deletions are carried, but forgets the removed module.
        try store.saveLibraryRecords(records, source: source, at: time.addingTimeInterval(2))
        records.sources[otherSource, default: .init()].files = ["Quizzes/review.lamp": .init(installedRevision: "other-q")]
        try store.saveLibraryRecords(records, source: otherSource, at: time)
        try store.recordSyncUpload(
            source: source, path: "Plans/start.lamp", digest: digest, revision: "p2", replacing: "p1", at: time
        )
        try store.markPendingModulePublication(moduleId: LampSyncLocalDeletion.notesCollectionID, type: .notes)
        try store.markPendingModulePublication(moduleId: WritingCollection.id, type: .devotional)
        try legacySwitch(in: store, previous: .default)
    }
}

extension ModuleSearch {
    /// What the app's search finds, without the rest of the page.
    func search(query: String, filter: ModuleSearchFilter = .default, limit: Int = 50) async throws -> [ModuleSearchResult] {
        try await searchByKind(query: query, filter: filter, limit: limit).results
    }
}

extension ModuleDatabase {
    /// Where a fixture's old store is kept, open or not.
    var fileURL: URL { documentsURL.appendingPathComponent("usermodules.db") }

    /// A copy of these files as a killed app leaves them, with nothing
    /// holding them open and the old store's log still beside it. With or
    /// without that store.
    func killed(in test: XCTestCase, keepingOldStore keeping: Bool = true) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: documentsURL, to: folder)
        test.addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("usermodules.db")
        XCTAssertNotNil(try Self.oldStore(at: file)["-wal"])
        try Self.removeOldStore(at: file, only: keeping ? ["-shm"] : nil)
        return file
    }

    static func removeOldStore(at file: URL, only suffixes: [String]? = nil) throws {
        for suffix in suffixes ?? ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: file.path + suffix) {
            try FileManager.default.removeItem(atPath: file.path + suffix)
        }
    }

    /// Its file and log. A read may make the shared memory file.
    static func oldStore(at file: URL) throws -> [String: Data] {
        try ["", "-wal"].reduce(into: [:]) { found, suffix in
            guard FileManager.default.fileExists(atPath: file.path + suffix) else { return }
            found[suffix] = try Data(contentsOf: URL(fileURLWithPath: file.path + suffix))
        }
    }

    /// Whether each open of that file was only to read.
    static func opens(of file: URL) -> [Bool] {
        storeOpens.withLock { $0.filter { $0.path == file.path }.map(\.readOnly) }
    }
}

final class UserModulesFixtureTests: XCTestCase {
    func testCurrentSchemaContents() throws {
        let store = try UserModulesFixture.make(in: self)
        XCTAssertNil(store.setAsideFolder)
        try store.read { db in
            try checkCoverage(db)
            try checkInstallations(db)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            let migrations = try String.fetchSet(db, sql: "SELECT identifier FROM grdb_migrations")
            XCTAssertTrue(migrations.contains("v49_library_claims"))
            let types = try String.fetchSet(db, sql: """
                SELECT type FROM modules
                UNION SELECT 'translation' FROM translations
                UNION SELECT 'plan' FROM plans
                UNION SELECT 'quiz' FROM quiz_modules
                """)
            XCTAssertEqual(types, Set(ModuleType.allCases.map(\.rawValue)))
            try checkLedger(db)
        }
        try checkContents(store)
        try checkConflicts(store)
        try checkSync(store)
    }

    private func uncoveredColumns(_ db: Database, table: String, type: ModuleType? = nil) throws -> Set<String> {
        let columns = try db.columns(in: table)
        let counts = columns.map { column in
            let name = column.name.quotedDatabaseIdentifier
            // SQLite evaluates the schema's default expression with the column's affinity.
            let differs = column.defaultValueSQL.map { " AND \(name) IS NOT (\($0))" } ?? ""
            return "COUNT(*) FILTER (WHERE \(name) NOT IN ('', '[]', '{}', 0)\(differs))"
        }
        let filter = type == nil ? "" : " WHERE type = ?"
        let row = try XCTUnwrap(Row.fetchOne(
            db, sql: "SELECT COUNT(*), \(counts.joined(separator: ", ")) FROM \(table.quotedDatabaseIdentifier)\(filter)",
            arguments: type.map { [$0.rawValue] } ?? []
        ))
        let scope = type.map { "\(table)[\($0.rawValue)]" } ?? table
        XCTAssertGreaterThan(row[0] as Int, 0, "Empty \(scope)")
        var missing = Set<String>()
        for (index, column) in columns.enumerated() where (row[index + 1] as Int) == 0 {
            missing.insert("\(scope).\(column.name)")
        }
        return missing
    }

    private func checkCoverage(_ db: Database) throws {
        let neverWritten = [
            "note_entries.record_change_tag": "Core writes recordChangeTag: nil and no app writer sets a tag.",
            "devotional_entries.record_change_tag": "Core writes recordChangeTag: nil and no app writer sets a tag.",
            "devotional_entries.subscription_id": "No app writer assigns a subscription.",
            "devotional_entries.is_read_only": "No subscription sets this flag. Core writes 0 and local rows can leave it NULL."
        ]
        var exceptions = [
            "translations.is_bundled": "Both import paths write 0. Bundled translations live in a separate database."
        ]
        var uncovered = Set<String>()
        for (table, destination) in try UserModulesInventory.checked(in: db) {
            if case .dropped = destination { continue }
            if table == "library_claims" {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table.quotedDatabaseIdentifier)"), 0)
                continue
            }
            uncovered.formUnion(try uncoveredColumns(db, table: table))
        }
        // Require the personal modules to exercise their own metadata even if
        // a dictionary or commentary already covered the same columns.
        for kind in [ModuleType.notes, .devotional] {
            uncovered.formUnion(try uncoveredColumns(db, table: "modules", type: kind))
            let scope = "modules[\(kind.rawValue)]"
            for column in ["key_type"] + ModuleSyncManager.dictionaryBibliography {
                exceptions["\(scope).\(column)"] = "Only a dictionary supplies its key type and bibliography."
            }
            for column in ["series_full", "series_abbrev", "series_id"] {
                exceptions["\(scope).\(column)"] = "Only dictionary and commentary registrations carry series metadata."
            }
            exceptions["\(scope).created_at"] = """
                Local default creation sets this. These modules have been imported, and the old import
                replaced the registration without a creation date. A later ModuleEditSheet save sets only updated_at.
                """
        }
        let expected = neverWritten.merging(exceptions) { first, _ in first }
        for key in uncovered.subtracting(expected.keys).sorted() { XCTFail("No non-default fixture value for \(key)") }
        for (key, reason) in expected {
            XCTAssertTrue(uncovered.contains(key), "Stale exception for \(key)")
            XCTAssertFalse(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
        }
        XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(record_change_tag) FROM note_entries"), 0)
        XCTAssertEqual(try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM devotional_entries
            WHERE record_change_tag IS NOT NULL OR subscription_id IS NOT NULL OR is_read_only <> 0
            """), 0)
        XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translations WHERE is_bundled <> 0"), 0)

        // External-content indexes can return the source's count even when
        // empty. Compare their indexed documents with the actual row counts.
        let indexes = ExternalContentSearchIndex.all.map { ($0.name, $0.content) } + [
            ("book_sections_fts", "book_sections"), ("devotional_entries_fts", "devotional_entries")
        ]
        for (index, content) in indexes {
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(index)_docsize"),
                           try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(content)"), index)
        }
        for (table, depth) in [("book_sections", "depth"), ("commentary_units", "level"), ("commentary_front_matter", "depth")] {
            XCTAssertEqual(try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM \(table) child JOIN \(table) parent ON child.parent_id = parent.id
                    WHERE child.module_id = parent.module_id AND child.\(depth) = parent.\(depth) + 1
                )
                """), true, "Missing child in \(table)")
        }
    }

    private func checkInstallations(_ db: Database) throws {
        // quiz_modules has no file_hash or last_synced in v48.
        let pending = try String.fetchAll(db, sql: """
            SELECT id FROM modules WHERE file_hash IS NULL OR last_synced IS NULL
            UNION ALL SELECT id FROM translations WHERE file_hash IS NULL OR last_synced IS NULL
            UNION ALL SELECT id FROM plans WHERE file_hash IS NULL OR last_synced IS NULL
            """)
        XCTAssertEqual(pending.map(LampExactID.init), [LampExactID(UserModulesFixture.extraNotes)])
        let dictionary = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM modules WHERE id = 'roots'"))
        XCTAssertEqual(dictionary["key_type"] as String?, "strongs-hebrew")
        XCTAssertEqual(dictionary["editor"] as String?, "A. Reader")
        XCTAssertEqual(dictionary["year"] as Int?, 2024)
        XCTAssertNil(dictionary["created_at"] as Int?)
        XCTAssertNil(dictionary["updated_at"] as Int?)
        for table in ["devotional_media", "devotional_publications", "devotional_subscriptions"] {
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table))"), false, table)
        }
    }

    private func checkContents(_ store: ModuleDatabase) throws {
        let extra = try XCTUnwrap(store.registry.oldModule(id: "\u{301}study\u{200D}group\u{600}", excluding: []))
        XCTAssertTrue(extra.isEditable)
        XCTAssertNil(extra.fileHash)
        XCTAssertNil(extra.lastSynced)
        XCTAssertEqual(extra.type, .notes)
        XCTAssertTrue(LampExactID.same(extra.name, "\u{301}Study\u{200D} group\u{600}"))
        let local = try XCTUnwrap(store.getNoteEntry(id: "\(extra.id):1001001"))
        XCTAssertEqual(local.content, "Read together.")
        XCTAssertNil(local.mediaJson)
        XCTAssertEqual(try store.getNoteEntry(id: "personal-notes:1001003")?.mediaJson, "[]")
        XCTAssertEqual(try store.registry.oldModule(id: "class", excluding: [])?.isEditable, false)
        XCTAssertEqual(try store.getNoteEntry(id: "class:1001001")?.content, "Opening words.")
        XCTAssertEqual(try store.registry.oldModule(id: "daily", excluding: [])?.isEditable, false)
        let imported = try XCTUnwrap(store.getDevotionalEntry(id: "morning"))
        XCTAssertEqual(imported.moduleId, "daily")
        XCTAssertFalse(imported.isFromSubscription)
        let note = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:1001001"))
        XCTAssertEqual(note.title, "The beginning")
        XCTAssertEqual(note.footnotes?.first?.plainText, "Compare John.")
        XCTAssertEqual(note.media.first?.filename, "map.png")
        XCTAssertEqual(try store.read {
            try String.fetchAll($0, sql: "SELECT text FROM translation_verses WHERE translation_id = 'HEB1' AND ref = 1001001")
        }, ["בראשית ברא אלהים"])
        let (review, asked) = try store.read { db in
            (try QuizModule.fetchOne(db, key: "review"),
             try QuizQuestion.filter(Column("quiz_module_id") == "review").order(Column("question_index")).fetchAll(db))
        }
        XCTAssertNil(try XCTUnwrap(review).questionsPerReading)
        let question = try XCTUnwrap(asked.first)
        XCTAssertEqual([question.day, question.sv, question.ev], [1, 1_001_001, 1_001_001])
        XCTAssertEqual(question.ageGroup, "adult")
        XCTAssertTrue(question.christFocused)
        XCTAssertEqual(question.references, [1_001_001])
        XCTAssertEqual(question.crossReferences, [43_001_001])
        XCTAssertEqual(try store.getHighlightSet(id: "personal-highlights:HEB1")?.moduleId, "personal-highlights-HEB1")

        let set = try XCTUnwrap(store.getHighlightSet(id: "19F03EA2-FEF6-43B3-9F30-1E9421CD150A"))
        XCTAssertEqual(set.moduleId, "heb1-highlights-2")
        let marks = try store.getHighlights(setId: set.id, ref: UserModulesFixture.verse)
        XCTAssertTrue(marks.contains { $0.highlightStyle == .underlineSolid && $0.color == nil })

        let first = try XCTUnwrap(store.getDevotionalEntry(id: "Caf\u{e9}"))
        let next = try XCTUnwrap(store.getDevotionalEntry(id: "Cafe\u{301}"))
        XCTAssertFalse(LampExactID.same(first.id, next.id))
        XCTAssertTrue(LampExactID.same(first.title, "Caf\u{e9}"))
        XCTAssertTrue(LampExactID.same(next.title, "Cafe\u{301}"))
        let writing = try XCTUnwrap(first.toDevotional())
        XCTAssertEqual(writing.meta.series?.name, "Mornings")
        XCTAssertEqual(writing.content.allBlocks.last?.mediaId, "map")
        XCTAssertEqual(writing.media?.first?.filename, "map.png")
        XCTAssertEqual(next.toDevotional()?.media?.first?.filename, "map.png")
        let root = store.fileURL.deletingLastPathComponent()
        for path in ["ModuleMediaCache/guide/map.png", "CommentaryMediaCache/beginnings/map.png",
                     "CommentaryMediaCache/origins/map.png", "NoteMedia/notes/1001001/map.png",
                     "WritingMedia/writing/Caf\u{e9}/map.png",
                     "WritingMedia/writing/Cafe\u{301}/map.png"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), path)
        }
        XCTAssertGreaterThan(next.contentJson.utf8.count, 100_000)
        XCTAssertTrue(next.contentJson.hasSuffix("End of study."))
    }

    private func checkLedger(_ db: Database) throws {
        let extra = "\(UserModulesFixture.extraNotes):1001001"
        XCTAssertNotNil(try LampPersonalLedgerStore.entry(db, .note, extra)?.presentSince)
        let restored = try XCTUnwrap(LampPersonalLedgerStore.entry(db, .note, "personal-notes:1001001"))
        let removed = try XCTUnwrap(LampPersonalLedgerStore.entry(db, .note, "personal-notes:1001002"))
        XCTAssertGreaterThan(try XCTUnwrap(restored.presentSince), try XCTUnwrap(restored.deletedAt))
        XCTAssertGreaterThan(try XCTUnwrap(removed.deletedAt), try XCTUnwrap(removed.presentSince))
        let ids = ["Caf\u{e9}", "Cafe\u{301}"]
        let keys = try String.fetchAll(db, sql: """
            SELECT item_key FROM personal_sync_ledger WHERE kind = ? AND item_key IN (?, ?)
            """, arguments: [LampPersonalItemKind.devotional.rawValue, ids[0], ids[1]])
        XCTAssertEqual(Set(keys.map(LampExactID.init)), Set(ids.map(LampExactID.init)))
        for key in ids {
            let entry = try XCTUnwrap(LampPersonalLedgerStore.entry(db, .devotional, key))
            let writing = try XCTUnwrap(DevotionalEntry.fetchOne(db, key: key))
            XCTAssertTrue(LampExactID.same(writing.id, key))
            XCTAssertEqual(try XCTUnwrap(writing.lastModified), Int(try XCTUnwrap(entry.presentSince) / 1_000))
        }
        let forgotten = try XCTUnwrap(LampPersonalLedgerStore.entry(db, .devotional, "forgotten"))
        XCTAssertGreaterThan(try XCTUnwrap(forgotten.deletedAt), try XCTUnwrap(forgotten.presentSince))
        XCTAssertNil(try DevotionalEntry.fetchOne(db, key: "forgotten"))
    }

    private func checkConflicts(_ store: ModuleDatabase) throws {
        XCTAssertFalse(try store.hasPendingModuleConflicts(moduleId: UserModulesFixture.extraNotes))
        let notes = try XCTUnwrap(store.firstPendingModuleConflicts(type: .notes, as: NoteConflict.self))
        XCTAssertEqual(notes.moduleId, LampSyncLocalDeletion.notesCollectionID)
        let note = try XCTUnwrap(notes.conflicts.first)
        XCTAssertEqual(note.verseId, UserModulesFixture.verse)
        XCTAssertEqual(note.localEntry.moduleId, notes.moduleId)
        XCTAssertEqual(note.cloudEntry.moduleId, notes.moduleId)
        XCTAssertEqual(note.localEntry.content, "In the beginning.[^1]\n![Map](media/map)")
        XCTAssertEqual(note.cloudEntry.content, "At the beginning.[^1]\n![Map](media/map)")
        XCTAssertEqual(note.localEntry.lastModified, note.cloudEntry.lastModified)
        let writings = try XCTUnwrap(store.firstPendingModuleConflicts(type: .devotional, as: DevotionalConflict.self))
        XCTAssertEqual(writings.moduleId, WritingCollection.id)
        let writing = try XCTUnwrap(writings.conflicts.first)
        XCTAssertTrue(LampExactID.same(writing.id, "Caf\u{e9}"))
        XCTAssertTrue(LampExactID.same(writing.localEntry.meta.title, "Caf\u{e9}"))
        XCTAssertEqual(writing.cloudEntry.meta.title, "Opening words")
        XCTAssertEqual(writing.localEntry.meta.lastModified, writing.cloudEntry.meta.lastModified)
    }

    private func checkSync(_ store: ModuleDatabase) throws {
        let source = UserModulesFixture.source
        let records = try store.libraryRecords(source: source)
        let empty = records.record("Notes/\(UserModulesFixture.extraNotes).lamp", in: source)
        XCTAssertEqual(empty, LampSyncFileRecords.Record())
        let quiz = records.record("Quizzes/review.lamp", in: source)
        XCTAssertEqual(quiz?.installedRevision, "q1")
        XCTAssertNil(quiz?.pendingRevision)
        let notes = records.record("Notes/notes.lamp", in: source)
        XCTAssertNil(notes?.installedRevision)
        XCTAssertEqual(notes?.pendingRevision, "n1")
        let writing = records.record("Writing/writing.lamp", in: source)
        XCTAssertEqual(writing?.installedRevision, "w1")
        XCTAssertEqual(writing?.pendingRevision, "w2")
        let deleted = try store.pendingManifestChanges(source: source).filter { $0.change == .delete }
        var expected = Set([LampExactID("Books/removed.lamp")])
        for (id, revision) in [("Caf\u{e9}", "d1"), ("Cafe\u{301}", "d2")] {
            let path = try LampWritingWorkspaceLayout.documentPath(writingID: id, name: "\u{301}outline.md")
            XCTAssertTrue(expected.insert(LampExactID(path)).inserted)
            XCTAssertEqual(try store.syncFileRecord(source: source, path: path)?.lastRevision, revision)
            XCTAssertEqual(deleted.first { LampExactID.same($0.path, path) }?.revision, revision)
        }
        XCTAssertEqual(Set(deleted.map { LampExactID($0.path) }), expected)
        let other = try store.syncFileRecord(source: UserModulesFixture.otherSource, path: "Quizzes/review.lamp")
        XCTAssertEqual(other?.lastRevision, "other-q")
        XCTAssertNil(records.record("Books/removed.lamp", in: source))
        XCTAssertEqual(try store.pendingManifestWrites(source: source).first?.replacing, "p1")
        XCTAssertEqual(try store.pendingModulePublications(type: .notes), [LampSyncLocalDeletion.notesCollectionID])
    }
}

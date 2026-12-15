import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Give the phone its usual table names without changing what core sees
/// in sqlite_master, or writing to the installed database.
enum TranslationViews {
    static func install(in db: Database, moduleID: String) throws {
        let tables = Set(try String.fetchAll(db, sql: """
            SELECT name FROM main.sqlite_master WHERE type IN ('table', 'view')
            """))
        // Match the landing: shared metadata wins even if compact tables coexist.
        let shared = tables.contains("translations")
        guard shared || (tables.contains("translation_meta") && tables.contains("verses")) else { return }

        // SQLite doesn't accept bound parameters in a view definition.
        guard !moduleID.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
        let literal = moduleID.replacingOccurrences(of: "'", with: "''", options: .literal)
        var prepared = false
        for shape in LampModuleCompiledSchema.tables(for: .translation) {
            let metadata = shape.table == "translation_meta"
            let view = metadata ? "translations" : "translation_\(shape.table)"
            let table = shared ? view : shape.table
            let present = tables.contains(table)
            var fields = shape.columns
            if metadata {
                fields += ["file_path", "file_hash", "last_synced", "is_bundled", "created_at", "updated_at"]
            } else {
                fields.append("translation_id")
                if shape.table == "books" { fields.append("book_number") }
            }
            let columns = Set(try Row.fetchAll(db, sql: "PRAGMA main.table_info(\(table))")
                .map { $0["name"] as String })
            if shared && columns.isSuperset(of: fields) { continue }

            // The landing numbered verses and headings in source order.
            // A view has no rowid of its own, so project the main table's.
            let numbered = shape.table == "verses" || shape.table == "headings"
            var rowID = "NULL"
            if present, numbered, !columns.contains("id"),
               try Bool.fetchOne(db, sql: """
                   SELECT wr = 0 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table'
                   """, arguments: [table]) == true {
                rowID = "rowid"
            }
            let projection = fields.map { column -> String in
                guard present else { return "NULL AS \(column)" }
                if !shared {
                    switch column {
                    case "translation_id": return "'\(literal)' AS translation_id"
                    case "file_path": return "'\(literal).lamp' AS file_path"
                    case "file_hash", "last_synced", "created_at", "updated_at": return "NULL AS \(column)"
                    case "is_bundled": return "0 AS is_bundled"
                    case "id" where table == "books": return "'\(literal):' || id AS id"
                    case "book_number": return "id AS book_number"
                    default: break
                    }
                }
                if columns.contains(column) { return column }
                if column == "id" { return "\(rowID) AS id" }
                if column == "is_bundled" { return "0 AS is_bundled" }
                return "NULL AS \(column)"
            }
            if !prepared {
                try db.execute(sql: "PRAGMA temp_store = MEMORY")
                prepared = true
            }
            let source = present ? "FROM main.\(table)" : "WHERE 0"
            try db.execute(sql: "CREATE TEMP VIEW \(view) AS SELECT \(projection.joined(separator: ", ")) \(source)")
        }
    }
}

/// Everything a synchronous reader can ask about the translation without
/// reading verse text. Published together with the file's listed identity.
struct TranslationSummary: Sendable {
    let module: TranslationModule
    let books: [TranslationBook]
    let chapterCounts: [Int: Int]
    let bookNames: [Int: String]
    let versification: LampVersification
    let tagSources: [LampTranslationSource]
    let refs: [Int32]

    static func read(in db: Database, moduleID: String) throws -> TranslationSummary {
        // Shared files may carry the exporting device's sync fields, or
        // omit them. Only the content columns belong to the translation.
        guard let module = try TranslationModule.fetchOne(db, sql: """
            SELECT id, name, abbreviation, description, language, language_name, text_direction,
                   translation_philosophy, year, publisher, copyright, copyright_year, license,
                   source_texts_json, features_json, versification, ? AS file_path, 0 AS is_bundled
            FROM translations WHERE id = ? COLLATE BINARY
            """, arguments: ["\(moduleID).lamp", moduleID]) else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        return try read(in: db, module: module)
    }

    static func read(in db: Database, module: TranslationModule) throws -> TranslationSummary {
        let moduleID = module.id
        let books = try db.tableExists("translation_books") || db.viewExists("translation_books")
            ? TranslationBook.fetchAll(db, sql: """
                SELECT * FROM translation_books WHERE translation_id = ? ORDER BY book_number
                """, arguments: [moduleID]) : []
        let hasVerses = try db.tableExists("translation_verses") || db.viewExists("translation_verses")
        var counts: [Int: Int] = [:]
        for book in books { counts[book.bookNumber] = book.chapterCount }
        if hasVerses && counts.isEmpty {
            counts = try TranslationRows.coverage(db, id: moduleID)
        }
        var refs: [Int32] = []
        if hasVerses {
            refs = try TranslationRows.refs(db, id: moduleID)
        }
        return try TranslationSummary(
            module: module, books: books, chapterCounts: counts.filter { $0.value > 0 },
            bookNames: LampTranslationCoverage.bookNames(in: db, translationID: moduleID),
            versification: LampVersification.declared(in: db, translationID: moduleID),
            tagSources: LampTranslationSource.parsed(module.sourceTextsJson),
            refs: refs
        )
    }
}

/// Before the claim the reader still needs the old store's actual rows,
/// including their sync fields. Publish them on the writer's queue at open
/// and after translation transactions, so resolving an alias on a frame
/// never queues a query. Background operations still query the store.
///
/// Until the translation claim, each open and each commit touching
/// translations, books or verses re-reads every user translation's refs
/// on the writer queue. This keeps the snapshot in step with the rows.
/// `LEGACY TRANSLATIONS … at=open` logs the cost; over 250 ms needs another
/// design. Its clock starts after `SearchIndexMaintenance.start()` has
/// opened `ModuleDatabase.shared`, so the store's own open isn't counted.
final class LegacyTranslationCatalog {
    private static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "LegacyTranslationCatalog")

    struct Snapshot {
        var modules: [LampExactID: TranslationModule] = [:]
        var summaries: [LampExactID: TranslationSummary] = [:]
        var unavailable: Set<LampExactID> = []
    }

    // A reset replaces the queue. Retire its snapshot, observer and any
    // scheduled retry together so an old queue can never publish over it.
    private final class Observation {
        let current = OSAllocatedUnfairLock(initialState: Snapshot?.none)
        #if DEBUG
        let publications = OSAllocatedUnfairLock(initialState: 0)
        #endif
        var token: AnyDatabaseCancellable?
    }

    private let active = OSAllocatedUnfairLock(initialState: Observation())
    var snapshot: Snapshot? { active.withLock { $0 }.current.withLock { $0 } }

    #if DEBUG
    var publicationCount: Int { active.withLock { $0 }.publications.withLock { $0 } }
    #endif

    typealias ScheduleRetry = @Sendable (@escaping @Sendable () -> Void) -> Void

    func observe(_ queue: DatabaseQueue, scheduleRetry: @escaping ScheduleRetry = {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60, execute: $0)
    }) {
        let observation = Observation()
        active.withLock { $0 = observation }
        start(observation, in: queue, scheduleRetry: scheduleRetry, retrying: false)
    }

    private func start(_ observation: Observation, in queue: DatabaseQueue,
                       scheduleRetry: @escaping ScheduleRetry, retrying: Bool) {
        // GRDB reports region setup errors synchronously on the writer.
        // Leave it before retrying, and never publish an unobserved read.
        var failed = false
        observation.token = DatabaseRegionObservation(
            tracking: TranslationModule.all(), TranslationBook.all(), TranslationVerse.all()
        ).start(in: queue, onError: { _ in
            failed = true
        }, onChange: { [weak observation] db in
            if let observation { Self.publish(db, to: observation, atOpen: false) }
        })
        if failed {
            scheduleRetry { [weak self, weak queue, weak observation] in
                guard let self, let queue, let observation else { return }
                start(observation, in: queue, scheduleRetry: scheduleRetry, retrying: true)
            }
            return
        }
        do { try queue.read { Self.publish($0, to: observation, atOpen: true) } }
        catch { observation.current.withLock { $0 = nil } }
        if retrying {
            DispatchQueue.main.async { [weak self, weak observation] in
                guard let self, let observation, active.withLock({ $0 === observation }), snapshot != nil else { return }
                NotificationCenter.default.post(name: .translationsDidChange, object: self)
            }
        }
    }

    private static func publish(_ db: Database, to observation: Observation, atOpen: Bool) {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let ids = try? String.fetchAll(db, sql: "SELECT id FROM translations") else {
            observation.current.withLock { $0 = nil }
            return
        }
        var next = Snapshot()
        for id in ids {
            let key = LampExactID(id)
            guard let module = try? TranslationRows.getTranslation(db, id: id) else {
                next.unavailable.insert(key)
                continue
            }
            next.modules[key] = module
            next.summaries[key] = try? TranslationSummary.read(in: db, module: module)
        }
        observation.current.withLock { [next] in $0 = next }
        #if DEBUG
        observation.publications.withLock { $0 += 1 }
        #endif
        let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let refs = next.summaries.values.reduce(0) { $0 + $1.refs.count }
        if atOpen {
            logger.notice("LEGACY TRANSLATIONS count=\(ids.count, privacy: .public) refs=\(refs, privacy: .public) ms=\(ms, privacy: .public) at=open")
        } else {
            logger.notice("LEGACY TRANSLATIONS count=\(ids.count, privacy: .public) refs=\(refs, privacy: .public) ms=\(ms, privacy: .public) at=commit")
        }
    }
}

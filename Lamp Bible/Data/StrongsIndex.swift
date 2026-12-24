//
//  StrongsIndex.swift
//  Lamp Bible
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// A database a translation's verses are read from.
protocol TranslationVerseSource {
    /// The app's own connection, for short reads.
    func read<T>(_ block: (Database) throws -> T) throws -> T
    /// A connection of the index's own, for reading a whole translation, so
    /// building and fingerprinting never hold the app's.
    func openIndexReader() throws -> DatabaseQueue
    /// What changes whenever this database's verses may have, beyond what
    /// their count and row IDs show.
    var verseStamp: String { get }
}

struct InstalledTranslationSource: TranslationVerseSource {
    let queue: DatabaseQueue
    let identity: LampFileIdentity
    let open: () throws -> DatabaseQueue

    var verseStamp: String {
        "installed:\(identity.device):\(identity.inode):\(identity.size):" +
        "\(identity.modifiedSeconds):\(identity.modifiedNanoseconds):\(identity.changedSeconds):\(identity.changedNanoseconds)"
    }

    func read<T>(_ block: (Database) throws -> T) throws -> T { try queue.read(block) }
    func openIndexReader() throws -> DatabaseQueue { try open() }
}

extension BundledModuleDatabase: TranslationVerseSource {
    var verseStamp: String { "bundled:\(contentStamp)" }

    func openIndexReader() throws -> DatabaseQueue {
        guard let databasePath else { throw BundledModuleDatabaseError.notAvailable }
        var config = Configuration()
        config.readonly = true
        return try DatabaseQueue(path: databasePath, configuration: config)
    }
}

extension ModuleDatabase: TranslationVerseSource {
    // A re-imported translation's verses are new rows, with new IDs.
    var verseStamp: String { "user" }

    func openIndexReader() throws -> DatabaseQueue {
        guard let storeURL else { throw PhoneLibrary.ReadError.unresolved }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(10)
        return try DatabaseQueue(path: storeURL.path, configuration: config)
    }
}

/// Which verses of each translation tag each Strong's key, and what an
/// analysis measures a key against, in core's `LampStrongsIndex`: a key's
/// verses are a lookup rather than a reading of every verse's tags (G25 in
/// the KJV was 5,793 verses read to find 109), and an analysis reads only the
/// verses holding its key.
///
/// Kept in a database of its own among the caches, since it can always be
/// built again: neither synced nor backed up. A translation is indexed in the
/// background, a book at a time, and again when core's fingerprint of its
/// tags no longer matches. Until then a lookup returns nil, and the caller
/// reads the verses as before.
final class StrongsIndex: @unchecked Sendable {
    static let shared = StrongsIndex(dbQueue: StrongsIndex.openCache())

    private let dbQueue: DatabaseQueue?
    private let lock = NSLock()
    private var building: Set<LampExactID> = []
    /// Core's fingerprint reads every verse, so each is kept for the launch,
    /// against a stamp that is quick to read and changes with a reinstall.
    private var fingerprints: [LampExactID: (stamp: String, fingerprint: String)] = [:]
    private let buildQueue = DispatchQueue(label: "com.lampbible.strongsIndex", qos: .utility)

    init(dbQueue: DatabaseQueue?) {
        self.dbQueue = dbQueue
    }

    private static func openCache() -> DatabaseQueue? {
        guard let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("StrongsIndex.sqlite") else { return nil }
        func open() throws -> DatabaseQueue {
            let queue = try DatabaseQueue(path: url.path)
            try prepareSchema(queue)
            return queue
        }
        if let queue = try? open() { return queue }
        // A cache that can't be opened is started again.
        try? FileManager.default.removeItem(at: url)
        return try? open()
    }

    static func inMemory() throws -> StrongsIndex {
        let queue = try DatabaseQueue()
        try prepareSchema(queue)
        return StrongsIndex(dbQueue: queue)
    }

    private static func prepareSchema(_ queue: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { _ in }
        // The phone's own index gives way to core's, which keeps what an
        // analysis needs too; what it held is built again.
        migrator.registerMigration("v2-core") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS indexed_translations")
            try db.execute(sql: "DROP TABLE IF EXISTS strongs_verses")
        }
        try migrator.migrate(queue)
        // Every open, so tables a newer core adds are there.
        try queue.write { try LampStrongsIndex.createTables(in: $0) }
    }

    // MARK: - Lookup

    /// The verses of `translationId` tagging `key`, in order, or nil while
    /// the translation has no index as it now stands, which is then started.
    func refs(
        translationId: String,
        key: String,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int? = nil,
        source: TranslationVerseSource
    ) -> [Int]? {
        current(translationId, source: source) { db in
            try LampStrongsIndex.references(of: key, translationID: translationId, bookRange: bookRange, limit: limit, in: db)
        }
    }

    /// How many verses of `translationId` tag `key`, or nil while it has no
    /// index as it now stands.
    func count(translationId: String, key: String, bookRange: ClosedRange<Int>? = nil, source: TranslationVerseSource) -> Int? {
        current(translationId, source: source) { db in
            try LampStrongsIndex.count(of: key, translationID: translationId, bookRange: bookRange, in: db)
        }
    }

    /// The analysis of `key` in range from the index, reading only the verses
    /// that hold it, by core's reader as the Mac's library reads it, or nil
    /// while the translation has no index as it now stands, which is then
    /// started.
    func analysis(
        key: String,
        translation: TranslationModule,
        bookRange: ClosedRange<Int>? = nil,
        includingVerseText: Bool,
        source: TranslationVerseSource
    ) throws -> LampStrongsAnalysis? {
        guard let dbQueue else { return nil }
        guard let digest = try? fingerprint(of: translation.id, source: source),
              let indexed = try? dbQueue.read({
                  try LampStrongsAnalysisReader.indexed(
                      key: key, translationID: translation.id, fingerprint: digest, bookRange: bookRange, in: $0
                  )
              }) else {
            build(translation.id, from: source)
            return nil
        }
        var analyzer = LampStrongsAnalyzer(
            key: key,
            translationID: translation.id,
            translationName: translation.name,
            translationAbbreviation: translation.abbreviation,
            language: translation.language,
            includingVerseText: includingVerseText,
            corpus: indexed.corpus
        )
        try source.read { db in
            try LampStrongsAnalysisReader.addVerses(
                indexed.references, to: &analyzer, from: Self.verses(of: translation.id), in: db
            )
        }
        return try analyzer.analysis { keys in
            try dbQueue.read {
                try LampStrongsIndex.verseCounts(of: keys, translationID: translation.id, bookRange: bookRange, in: $0)
            }
        }
    }

    /// Where a translation's verses are in the phone's databases: its rows of
    /// the `translation_verses` table both share.
    static func verses(of translationId: String) -> LampStrongsAnalysisReader.VerseSource {
        LampStrongsAnalysisReader.VerseSource(table: "translation_verses", translationID: translationId)
    }

    /// `body`'s answer from the index when it holds the translation as it
    /// now stands; otherwise nil, and the index is started.
    private func current<T>(_ translationId: String, source: TranslationVerseSource, _ body: (Database) throws -> T) -> T? {
        guard let dbQueue else { return nil }
        guard let digest = try? fingerprint(of: translationId, source: source),
              let answer = try? dbQueue.read({ db -> T? in
                  guard try LampStrongsIndex.isCurrent(translationID: translationId, fingerprint: digest, in: db) else {
                      return nil
                  }
                  return try body(db)
              }) else {
            build(translationId, from: source)
            return nil
        }
        return answer
    }

    /// Core's fingerprint of the translation's tags, kept while its quick
    /// stamp, its verse count and last row ID, stays the same.
    func fingerprint(of translationId: String, source: TranslationVerseSource) throws -> String {
        let stamp = try Self.stamp(of: translationId, in: source)
        lock.lock()
        let kept = fingerprints[LampExactID(translationId)]
        lock.unlock()
        if let kept, kept.stamp == stamp { return kept.fingerprint }
        let digest = try source.openIndexReader().read { db in
            try LampStrongsIndex.fingerprint(table: "translation_verses", translationID: translationId, in: db)
        }
        lock.lock()
        fingerprints[LampExactID(translationId)] = (stamp, digest)
        lock.unlock()
        return digest
    }

    /// Read from an index in a millisecond or two.
    static func stamp(of translationId: String, in source: TranslationVerseSource) throws -> String {
        // The installed file identity already covers every row. A view
        // has no portable rowid and a count would scan the entire file.
        if source is InstalledTranslationSource { return source.verseStamp }
        let row = try source.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT COUNT(*) AS verses, MAX(rowid) AS last FROM translation_verses WHERE translation_id = ?",
                arguments: [translationId]
            )
        }
        let verses: Int? = row?["verses"]
        let last: Int64? = row?["last"]
        return "\(source.verseStamp)|\(verses ?? 0)|\(last ?? 0)"
    }

    // MARK: - Building

    /// Indexes, in the background, every translation with Strong's tags that
    /// has no index as it now stands, the reader's first, so a search finds
    /// it ready, and drops obsolete IDs and translations that lost their tags.
    func prepare(readerTranslationId: String?) {
        buildQueue.async { [self] in
            guard let dbQueue else { return }
            // As installed, across the rename of the IDs ending in "s"; read
            // here, so the installed IDs are known before the main thread asks.
            guard let tagged = try? Self.translationsToIndex(
                in: .shared, readerTranslationId: readerTranslationId, cache: dbQueue
            ) else { return }
            for translation in tagged {
                guard let source = try? TranslationDatabase.shared.verseSource(for: translation.id),
                      let digest = try? fingerprint(of: translation.id, source: source),
                      (try? dbQueue.read({
                          try LampStrongsIndex.isCurrent(translationID: translation.id, fingerprint: digest, in: $0)
                      })) != true else { continue }
                build(translation.id, from: source)
            }
        }
    }

    /// The display list supplies work. Pruning requires proof for each ID.
    static func translationsToIndex(
        in database: TranslationDatabase, readerTranslationId: String?, cache: DatabaseQueue
    ) throws -> [TranslationModule] {
        let reader = readerTranslationId.map { LampExactID(database.reading($0)) }
        let tagged = try database.getAllTranslations().filter { $0.features?.strongs == true }
            .sorted { (LampExactID($0.id) == reader ? 0 : 1) < (LampExactID($1.id) == reader ? 0 : 1) }
        try? cache.write { db in
            let indexed = try String.fetchAll(db, sql: "SELECT DISTINCT translation_id FROM strongs_index_translations")
            for id in indexed {
                do {
                    if let module = try database.getTranslation(id: id),
                       LampExactID.same(module.id, id), module.features?.strongs == true { continue }
                } catch { continue }
                try LampStrongsIndex.remove(translationID: id, in: db)
            }
        }
        return tagged
    }

    /// Queues the translation's index to be built, unless it already is.
    func build(_ translationId: String, from source: TranslationVerseSource) {
        lock.lock()
        let started = building.insert(LampExactID(translationId)).inserted
        lock.unlock()
        guard started else { return }
        buildQueue.async { [self] in
            defer {
                lock.lock()
                building.remove(LampExactID(translationId))
                lock.unlock()
            }
            do {
                let started = Date()
                let count = try rebuild(translationId, from: source)
                print("[StrongsIndex] indexed \(translationId): \(count) verses in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            } catch {
                print("[StrongsIndex] couldn't index \(translationId): \(error)")
            }
        }
    }

    /// Builds the translation's index now, after any build already queued:
    /// one at a time, or two would add each chapter's tags twice.
    @discardableResult
    func buildAndWait(_ translationId: String, from source: TranslationVerseSource) throws -> Int {
        try buildQueue.sync { try rebuild(translationId, from: source) }
    }

    /// Builds the translation's index through core, a book per transaction,
    /// read on a connection of its own; marked whole only at the end, so an
    /// index half built is never read. Returns how many verses it read. Only
    /// ever on the build queue.
    private func rebuild(_ translationId: String, from source: TranslationVerseSource) throws -> Int {
        guard let dbQueue else { return 0 }
        let digest = try fingerprint(of: translationId, source: source)
        let reader = try source.openIndexReader()
        try dbQueue.write { try LampStrongsIndex.remove(translationID: translationId, in: $0) }
        let books = try reader.read { try Self.books(in: $0, translationId: translationId) }
        var count = 0
        for book in books {
            let verses = try reader.read { try Self.rows(in: $0, translationId: translationId, book: book) }
            try dbQueue.write { db in
                for verse in verses {
                    try LampStrongsIndex.add(reference: verse.ref, annotationsJSON: verse.json, translationID: translationId, in: db)
                }
            }
            count += verses.count
        }
        try dbQueue.write { try LampStrongsIndex.finish(translationID: translationId, fingerprint: digest, in: $0) }
        return count
    }

    static func books(in db: Database, translationId: String) throws -> [Int] {
        try Int.fetchAll(db, sql: """
            SELECT DISTINCT book FROM translation_verses WHERE translation_id = ? ORDER BY book
            """, arguments: [translationId])
    }

    static func rows(in db: Database, translationId: String, book: Int) throws -> [(ref: Int, json: String?)] {
        try Row.fetchAll(db, sql: """
            SELECT ref, annotations_json FROM translation_verses
            WHERE translation_id = ? AND book = ? AND annotations_json IS NOT NULL
            """, arguments: [translationId, book]
        ).map { row in
            (try row.translationValue(column: "ref"), try row.translationValue(String.self, column: "annotations_json"))
        }
    }
}

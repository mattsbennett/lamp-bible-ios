//
//  BundledModuleDatabase.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-11.
//

// The English fallback in versification(of:) is safe only because analysis
// takes its modules from the display list in the same operation.

import Foundation
import GRDB
import os
import LampCore
import LampModuleKit

/// Read-only access to bundled modules database (translations, future: commentaries, dictionaries)
/// This database is shipped with the app and cannot be modified by users.
/// Supports both uncompressed (.db) and zlib-compressed (.db.zlib) bundles.
/// Reading summaries once at open costs time linear in bundled verses.
/// There is no summary cache: on a phone this read is well inside the launch.
/// Add one if `BUNDLED SUMMARIES` logs 100 ms or more, or the launch waits
/// on it for 50 ms or more.
class BundledModuleDatabase {
    static let shared = BundledModuleDatabase()

    private var dbQueue: DatabaseQueue?
    private var isAvailable: Bool = false

    /// Whether the bundled database opened. Callers that cache what they read
    /// need this to tell "nothing there" from "could not look".
    var isReady: Bool { isAvailable }

    /// Immutable bundled registry — see `isTranslationBundled`.
    fileprivate private(set) var bundledTranslations: [TranslationModule]?
    fileprivate private(set) var summaries: [LampExactID: TranslationSummary] = [:]
    #if DEBUG
    private(set) var summaryReadCounts: [LampExactID: Int] = [:]
    #endif
    private(set) var englishBookNames: [Int: String] = [:]

    private init() {
        setupDatabase()
        // A partial translation can need an English fallback on the
        // reader's first frame. Load those names during the bundle open.
        for book in (try? getAllBooks()) ?? [] { englishBookNames[book.id] = book.name }
    }

    /// A bundle already unpacked, as a test supplies one.
    init(database: DatabaseQueue) {
        dbQueue = database
        isAvailable = true
        readTranslations()
    }

    private func readTranslations() {
        bundledTranslations = try? getAllTranslations()
        // The bundle opens on the bootstrap worker. Keep shape and
        // coverage lookups off SQLite even on the reader's first frame.
        summaries = Self.loadSummaries(bundledTranslations ?? []) { module in
            #if DEBUG
            self.summaryReadCounts[LampExactID(module.id), default: 0] += 1
            #endif
            return try self.read { try TranslationSummary.read(in: $0, module: module) }
        }
    }

    private func setupDatabase() {
        let dbPath: String

        // Check for compressed database first (.db.zlib), then uncompressed (.db)
        if let compressedPath = Bundle.main.path(forResource: "bundled_modules.db", ofType: "zlib") {
            // Decompress to Application Support if needed
            if let decompressedPath = decompressIfNeeded(compressedPath: compressedPath) {
                dbPath = decompressedPath
            } else {
                print("BundledModuleDatabase: Failed to decompress bundled_modules.db.zlib")
                return
            }
        } else if let uncompressedPath = Bundle.main.path(forResource: "bundled_modules", ofType: "db") {
            // Use uncompressed database directly from bundle
            dbPath = uncompressedPath
        } else {
            print("BundledModuleDatabase: No bundled_modules database found in bundle")
            return
        }

        let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let sourcePath = Bundle.main.path(forResource: "bundled_modules.db", ofType: "zlib") ?? dbPath
        let sourceSize = ((try? FileManager.default.attributesOfItem(atPath: sourcePath))?[.size] as? Int) ?? 0
        contentStamp = "\(appBuild):\(sourceSize)"

        var config = Configuration()
        config.readonly = true

        do {
            dbQueue = try DatabaseQueue(path: dbPath, configuration: config)
            databasePath = dbPath
            isAvailable = true
            let start = DispatchTime.now().uptimeNanoseconds
            readTranslations()
            let modules = bundledTranslations ?? []
            let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let refs = summaries.values.reduce(0) { $0 + $1.refs.count }
            let failed = modules.count - summaries.count
            Logger(subsystem: "com.neus.Lamp-Bible", category: "BundledModuleDatabase")
                .notice("BUNDLED SUMMARIES count=\(modules.count, privacy: .public) refs=\(refs, privacy: .public) failed=\(failed, privacy: .public) ms=\(ms, privacy: .public)")
            print("BundledModuleDatabase: Successfully opened bundled_modules.db")
            // List all tables for debugging
            let tables = try dbQueue!.read { db in
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
            }
            print("BundledModuleDatabase: Tables: \(tables.joined(separator: ", "))")
        } catch {
            print("BundledModuleDatabase: Failed to open database: \(error)")
        }
    }

    static func loadSummaries(
        _ modules: [TranslationModule],
        reportFailures: (Int) -> Void = { count in
            Logger(subsystem: "com.neus.Lamp-Bible", category: "BundledModuleDatabase")
                .error("Bundled translation summaries failed=\(count, privacy: .public)")
        },
        read: (TranslationModule) throws -> TranslationSummary
    ) -> [LampExactID: TranslationSummary] {
        var summaries: [LampExactID: TranslationSummary] = [:]
        var failures = 0
        for module in modules {
            do { summaries[LampExactID(module.id)] = try read(module) }
            catch { failures += 1 }
        }
        if failures > 0 { reportFailures(failures) }
        return summaries
    }

    /// Decompress the bundled database to Application Support if not already done
    /// Returns the path to the decompressed database, or nil on failure
    private func decompressIfNeeded(compressedPath: String) -> String? {
        let fileManager = FileManager.default

        // Get Application Support directory
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            print("BundledModuleDatabase: Could not find Application Support directory")
            return nil
        }

        // Create directory if needed
        try? fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let decompressedURL = appSupport.appendingPathComponent("bundled_modules.db")
        let decompressedPath = decompressedURL.path
        let versionMarkerURL = appSupport.appendingPathComponent("bundled_modules.version")

        // Marker combines the app build version with the compressed bundle's byte
        // size. Modification dates are unreliable (iOS rewrites the bundle path on
        // every install/update), and the build version alone misses content-only
        // changes — a rebuilt bundle with the same build number (e.g. local dev
        // rebuilds, or a data-only update) would otherwise reuse the stale copy.
        // Including the compressed size means any changed bundle is re-decompressed.
        let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let compressedSize = ((try? fileManager.attributesOfItem(atPath: compressedPath))?[.size] as? Int) ?? 0
        let currentVersion = "\(appBuild):\(compressedSize)"

        // Check if already decompressed and up-to-date
        if fileManager.fileExists(atPath: decompressedPath),
           let markerVersion = try? String(contentsOf: versionMarkerURL, encoding: .utf8),
           markerVersion == currentVersion {
            print("BundledModuleDatabase: Using existing decompressed database (build \(currentVersion))")
            return decompressedPath
        }

        // Remove outdated decompressed file
        try? fileManager.removeItem(atPath: decompressedPath)

        // Decompress
        print("BundledModuleDatabase: Decompressing bundled database (build \(currentVersion))...")
        do {
            // Mapped and unpacked straight to disk: the database is hundreds
            // of megabytes unpacked, and this runs at launch.
            let compressedData = try Data(
                contentsOf: URL(fileURLWithPath: compressedPath), options: .alwaysMapped
            )
            try LampZlib.decompress(compressedData, to: decompressedURL)
            try currentVersion.write(to: versionMarkerURL, atomically: true, encoding: .utf8)
            let decompressedSize = (try? fileManager.attributesOfItem(atPath: decompressedPath)[.size] as? Int) ?? 0
            print("BundledModuleDatabase: Decompressed \(compressedData.count) -> \(decompressedSize) bytes")
            return decompressedPath
        } catch {
            print("BundledModuleDatabase: Decompression failed: \(error)")
            return nil
        }
    }

    /// Check if bundled database is available
    var available: Bool { isAvailable }

    /// The app build and the bundled file's size: changes whenever the
    /// bundled modules may have, as the decompressed copy's marker does.
    private(set) var contentStamp = ""

    /// Where the database is, for a connection of the Strong's index's own.
    private(set) var databasePath: String?

    private var reverseLexiconMappingsCache: [String: [String]]?
    private let reverseLexiconMappingsLock = NSLock()

    private var lexiconsCache: [Lexicon]?
    private let lexiconsLock = NSLock()

    // MARK: - Database Access

    /// Nothing inside `block` may read this database again, `getBook` and
    /// the book-name cache included: the queue isn't reentrant, and GRDB
    /// traps. Look names up once the read has returned.
    func read<T>(_ block: (Database) throws -> T) throws -> T {
        guard let db = dbQueue else {
            throw BundledModuleDatabaseError.notAvailable
        }
        return try db.read(block)
    }

    // MARK: - Translation Queries

    /// Get all bundled translations
    func getAllTranslations() throws -> [TranslationModule] {
        guard isAvailable else { return [] }
        if let bundledTranslations { return bundledTranslations }
        return try read { db in
            try TranslationModule.fetchAll(db)
        }
    }

    /// Get a bundled translation by ID
    func getTranslation(id: String) throws -> TranslationModule? {
        guard isAvailable else { return nil }
        if let bundledTranslations { return bundledTranslations.first { LampExactID.same($0.id, id) } }
        return try read { db in
            try TranslationModule.fetchOne(db, key: id)
        }
    }

    /// Check if a translation is bundled.
    ///
    /// Every unified verse/chapter lookup calls this first, so the registry is
    /// cached. The bundled database is read-only, so it can never go stale.
    func isTranslationBundled(id: String) throws -> Bool {
        guard isAvailable else { return false }

        return try getAllTranslations().contains { LampExactID.same($0.id, id) }
    }

    /// Get bundled translations by language
    func getTranslationsByLanguage(_ language: String) throws -> [TranslationModule] {
        guard isAvailable else { return [] }
        return try read { db in
            try TranslationModule
                .filter(Column("language") == language)
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    // MARK: - Translation Book Queries

    /// Get books for a bundled translation
    func getTranslationBooks(translationId: String) throws -> [TranslationBook] {
        guard isAvailable else { return [] }
        return try read { db in
            try TranslationBook
                .filter(Column("translation_id") == translationId)
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    /// Get a specific book
    func getTranslationBook(translationId: String, bookNumber: Int) throws -> TranslationBook? {
        guard isAvailable else { return nil }
        return try read { db in
            try TranslationBook
                .filter(Column("translation_id") == translationId)
                .filter(Column("book_number") == bookNumber)
                .fetchOne(db)
        }
    }

    // MARK: - Verse Queries

    /// Get a single verse from bundled translation
    func getVerse(translationId: String, ref: Int) throws -> TranslationVerse? {
        guard isAvailable else { return nil }
        return try read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("ref") == ref)
                .fetchOne(db)
        }
    }

    /// Get verses from multiple bundled translations
    func getVerses(translationIds: [String], ref: Int) throws -> [String: TranslationVerse] {
        guard isAvailable else { return [:] }
        guard !translationIds.isEmpty else { return [:] }
        return try read { db in
            let verses = try TranslationVerse
                .filter(translationIds.contains(Column("translation_id")))
                .filter(Column("ref") == ref)
                .fetchAll(db)
            return Dictionary(uniqueKeysWithValues: verses.map { ($0.translationId, $0) })
        }
    }

    /// Get a full chapter from bundled translation
    func getChapter(translationId: String, book: Int, chapter: Int) throws -> ChapterContent {
        guard isAvailable else {
            return ChapterContent(verses: [], headings: [])
        }
        return try read { db in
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

    /// Get a range of verses from bundled translation
    func getVerseRange(translationId: String, startRef: Int, endRef: Int) throws -> [TranslationVerse] {
        guard isAvailable else { return [] }
        return try read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("ref") >= startRef)
                .filter(Column("ref") <= endRef)
                .order(Column("ref"))
                .fetchAll(db)
        }
    }

    /// Summary statistics for a verse range, without loading the full rows.
    ///
    /// `translation_verses` carries large per-verse JSON columns (`annotations_json`
    /// averages ~2 KB against ~120 bytes of actual text), so the full-row fetch is
    /// wildly wasteful when all the caller wants is a word count and verse tallies.
    func getVerseRangeStats(translationId: String, startRef: Int, endRef: Int) throws -> VerseRangeStats {
        guard isAvailable else { return .unresolved }
        return try read { db in
            try VerseRangeStats.fetch(db, translationId: translationId, startRef: startRef, endRef: endRef)
        }
    }

    /// Get headings for a chapter
    func getHeadingsForChapter(translationId: String, book: Int, chapter: Int) throws -> [TranslationHeading] {
        guard isAvailable else { return [] }
        return try read { db in
            try TranslationHeading
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("before_verse"))
                .fetchAll(db)
        }
    }

    /// Get multiple consecutive chapters for continuous scrolling
    /// - Parameters:
    ///   - translationId: Translation ID
    ///   - chapters: Array of (book, chapter) tuples to fetch
    /// - Returns: Array of ChapterContent in the same order as requested
    func getChapters(translationId: String, chapters: [(book: Int, chapter: Int)]) throws -> [ChapterContent] {
        guard isAvailable else { return [] }
        return try read { db in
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

    /// Get headings for a range of chapters (for multi-chapter view)
    func getHeadingsForChapterRange(translationId: String, chapters: [(book: Int, chapter: Int)]) throws -> [TranslationHeading] {
        guard isAvailable else { return [] }
        return try read { db in
            var allHeadings: [TranslationHeading] = []
            for (book, chapter) in chapters {
                let headings = try TranslationHeading
                    .filter(Column("translation_id") == translationId)
                    .filter(Column("book") == book)
                    .filter(Column("chapter") == chapter)
                    .order(Column("before_verse"))
                    .fetchAll(db)
                allHeadings.append(contentsOf: headings)
            }
            return allHeadings
        }
    }

    /// Get chapter count for a book
    func getChapterCount(translationId: String, book: Int) throws -> Int {
        guard isAvailable else { return 0 }
        return try read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT MAX(chapter) as max_chapter
                FROM translation_verses
                WHERE translation_id = ? AND book = ?
            """, arguments: [translationId, book])
            return row?["max_chapter"] ?? 0
        }
    }

    /// Get verse count for a chapter
    func getVerseCount(translationId: String, book: Int, chapter: Int) throws -> Int {
        guard isAvailable else { return 0 }
        return try read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .fetchCount(db)
        }
    }

    /// The numbers of a chapter's verses, in order. A translation can leave
    /// a verse out, so these are not always 1 through the count.
    /// The titles the translation keeps as verse rows: its verse-0 refs.
    func titleVerses(translationId: String) throws -> Set<Int> {
        guard isAvailable else { return [] }
        return try read { db in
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
        guard isAvailable else { return [] }
        return try read { db in
            try Int.fetchAll(db, TranslationVerse
                .select(Column("verse"))
                .filter(Column("translation_id") == translationId)
                .filter(Column("book") == book)
                .filter(Column("chapter") == chapter)
                .order(Column("verse")))
        }
    }

    /// Get total verse count for a translation
    func getTotalVerseCount(translationId: String) throws -> Int {
        guard isAvailable else { return 0 }
        return try read { db in
            try TranslationVerse
                .filter(Column("translation_id") == translationId)
                .fetchCount(db)
        }
    }

    /// Count the verses in a translation tagging a Strong's number
    func countStrongsOccurrences(
        translationId: String,
        strongsNum: String,
        bookRange: ClosedRange<Int>? = nil
    ) throws -> Int {
        guard isAvailable else { return 0 }
        return try read { db in
            try StrongsVerseQuery.count(in: db, translationId: translationId, key: strongsNum, bookRange: bookRange)
        }
    }

    /// Search verses by Strong's number
    func searchVersesByStrongs(
        translationId: String,
        strongsNum: String,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int = 50
    ) throws -> [TranslationSearchResult] {
        guard isAvailable else { return [] }
        return try read { db in
            try StrongsVerseQuery.verses(
                in: db, translationId: translationId, key: strongsNum, bookRange: bookRange, limit: limit
            )
        }
    }

    /// Get the last verse ref in a chapter
    func getLastVerseRef(translationId: String, book: Int, chapter: Int) throws -> Int {
        guard isAvailable else { return 0 }
        return try read { db in
            let ref = try Int.fetchOne(db, sql: """
                SELECT MAX(ref) FROM translation_verses
                WHERE translation_id = ? AND book = ? AND chapter = ?
            """, arguments: [translationId, book, chapter])
            return ref ?? 0
        }
    }

    // MARK: - FTS Search

    /// Search verses in bundled translations
    func searchVerses(
        query: String,
        translationIds: Set<String>? = nil,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int = 50
    ) throws -> [TranslationSearchResult] {
        guard isAvailable else { return [] }

        // Only the translations this database actually holds: the caller may
        // name installed ones too, and an unfiltered search here would answer
        // for translations it was not asked about.
        let availableTranslationIds = Set(try getAllTranslations().map(\.id))
        let searchableTranslationIds = translationIds.map {
            $0.intersection(availableTranslationIds)
        } ?? availableTranslationIds
        guard !searchableTranslationIds.isEmpty else { return [] }

        return try read { db in
            try TranslationVerseSearch.results(
                in: db,
                query: LampSearchQuery(query),
                translationIds: searchableTranslationIds,
                bookRange: bookRange,
                limit: limit
            )
        }
    }

    // MARK: - Lexicon (Dictionary) Queries

    func dictionary(id: LampExactID) -> Lexicon? {
        lexicons().first { LampExactID($0.moduleId) == id }
    }

    /// Get a dictionary entry by module and key
    func getDictionaryEntry(moduleId: String, key: String) throws -> DictionaryEntry? {
        guard isAvailable else { return nil }
        return try read { db in
            try DictionaryEntry
                .filter(Column("module_id") == moduleId)
                .filter(Column("key") == key)
                .fetchOne(db)
        }
    }

    /// An entry by its key in any case, as a lexicon's own reference names
    /// one: keys match without regard to case, the exact spelling first.
    func getDictionaryEntry(moduleId: String, matchingKey key: String) throws -> DictionaryEntry? {
        guard isAvailable else { return nil }
        return try read { db in
            try DictionaryEntry.matching(key: key, in: moduleId).fetchOne(db)
        }
    }

    /// Get a dictionary entry by exact key (any module matching keyType)
    func getDictionaryEntry(key: String, keyType: String) throws -> DictionaryEntry? {
        guard isAvailable else { return nil }
        return try read { db in
            // First find modules matching keyType
            let modules = try Module
                .filter(Column("type") == "dictionary")
                .filter(Column("key_type") == keyType)
                .fetchAll(db)

            for module in modules {
                if let entry = try DictionaryEntry
                    .filter(Column("module_id") == module.id)
                    .filter(Column("key") == key)
                    .fetchOne(db) {
                    return entry
                }
            }
            return nil
        }
    }

    /// Get all dictionary entries for a module
    func getDictionaryEntries(moduleId: String) throws -> [DictionaryEntry] {
        guard isAvailable else { return [] }
        return try read { db in
            try DictionaryEntry
                .filter(Column("module_id") == moduleId)
                .order(Column("key"))
                .fetchAll(db)
        }
    }

    /// Get dictionary entry count for a module
    func getDictionaryEntryCount(moduleId: String) throws -> Int {
        guard isAvailable else { return 0 }
        return try read { db in
            try DictionaryEntry
                .filter(Column("module_id") == moduleId)
                .fetchCount(db)
        }
    }

    /// Search dictionary entries
    /// Entries matching a query as every search reads one (`LampSearchQuery`):
    /// by key, lemma, transliteration and definitions, and by the words in
    /// the senses' JSON but never its field names, as core searches a
    /// dictionary module. The exact key, then the exact lemma, come first.
    /// An entry search found: its headword and its definitions as plain
    /// text, without the senses to decode.
    struct DictionaryHit {
        let key: String
        let lemma: String
        let transliteration: String?
        let text: String
        /// Its senses' glosses, which name it in a search's ranking.
        var glosses: [String] = []
    }

    func searchDictionaryEntries(
        query: String,
        moduleId: String? = nil,
        keyType: String? = nil,
        limit: Int = 50
    ) throws -> [DictionaryHit] {
        guard isAvailable else { return [] }
        let parsed = LampSearchQuery(query)
        guard !parsed.isEmpty else { return [] }
        return try read { db in
            var moduleIds: [String] = []
            if let moduleId {
                moduleIds = [moduleId]
            } else if let keyType {
                moduleIds = try Module
                    .filter(Column("type") == "dictionary")
                    .filter(Column("key_type") == keyType)
                    .fetchAll(db)
                    .map(\.id)
            }
            // As core searches the Mac's (`LampModuleSearch.dictionaryEntries`).
            return try LampModuleSearch.dictionaryEntries(
                in: db, dictionaries: moduleIds.isEmpty ? nil : moduleIds, query: parsed, limit: limit
            ).map { hit in
                DictionaryHit(
                    key: hit.key,
                    lemma: hit.lemma,
                    transliteration: hit.transliteration,
                    text: hit.searchText.flatMap { $0.isEmpty ? nil : $0 }
                        ?? DictionarySearchText.text(fromSensesJSON: hit.sensesJSON),
                    glosses: LampModuleSearch.glossNames(of: LampDictionarySense.everySense(fromJSON: hit.sensesJSON))
                )
            }
        }
    }

    /// Get all bundled modules
    func getAllModules(type: ModuleType? = nil) throws -> [Module] {
        guard isAvailable else { return [] }
        return try read { db in
            var request = Module.all()
            if let type = type {
                request = request.filter(Column("type") == type.rawValue)
            }
            return try request.fetchAll(db)
        }
    }

    /// Get a bundled module by ID
    func getModule(id: String) throws -> Module? {
        guard isAvailable else { return nil }
        return try read { db in
            try Module.fetchOne(db, key: id)
        }
    }

    // MARK: - Long-form Book Queries

    /// Whether this app bundle contains the optional long-form book tables.
    func hasBookModulesTable() -> Bool {
        guard isAvailable else { return false }
        return (try? read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM sqlite_master
                WHERE type = 'table' AND name = 'book_modules'
                """) ?? 0
        }) == 1
    }

    /// The genres books are grouped by, in the bundle's order; empty for a
    /// bundle built before books had genres.
    func bookGenres() -> [LampBookGenre] {
        guard isAvailable else { return [] }
        return (try? read { try LampBookGenre.catalog(in: $0) }) ?? []
    }

    func getBookModules() throws -> [BookModule] {
        guard hasBookModulesTable() else { return [] }
        return try read { db in
            try BookModule
                .order(Column("title").collating(.localizedCaseInsensitiveCompare))
                .fetchAll(db)
        }
    }

    func getBookModule(id: String) throws -> BookModule? {
        guard hasBookModulesTable() else { return nil }
        return try read { db in
            try BookModule.fetchOne(db, key: id)
        }
    }

    func getBookSectionTitle(id: String) throws -> String? {
        guard hasBookModulesTable() else { return nil }
        return try read { db in
            try String.fetchOne(db, sql: "SELECT title FROM book_sections WHERE id = ?", arguments: [id])
        }
    }

    /// Each section's row ID and declared ID, without its text.
    func getBookSectionKeys(moduleId: String) throws -> [BookSectionKey] {
        guard hasBookModulesTable() else { return [] }
        return try read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, section_id FROM book_sections WHERE module_id = ? ORDER BY rowid",
                arguments: [moduleId]
            ).map { BookSectionKey(id: $0["id"], sectionId: $0["section_id"]) }
        }
    }

    func getBookSections(moduleId: String) throws -> [BookSection] {
        guard hasBookModulesTable() else { return [] }
        return try read { db in
            try BookSection.fetchAll(
                db,
                sql: "SELECT * FROM book_sections WHERE module_id = ? ORDER BY rowid",
                arguments: [moduleId]
            )
        }
    }

    func getBookSection(id: String) throws -> BookSection? {
        guard hasBookModulesTable() else { return nil }
        return try read { db in
            try BookSection.fetchOne(db, key: id)
        }
    }

    // MARK: - Bundled Commentary Series Queries

    /// Check if the bundled database has the commentary_series table
    func hasCommentarySeriesTable() -> Bool {
        guard isAvailable else { return false }
        do {
            return try read { db in
                let count = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM sqlite_master
                    WHERE type='table' AND name='commentary_series'
                """) ?? 0
                return count > 0
            }
        } catch {
            return false
        }
    }

    /// Check if the bundled database has the modules table
    func hasModulesTable() -> Bool {
        guard isAvailable else { return false }
        do {
            return try read { db in
                let count = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM sqlite_master
                    WHERE type='table' AND name='modules'
                """) ?? 0
                return count > 0
            }
        } catch {
            return false
        }
    }

    /// Get all bundled commentary series from the commentary_series table
    func getAllBundledCommentarySeries() throws -> [CommentarySeries] {
        guard isAvailable, hasCommentarySeriesTable() else { return [] }
        return try read { db in
            try CommentarySeries
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Get a specific commentary series by ID
    func getBundledCommentarySeries(id: String) throws -> CommentarySeries? {
        guard isAvailable, hasCommentarySeriesTable() else { return nil }
        return try read { db in
            try CommentarySeries.fetchOne(db, key: id)
        }
    }

    /// Get all bundled commentary modules from the modules table
    func getAllBundledCommentaryModules() throws -> [Module] {
        guard isAvailable, hasModulesTable() else { return [] }
        return try read { db in
            try Module
                .filter(Column("type") == "commentary")
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    /// Get all bundled commentary books
    func getAllBundledCommentaryBooks() throws -> [CommentaryBook] {
        guard isAvailable else { return [] }
        return try read { db in
            try CommentaryBook
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    /// Get all bundled commentary books for a specific series
    func getBundledCommentaryBooks(forSeriesId seriesId: String) throws -> [CommentaryBook] {
        guard isAvailable, hasModulesTable() else { return [] }
        return try read { db in
            // Get all modules that belong to this series
            let moduleIds = try Row.fetchAll(db, sql: """
                SELECT id FROM modules WHERE series_id = ? AND type = 'commentary'
            """, arguments: [seriesId]).compactMap { $0["id"] as String? }

            guard !moduleIds.isEmpty else { return [] }

            // Get all books for these modules
            return try CommentaryBook
                .filter(moduleIds.contains(Column("module_id")))
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    /// Get all bundled commentary books for modules without a series_id (ungrouped)
    func getBundledCommentaryBooksWithoutSeries() throws -> [CommentaryBook] {
        guard isAvailable, hasModulesTable() else {
            // Fallback: if no modules table, return all books
            return try getAllBundledCommentaryBooks()
        }
        return try read { db in
            // Get all commentary modules without a series_id
            let moduleIds = try Row.fetchAll(db, sql: """
                SELECT id FROM modules WHERE (series_id IS NULL OR series_id = '') AND type = 'commentary'
            """).compactMap { $0["id"] as String? }

            if moduleIds.isEmpty { return [] }

            // Get all books for these modules
            return try CommentaryBook
                .filter(moduleIds.contains(Column("module_id")))
                .order(Column("book_number"))
                .fetchAll(db)
        }
    }

    /// Check if a commentary series has coverage for a specific book
    func bundledSeriesHasCoverageForBook(seriesId: String, bookNumber: Int) throws -> Bool {
        guard isAvailable, hasModulesTable() else { return false }
        return try read { db in
            // Get module IDs for this series
            let moduleIds = try Row.fetchAll(db, sql: """
                SELECT id FROM modules WHERE series_id = ? AND type = 'commentary'
            """, arguments: [seriesId]).compactMap { $0["id"] as String? }

            guard !moduleIds.isEmpty else { return false }

            return try CommentaryBook
                .filter(moduleIds.contains(Column("module_id")))
                .filter(Column("book_number") == bookNumber)
                .fetchCount(db) > 0
        }
    }

    /// Get commentary book for a series and book number
    func getBundledCommentaryBook(seriesId: String, bookNumber: Int) throws -> CommentaryBook? {
        guard isAvailable, hasModulesTable() else { return nil }
        return try read { db in
            // Get module IDs for this series
            let moduleIds = try Row.fetchAll(db, sql: """
                SELECT id FROM modules WHERE series_id = ? AND type = 'commentary'
            """, arguments: [seriesId]).compactMap { $0["id"] as String? }

            guard !moduleIds.isEmpty else { return nil }

            return try CommentaryBook
                .filter(moduleIds.contains(Column("module_id")))
                .filter(Column("book_number") == bookNumber)
                .fetchOne(db)
        }
    }

    /// Get all modules that belong to a specific series
    func getBundledModulesForSeries(seriesId: String) throws -> [Module] {
        guard isAvailable, hasModulesTable() else { return [] }
        return try read { db in
            try Module
                .filter(Column("series_id") == seriesId)
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    // MARK: - Legacy Bundled Commentary Queries (for backward compatibility)

    /// Get all bundled commentary series names
    /// First tries commentary_series table, falls back to distinct series_full from commentary_books
    func getBundledCommentarySeriesNames() throws -> [String] {
        guard isAvailable else { return [] }

        return try read { db in
            // Check if commentary_series table exists inline to avoid reentrancy
            let hasSeriesTable = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='commentary_series'") ?? 0 > 0

            if hasSeriesTable {
                let series = try CommentarySeries
                    .order(Column("name"))
                    .fetchAll(db)
                if !series.isEmpty {
                    return series.map { $0.name }
                }
            }

            // Fallback to series_full from commentary_books
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT series_full FROM commentary_books
                WHERE series_full IS NOT NULL AND series_full != ''
                ORDER BY series_full
            """)
            return rows.compactMap { $0["series_full"] as String? }
        }
    }

    /// The volume a series, by name, has for a book: by `commentary_series`
    /// and the series' modules where the bundle has them, else by
    /// `commentary_books.series_full`. Inside a read, which it opens none of:
    /// the queue isn't reentrant.
    static func commentaryBook(seriesFull: String, bookNumber: Int, in db: Database) throws -> CommentaryBook? {
        let hasSeriesTable = try db.tableExists("commentary_series")
        let hasModules = try db.tableExists("modules")

        if hasSeriesTable && hasModules,
           let series = try CommentarySeries.filter(Column("name") == seriesFull).fetchOne(db) {
            let moduleIds = try String.fetchAll(db, sql: """
                SELECT id FROM modules WHERE series_id = ? AND type = 'commentary'
            """, arguments: [series.id])
            if !moduleIds.isEmpty, let book = try CommentaryBook
                .filter(moduleIds.contains(Column("module_id")))
                .filter(Column("book_number") == bookNumber)
                .fetchOne(db) {
                return book
            }
        }

        return try CommentaryBook
            .filter(Column("series_full") == seriesFull)
            .filter(Column("book_number") == bookNumber)
            .fetchOne(db)
    }

    /// A module's volume for a book, inside a read, which it opens none of:
    /// the module compared by its bytes, as a link names it.
    static func commentaryBook(moduleID: String, bookNumber: Int, in db: Database) throws -> CommentaryBook? {
        // Bound, an id holding a NUL would end at it.
        guard !moduleID.utf8.contains(0) else { return nil }
        return try CommentaryBook.fetchOne(db, sql: """
            SELECT * FROM commentary_books WHERE module_id = ? COLLATE BINARY AND book_number = ?
            """, arguments: [moduleID, bookNumber])
    }

    private static func commentaryBook(
        seriesFull: String, bookNumber: Int, preferring moduleID: LampExactID?, in db: Database
    ) throws -> CommentaryBook? {
        if let moduleID, let book = try commentaryBook(moduleID: moduleID.string, bookNumber: bookNumber, in: db) {
            return book
        }
        return try commentaryBook(seriesFull: seriesFull, bookNumber: bookNumber, in: db)
    }

    /// The commentary panel's pages of a series, a chapter range or the
    /// page of no chapter, in one read; none if the series lacks the book.
    func commentaryPanelPages(seriesFull: String, bookNumber: Int, chapters: CommentaryPanelChapters,
                              moduleID: LampExactID? = nil) throws -> CommentaryPanelContent? {
        guard isAvailable else { return nil }
        return try read { db in
            guard let book = try Self.commentaryBook(seriesFull: seriesFull, bookNumber: bookNumber,
                                                     preferring: moduleID, in: db) else { return nil }
            return try CommentaryPanelPages.load(in: db, book: book, series: seriesFull, chapters: chapters)
        }
    }

    /// The commentary panel's pages of a series for a chapter range.
    func commentaryPanelPages(seriesFull: String, bookNumber: Int, chapters: ClosedRange<Int>) throws -> CommentaryPanelContent? {
        try commentaryPanelPages(seriesFull: seriesFull, bookNumber: bookNumber, chapters: .numbered(chapters))
    }

    /// What a front-matter place opens, in one read; nil where the bundle
    /// has no volume of its module for the book. The bundle holds no front
    /// matter, so a volume of it opens as having none.
    func commentaryFrontMatter(_ place: CommentaryFrontMatterPlace, fontSize: Double) throws -> CommentaryFrontMatterLoad? {
        guard isAvailable else { return nil }
        return try read { db in
            guard let book = try Self.commentaryBook(moduleID: place.moduleID, bookNumber: place.bookNumber, in: db) else { return nil }
            return try CommentaryFrontMatterPages.load(in: db, book: book, place: place, fontSize: fontSize)
        }
    }

    /// A series' front-matter sections for a book, in one read; nil if the
    /// series lacks the book.
    func commentaryFrontMatterContents(seriesFull: String, bookNumber: Int, moduleID: LampExactID? = nil) throws -> CommentaryFrontMatterContents? {
        guard isAvailable else { return nil }
        return try read { db in
            guard let book = try Self.commentaryBook(seriesFull: seriesFull, bookNumber: bookNumber,
                                                     preferring: moduleID, in: db) else { return nil }
            return try CommentaryFrontMatterPages.contents(in: db, book: book, series: seriesFull)
        }
    }

    // MARK: - Lexicon Mapping Queries

    /// Get target keys for a source key (e.g., Strong's -> BDB)
    func getLexiconMappings(sourceKey: String) throws -> [String] {
        guard isAvailable else { return [] }
        return try read { db in
            if let mapping = try LexiconMapping
                .filter(Column("source_key") == sourceKey)
                .fetchOne(db) {
                return mapping.targetKeys
            }
            return []
        }
    }

    /// Get source keys that map to a target key (reverse lookup)
    func getReverseLexiconMappings(targetKey: String) throws -> [String] {
        guard isAvailable else { return [] }
        return try reverseLexiconMappings()[targetKey] ?? []
    }

    /// Every target key's sources, in table order, read once: finding one
    /// meant a LIKE over the whole table, and a BDB search asks for each
    /// entry it shows. The database is read-only, so it never goes stale.
    private func reverseLexiconMappings() throws -> [String: [String]] {
        reverseLexiconMappingsLock.lock()
        defer { reverseLexiconMappingsLock.unlock() }
        if let cached = reverseLexiconMappingsCache { return cached }
        var mappings: [String: [String]] = [:]
        try read { db in
            let rows = try Row.fetchCursor(db, sql: "SELECT source_key, target_keys_json FROM lexicon_mappings ORDER BY id")
            while let row = try rows.next() {
                guard let source: String = row["source_key"],
                      let json: String = row["target_keys_json"],
                      let targets = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else { continue }
                for target in Set(targets) {
                    mappings[target, default: []].append(source)
                }
            }
        }
        reverseLexiconMappingsCache = mappings
        return mappings
    }

    /// Get lexicon mapping metadata
    func getLexiconMappingMeta(id: String) throws -> LexiconMappingMeta? {
        guard isAvailable else { return nil }
        return try read { db in
            try LexiconMappingMeta.fetchOne(db, key: id)
        }
    }

    // MARK: - Bundled Lexicons

    /// A dictionary the bundle carries, as the bundle's own lexicons table
    /// lists it, so one added to the bundle is offered with no change here.
    struct Lexicon: Hashable, Sendable {
        /// Its module ID in this database, which its entries are filed under.
        let moduleId: String
        let name: String
        let description: String?
        /// What its entries are keyed by: "strongs-greek", "strongs-hebrew",
        /// or a numbering of its own, as BDB's is.
        let keyType: String
        /// "greek" or "hebrew".
        let language: String
    }

    /// Every dictionary the bundle carries: the ones the app first shipped,
    /// in the order it always listed them, then any other by name. Read
    /// once, as the database is read-only and a lookup asks for them per word.
    func lexicons() -> [Lexicon] {
        guard isAvailable else { return [] }
        lexiconsLock.lock()
        defer { lexiconsLock.unlock() }
        if let cached = lexiconsCache { return cached }
        let rows = (try? read { db in
            try Row.fetchAll(db, sql: "SELECT id, name, description, key_type, language FROM lexicons ORDER BY name")
        }) ?? []
        let lexicons = rows.map { row in
            Lexicon(
                moduleId: row["id"], name: row["name"], description: row["description"],
                keyType: row["key_type"], language: (row["language"] as String).lowercased()
            )
        }
        let firstShipped = Lexicon.firstShipped.map(\.moduleId)
        let ordered = lexicons.enumerated().sorted { a, b in
            let rankA = firstShipped.firstIndex(of: a.element.moduleId) ?? firstShipped.count
            let rankB = firstShipped.firstIndex(of: b.element.moduleId) ?? firstShipped.count
            return rankA == rankB ? a.offset < b.offset : rankA < rankB
        }.map(\.element)
        lexiconsCache = ordered
        return ordered
    }

    // MARK: - Bible Metadata Queries

    /// Cached books loaded from JSON (fallback when not in database)
    private static var cachedBooks: [BibleBook]?
    private static var cachedGenres: [BibleGenre]?

    /// Get all Bible books (from database or JSON fallback)
    func getAllBooks() throws -> [BibleBook] {
        // Try database first
        if isAvailable {
            do {
                let books = try read { db in
                    try BibleBook.order(Column("id")).fetchAll(db)
                }
                if !books.isEmpty {
                    return books
                }
            } catch {
                // Table might not exist yet, fall through to JSON
            }
        }

        // Fall back to JSON file
        return Self.loadBooksFromJSON()
    }

    /// Get a Bible book by ID (1-66)
    func getBook(id: Int) throws -> BibleBook? {
        // Try database first
        if isAvailable {
            do {
                if let book = try read({ db in try BibleBook.fetchOne(db, key: id) }) {
                    return book
                }
            } catch {
                // Table might not exist, fall through to JSON
            }
        }

        // Fall back to JSON
        return Self.loadBooksFromJSON().first { $0.id == id }
    }

    /// Get books by testament (OT or NT)
    func getBooksByTestament(_ testament: String) throws -> [BibleBook] {
        let allBooks = try getAllBooks()
        return allBooks.filter { $0.testament == testament }
    }

    /// Get books by genre ID
    func getBooksByGenre(_ genreId: Int) throws -> [BibleBook] {
        let allBooks = try getAllBooks()
        return allBooks.filter { $0.genre == genreId }
    }

    /// Get book by OSIS ID (e.g., "Gen", "Matt")
    func getBookByOsisId(_ osisId: String) throws -> BibleBook? {
        let allBooks = try getAllBooks()
        return allBooks.first { $0.osisId.lowercased() == osisId.lowercased() }
    }

    /// Get all Bible genres
    func getAllGenres() throws -> [BibleGenre] {
        // Try database first
        if isAvailable {
            do {
                let genres = try read { db in
                    try BibleGenre.order(Column("id")).fetchAll(db)
                }
                if !genres.isEmpty {
                    return genres
                }
            } catch {
                // Table might not exist yet, fall through to JSON
            }
        }

        // Fall back to JSON file
        return Self.loadGenresFromJSON()
    }

    /// Get a genre by ID
    func getGenre(id: Int) throws -> BibleGenre? {
        // Try database first
        if isAvailable {
            do {
                if let genre = try read({ db in try BibleGenre.fetchOne(db, key: id) }) {
                    return genre
                }
            } catch {
                // Table might not exist, fall through to JSON
            }
        }

        // Fall back to JSON
        return Self.loadGenresFromJSON().first { $0.id == id }
    }

    /// Load books from bundled JSON file (cached)
    private static func loadBooksFromJSON() -> [BibleBook] {
        if let cached = cachedBooks {
            return cached
        }

        guard let url = Bundle.main.url(forResource: "books", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            print("BundledModuleDatabase: Could not load books.json")
            return []
        }

        // Custom decoding to handle JSON keys
        struct JSONBook: Decodable {
            let id: Int
            let genre: Int
            let name: String
            let osisId: String
            let osisParatextAbbreviation: String
            let testament: String
        }

        do {
            let jsonBooks = try JSONDecoder().decode([JSONBook].self, from: data)
            let books = jsonBooks.map { json in
                BibleBook(
                    id: json.id,
                    genre: json.genre,
                    name: json.name,
                    osisId: json.osisId,
                    osisParatextAbbreviation: json.osisParatextAbbreviation,
                    testament: json.testament
                )
            }
            cachedBooks = books
            return books
        } catch {
            print("BundledModuleDatabase: Failed to decode books.json: \(error)")
            return []
        }
    }

    /// Load genres from bundled JSON file (cached)
    private static func loadGenresFromJSON() -> [BibleGenre] {
        if let cached = cachedGenres {
            return cached
        }

        guard let url = Bundle.main.url(forResource: "genres", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            print("BundledModuleDatabase: Could not load genres.json")
            return []
        }

        do {
            let genres = try JSONDecoder().decode([BibleGenre].self, from: data)
            cachedGenres = genres
            return genres
        } catch {
            print("BundledModuleDatabase: Failed to decode genres.json: \(error)")
            return []
        }
    }
}

// MARK: - Errors

enum BundledModuleDatabaseError: Error {
    case notAvailable
    case queryFailed(String)
}

// MARK: - Unified Translation Access

extension LampOfferedModule {
    /// The offered module a saved translation ID means, under either of its IDs.
    static func named(_ id: String) -> LampOfferedModule? {
        all.first { $0.isHeld(among: [id]) }
    }
}

/// Provides unified access to both bundled and user translations
class TranslationDatabase {
    static let shared = TranslationDatabase()

    private let bundledDb: BundledModuleDatabase
    private let userDb: ModuleDatabase
    private let suppliedIndex: StrongsIndex?
    private var index: StrongsIndex { suppliedIndex ?? .shared }

    /// Each translation's books and their chapter counts, read once.
    private var coverage: [LampExactID: [Int: Int]] = [:]
    /// Bumped whenever coverage is forgotten, so a read that began before
    /// a translation changed isn't kept.
    private var coverageGeneration = 0
    private let coverageLock = NSLock()
    /// The installed translations' IDs, read once, forgotten with coverage.
    private var installed: [String]?
    /// Each translation's own book names, read once, forgotten with coverage.
    /// The reader names the chapters either side of it, and its title, on
    /// every redraw — every frame of the toolbars showing or going — so
    /// these must not be a query each.
    private var ownNames: [LampExactID: [Int: String]] = [:]

    init(userDb: ModuleDatabase = .shared, bundledDb: BundledModuleDatabase = .shared, index: StrongsIndex? = nil) {
        self.userDb = userDb
        self.bundledDb = bundledDb
        suppliedIndex = index
    }

    private enum Resolution {
        case bundled(TranslationModule)
        case readable(TranslationModule, TranslationSummary?)
        case unreadable(String)
        case absent
        case unknown
    }

    /// A failed lookup stops the walk. Only a proved absence lets a
    /// different spelling take the place of the exact stored ID.
    private func resolve(_ id: String, reads: TranslationReads) -> Resolution {
        for candidate in [id] + LampTranslationID.equivalents(of: id).filter({ !LampExactID.same($0, id) }) {
            let key = LampExactID(candidate)
            if let module = bundledDb.bundledTranslations?.first(where: { LampExactID.same($0.id, candidate) }) {
                return .bundled(module)
            }
            if let catalog = reads.catalog {
                switch catalog.entry(key) {
                case .readable(let row): return .readable(row.module, row)
                case .unreadable: return .unreadable(candidate)
                case .unknown: return .unknown
                case .absent: guard bundledDb.bundledTranslations != nil else { return .unknown }
                }
            } else if Thread.isMainThread {
                guard let legacy = reads.legacy, !legacy.unavailable.contains(key) else { return .unknown }
                if let row = legacy.modules[key] { return .readable(row, legacy.summaries[key]) }
                guard bundledDb.bundledTranslations != nil else { return .unknown }
            } else {
                do {
                    if let row = try reads.getTranslation(id: candidate) { return .readable(row, nil) }
                    guard bundledDb.bundledTranslations != nil else { return .unknown }
                } catch { return .unknown }
            }
        }
        return .absent
    }

    private enum Request { case identity, metadata, text }

    private struct Target {
        let id: String
        let module: TranslationModule?
        let summary: TranslationSummary?
        let bundled: Bool
        let source: () throws -> TranslationVerseSource
    }

    /// Resolve and read against one claim. Identity needs no summary.
    /// Text can still be read from a file whose summary failed.
    private func route<T>(
        _ id: String, reads: TranslationReads, request: Request = .metadata,
        absent: @autoclosure () throws -> T, _ body: (Target) throws -> T
    ) throws -> T {
        var result = resolve(id, reads: reads)
        if case .unknown = result, request == .text, !Thread.isMainThread,
           let catalog = reads.catalog, catalog.unavailable == nil {
            catalog.waitForFirstListing()
            result = resolve(id, reads: TranslationReads(store: userDb, claimed: true))
        }
        let target: Target
        switch result {
        case .unknown:
            throw PhoneLibrary.ReadError.unresolved
        case .absent:
            return try absent()
        case .bundled(let module):
            target = Target(id: module.id, module: module, summary: bundledDb.summaries[LampExactID(module.id)],
                            bundled: true, source: { [bundledDb] in bundledDb })
        case .readable(let module, let summary):
            target = Target(id: module.id, module: module, summary: summary, bundled: false,
                            source: { try reads.verseSource(for: module.id) })
        case .unreadable(let exact):
            guard request != .metadata else { throw PhoneLibrary.ReadError.unresolved }
            target = Target(id: exact, module: nil, summary: nil, bundled: false,
                            source: { try reads.verseSource(for: exact) })
        }
        if request == .text && reads.claimed && Thread.isMainThread {
            Logger(subsystem: "com.neus.Lamp-Bible", category: "TranslationDatabase")
                .error("TRANSLATION READ ON MAIN")
            assertionFailure("TRANSLATION READ ON MAIN")
            throw PhoneLibrary.ReadError.mainThread
        }
        do {
            return try body(target)
        } catch LampLibraryError.moduleNotFound {
            throw PhoneLibrary.ReadError.unresolved
        }
    }

    /// Bundled and installed summaries are immutable for this operation.
    /// Only the unclaimed store needs its original queries and caches.
    private func shape<T>(
        _ id: String, absent: T, summary: (TranslationSummary) -> T,
        legacy: (TranslationReads, String) throws -> T
    ) throws -> T {
        let reads = userDb.translations
        return try route(id, reads: reads, absent: absent) { target in
            if let row = target.summary { return summary(row) }
            guard !target.bundled && !reads.claimed && !Thread.isMainThread else { throw PhoneLibrary.ReadError.unresolved }
            return try legacy(reads, target.id)
        }
    }

    // MARK: - Coverage

    func coveredBooks(translationId: String) -> [Int] {
        chapterCounts(translationId: translationId).keys.sorted()
    }

    func holdsWholeBible(translationId: String) -> Bool {
        LampBibleShelf.Coverage(chapterCounts(translationId: translationId)) == .wholeBible
    }

    func covers(_ book: Int, translationId: String) -> Bool? {
        try? (counts(translationId)[book] != nil)
    }

    func chapterCounts(translationId: String) -> [Int: Int] {
        (try? counts(translationId)) ?? [:]
    }

    private func counts(_ id: String) throws -> [Int: Int] {
        try shape(id, absent: [:], summary: { $0.chapterCounts }) { _, id in
            try cached(id, in: \.coverage) { db in
                let listed = try LampTranslationCoverage.chapterCounts(in: db, translationID: id)
                let counts = listed.isEmpty ? try TranslationRows.coverage(db, id: id) : listed
                return counts.filter { $0.value > 0 }
            }
        }
    }

    private func cached<T>(_ id: String, in cache: ReferenceWritableKeyPath<TranslationDatabase, [LampExactID: T]>,
                           read: (Database) throws -> T) throws -> T {
        let key = LampExactID(id)
        let (known, generation) = coverageLock.withLock { (self[keyPath: cache][key], coverageGeneration) }
        if let known { return known }
        let value = try userDb.read(read)
        coverageLock.withLock {
            if generation == coverageGeneration { self[keyPath: cache][key] = value }
        }
        return value
    }

    /// Forget what each translation covers, when one is installed, replaced
    /// or removed.
    func forgetCoverage() {
        coverageLock.lock()
        coverage.removeAll()
        installed = nil
        ownNames.removeAll()
        coverageGeneration &+= 1
        coverageLock.unlock()
        // Read with a translation's rows: the commentary panel's reader
        // numbering is read again too.
        CommentaryReaderNumbering.forgetAll()
    }

    // MARK: - Renamed Translations

    /// The installed translations' IDs.
    func installedTranslationIDs() -> [String] {
        installedTranslationIDs(userDb.translations)
    }

    private func installedTranslationIDs(_ reads: TranslationReads) -> [String] {
        // A partial display list during recovery must never enter the cache.
        if reads.claimed || (Thread.isMainThread && reads.legacy == nil) {
            return (try? allTranslations(reads).map(\.id)) ?? []
        }
        coverageLock.lock()
        if let installed {
            coverageLock.unlock()
            return installed
        }
        let generation = coverageGeneration
        coverageLock.unlock()
        // A failed read answers nothing and keeps nothing, so the next asks
        // again rather than finding no translation installed.
        guard let ids = try? allTranslations(reads).map(\.id) else { return [] }
        coverageLock.lock()
        if generation == coverageGeneration { installed = ids }
        coverageLock.unlock()
        return ids
    }

    /// A nil identity proves absence. An unreadable file still owns its ID.
    func resolvedID(_ id: String) throws -> String? {
        try route(id, reads: userDb.translations, request: .identity, absent: nil) { $0.id }
    }

    func held(_ id: String) -> String {
        guard LampTranslationID.equivalents(of: id).count > 1 else { return id }
        return (try? resolvedID(id)) ?? id
    }

    /// Whether an offered module is here, hidden or not. One that can't be
    /// looked up yet counts as here, so it is never offered by mistake.
    func mayHold(_ module: LampOfferedModule) -> Bool {
        do { return try resolvedID(module.id) != nil } catch { return true }
    }

    /// Whether an offered module is certainly here, hidden or not.
    func holds(_ module: LampOfferedModule) -> Bool {
        ((try? resolvedID(module.id)) ?? nil) != nil
    }

    /// The translation to read for a saved choice: as installed, but the
    /// app's own default for an offered module nobody has downloaded. The
    /// saved choice is left as it is, so the module is read once it is here.
    func reading(_ id: String) -> String {
        guard let module = LampOfferedModule.named(id), !mayHold(module) else { return held(id) }
        return held(UserSettings().readerTranslationId)
    }

    func held(_ ids: [String]) -> [String] {
        let reads = userDb.translations
        var seen = Set<LampExactID>()
        return ids.compactMap { id in
            let match: String?
            do {
                match = try route(id, reads: reads, request: .identity, absent: nil) { $0.id }
            } catch { match = id }
            guard let match, seen.insert(LampExactID(match)).inserted else { return nil }
            return match
        }
    }

    func hiddenTranslationIDs(in hiddenString: String) -> Set<String> {
        Set(held(Array(LampModuleSelection.identifiers(in: hiddenString))))
    }

    // MARK: - Unified Translation Queries

    func getAllTranslations() throws -> [TranslationModule] {
        try allTranslations(userDb.translations)
    }

    private func allTranslations(_ reads: TranslationReads) throws -> [TranslationModule] {
        var translations: [TranslationModule] = []

        // Get bundled translations
        translations.append(contentsOf: bundledDb.bundledTranslations ?? [])

        // Get user translations
        translations.append(contentsOf: try reads.getAllTranslations())

        return translations.sorted {
            $0.name == $1.name ? LampExactID($0.id) < LampExactID($1.id) : $0.name < $1.name
        }
    }

    func getTranslation(id: String) throws -> TranslationModule? {
        try route(id, reads: userDb.translations, absent: nil) { $0.module }
    }

    func isTranslationBundled(id: String) throws -> Bool {
        try route(id, reads: userDb.translations, absent: false) { $0.bundled }
    }

    // MARK: - Unified Verse Queries

    func getVerse(translationId: String, ref: Int) throws -> TranslationVerse? {
        try route(translationId, reads: userDb.translations, request: .text, absent: nil) { target in
            try target.source().read { try TranslationRows.getVerse($0, translationId: target.id, ref: ref) }
        }
    }

    func getVerses(translationIds: [String], ref: Int) throws -> [String: TranslationVerse] {
        let reads = userDb.translations
        var result: [String: TranslationVerse] = [:]
        for id in translationIds {
            try route(id, reads: reads, request: .text, absent: ()) { target in
                result[target.id] = try target.source().read {
                    try TranslationRows.getVerse($0, translationId: target.id, ref: ref)
                }
            }
        }
        return result
    }

    func getChapter(translationId: String, book: Int, chapter: Int) throws -> ChapterContent {
        try route(translationId, reads: userDb.translations, request: .text,
                  absent: ChapterContent(verses: [], headings: [])) { target in
            try target.source().read {
                try TranslationRows.getChapter($0, translationId: target.id, book: book, chapter: chapter)
            }
        }
    }

    func getChapters(translationId: String, chapters: [(book: Int, chapter: Int)]) throws -> [ChapterContent] {
        try route(translationId, reads: userDb.translations, request: .text,
                  absent: chapters.map { _ in ChapterContent(verses: [], headings: []) }) { target in
            try target.source().read { db in
                try chapters.map {
                    try TranslationRows.getChapter(db, translationId: target.id, book: $0.book, chapter: $0.chapter)
                }
            }
        }
    }

    func getVerseRange(translationId: String, startRef: Int, endRef: Int) throws -> [TranslationVerse] {
        try route(translationId, reads: userDb.translations, request: .text, absent: []) { target in
            try target.source().read {
                try TranslationRows.getVerseRange($0, translationId: target.id, startRef: startRef, endRef: endRef)
            }
        }
    }

    func getVerseRangeStats(translationId: String, startRef: Int, endRef: Int) throws -> VerseRangeStats {
        try route(translationId, reads: userDb.translations, request: .text, absent: .unresolved) { target in
            try target.source().read {
                try VerseRangeStats.fetch($0, translationId: target.id, startRef: startRef, endRef: endRef)
            }
        }
    }

    // MARK: - Unified Search

    /// A display list omits unreadable files. Pair it with the omissions
    /// from the same publication, including files with no location.
    func translationsForSearch() throws -> (modules: [TranslationModule], unsearched: [String]) {
        let reads = try userDb.translations.forSearch()
        return (try allTranslations(reads), unreadableTranslations(reads))
    }

    func unreadableTranslations(_ snapshot: TranslationReads? = nil) -> [String] {
        guard let catalog = (snapshot ?? userDb.translations).catalog else { return [] }
        return catalog.unavailable?.sorted().map(\.string) ?? [TranslationSearchPage.library]
    }

    func searchAllTranslations(
        query: String,
        translationIds: Set<String>? = nil,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int = 50
    ) throws -> TranslationSearchPage {
        var reads = userDb.translations
        if reads.claimed && Thread.isMainThread { throw PhoneLibrary.ReadError.mainThread }
        // An exact bundled selection needs no personal listing. Even if
        // enumeration stalls, those verses are already searchable.
        if reads.claimed, reads.catalog?.unavailable == nil,
           translationIds?.allSatisfy({ id in
               bundledDb.bundledTranslations?.contains { LampExactID.same($0.id, id) } == true
           }) != true {
            reads = try reads.forSearch()
        }
        try Task.checkCancellation()
        var bundled = Set<String>(), user = Set<String>()
        var missed = Set<LampExactID>()
        for id in translationIds ?? [] {
            switch resolve(id, reads: reads) {
            case .bundled(let module): bundled.insert(module.id)
            case .readable(let module, _): user.insert(module.id)
            case .absent: continue
            case .unreadable(let exact): missed.insert(LampExactID(exact))
            case .unknown:
                guard reads.claimed else { throw PhoneLibrary.ReadError.unresolved }
                missed.insert(LampExactID(reads.catalog?.unavailable == nil ? TranslationSearchPage.library : id))
            }
        }
        var results: [TranslationSearchResult] = []
        if translationIds == nil || !bundled.isEmpty {
            results += try bundledDb.searchVerses(query: query, translationIds: translationIds == nil ? nil : bundled,
                                                  bookRange: bookRange, limit: limit)
        }
        if translationIds == nil || !user.isEmpty {
            if reads.claimed && reads.catalog?.unavailable == nil {
                missed.insert(LampExactID(TranslationSearchPage.library))
            } else {
                let page = try reads.searchVerses(query: query, translationIds: translationIds == nil ? nil : user,
                                                  bookRange: bookRange, limit: limit)
                results += page.results
                missed.formUnion(page.unsearched.map(LampExactID.init))
            }
        }
        try Task.checkCancellation()
        return TranslationSearchPage(results: Self.share(results, limit: limit), unsearched: missed.sorted().map(\.string))
    }

    /// A highlight set must see one version of its translation, even if
    /// sync replaces the file during the read.
    func getVerseTexts(translationId: String, refs: Set<Int>) throws -> [Int: String] {
        try route(translationId, reads: userDb.translations, request: .text, absent: [:]) { target in
            try target.source().read { db in
                var texts: [Int: String] = [:]
                // Stay below SQLite's parameter limit for a heavily marked Bible.
                let ordered = Array(refs)
                for start in stride(from: 0, to: ordered.count, by: 900) {
                    try Task.checkCancellation()
                    let chunk = ordered[start...].prefix(900)
                    let rows = try TranslationVerse.filter(Column("translation_id") == target.id)
                        .filter(chunk.contains(Column("ref"))).fetchAll(db)
                    for verse in rows { texts[verse.ref] = verse.text }
                }
                return texts
            }
        }
    }

    static func share(_ allResults: [TranslationSearchResult], limit: Int) -> [TranslationSearchResult] {
        // Each translation's best, the room shared between them as core
        // shares it on the Mac, rather than the best of all of them together:
        // ranks from one translation's verses don't weigh against another's.
        // What's left over goes in order of name, as the Mac lists them.
        let byTranslation = Dictionary(grouping: allResults) { LampExactID($0.translationId) }
        let order = byTranslation.keys.sorted { first, second in
            let names = (byTranslation[first]?.first?.translationName ?? first.string, byTranslation[second]?.first?.translationName ?? second.string)
            let order = names.0.localizedStandardCompare(names.1)
            return order == .orderedSame ? first < second : order == .orderedAscending
        }
        return LampModuleSearch.sharedEvenly(order.map { byTranslation[$0] ?? [] }, limit: limit)
    }

    // MARK: - Book metadata and navigation

    func getTranslationBooks(translationId: String) throws -> [TranslationBook] {
        try shape(translationId, absent: [], summary: { $0.books }) { reads, id in
            try reads.getTranslationBooks(translationId: id)
        }
    }

    func getTranslationBook(translationId: String, bookNumber: Int) throws -> TranslationBook? {
        try shape(translationId, absent: nil, summary: { row in row.books.first { $0.bookNumber == bookNumber } }) { reads, id in
            try reads.getTranslationBook(translationId: id, bookNumber: bookNumber)
        }
    }

    func getChapterCount(translationId: String, book: Int) throws -> Int {
        try shape(translationId, absent: 0, summary: { $0.lastChapter(book) }) { reads, id in
            try reads.getChapterCount(translationId: id, book: book)
        }
    }

    func getVerseCount(translationId: String, book: Int, chapter: Int) throws -> Int {
        try shape(translationId, absent: 0, summary: { $0.chapter(book, chapter).count }) { reads, id in
            try reads.getVerseCount(translationId: id, book: book, chapter: chapter)
        }
    }

    func getVerseNumbers(translationId: String, book: Int, chapter: Int) throws -> [Int] {
        try shape(translationId, absent: [], summary: { $0.chapter(book, chapter).map { Int($0 % 1000) } }) { reads, id in
            try reads.getVerseNumbers(translationId: id, book: book, chapter: chapter)
        }
    }

    func titleVerses(translationId: String) throws -> Set<Int> {
        try shape(translationId, absent: [], summary: { $0.titles }) { reads, id in
            try reads.titleVerses(translationId: id)
        }
    }

    func verseExists(translationId: String, ref: Int) throws -> Bool {
        try shape(translationId, absent: false, summary: { $0.contains(ref) }) { reads, id in
            try reads.verseExists(translationId: id, ref: ref)
        }
    }

    func getTotalVerseCount(translationId: String) throws -> Int {
        try shape(translationId, absent: 0, summary: { $0.refs.count }) { reads, id in
            try reads.getTotalVerseCount(translationId: id)
        }
    }

    func getLastVerseRef(translationId: String, book: Int, chapter: Int) throws -> Int {
        try shape(translationId, absent: 0, summary: { $0.chapter(book, chapter).last.map(Int.init) ?? 0 }) { reads, id in
            try reads.getLastVerseRef(translationId: id, book: book, chapter: chapter)
        }
    }

    /// A book's name as the translation itself gives it ("Génesis" in the
    /// RV1909), or `nil` when it gives none.
    ///
    /// Wherever a translation's passage is shown — the reader's title and
    /// headings, the book picker, history, Read Aloud — the book goes by this
    /// name. References across the app (notes, cross-references, search)
    /// stay in English, the interface's language.
    func ownBookName(_ book: Int, translationId: String?) -> String? {
        guard let translationId, !translationId.isEmpty else { return nil }
        return ownBookNames(translationId: translationId)[book]
    }

    /// The translation's own name for a book, else the English one.
    func bookName(_ book: Int, translationId: String?) -> String? {
        ownBookName(book, translationId: translationId) ?? bundledDb.englishBookNames[book]
    }

    func ownBookNames(translationId: String) -> [Int: String] {
        (try? shape(translationId, absent: [:], summary: { $0.bookNames }) { _, id in
            try cached(id, in: \.ownNames) { try LampTranslationCoverage.bookNames(in: $0, translationID: id) }
        }) ?? [:]
    }

    // MARK: - Strong's

    func analyzeStrongs(
        key: String,
        translationId: String,
        bookRange: ClosedRange<Int>? = nil,
        includingVerseText: Bool = true
    ) throws -> LampStrongsAnalysis? {
        try analyze(translationId, key, bookRange, includingVerseText, useIndex: true)
    }

    func analyzeStrongsByReadingEveryVerse(
        key: String,
        translationId: String,
        bookRange: ClosedRange<Int>? = nil,
        includingVerseText: Bool = true
    ) throws -> LampStrongsAnalysis? {
        try analyze(translationId, key, bookRange, includingVerseText, useIndex: false)
    }

    private func analyze(_ id: String, _ key: String, _ range: ClosedRange<Int>?,
                         _ text: Bool, useIndex: Bool) throws -> LampStrongsAnalysis? {
        try route(id, reads: userDb.translations, request: .text, absent: nil) { target in
            let source = try target.source()
            guard let module = try target.module ?? source.read({ try TranslationRows.getTranslation($0, id: target.id) })
            else { throw PhoneLibrary.ReadError.unresolved }
            if useIndex, let analysis = try index.analysis(
                key: key, translation: module, bookRange: range, includingVerseText: text, source: source
            ) { return analysis }
            var analyzer = LampStrongsAnalyzer(
                key: key, translationID: module.id, translationName: module.name,
                translationAbbreviation: module.abbreviation, language: module.language, includingVerseText: text
            )
            try source.read { db in
                try LampStrongsAnalysisReader.addEveryVerse(
                    to: &analyzer, bookRange: range, from: StrongsIndex.verses(of: target.id), in: db
                )
            }
            return analyzer.analysis()
        }
    }

    func verseSource(for translationId: String) throws -> TranslationVerseSource {
        let reads = userDb.translations
        func missing() throws -> TranslationVerseSource {
            guard !reads.claimed else { throw LampLibraryError.moduleNotFound(translationId) }
            return userDb
        }
        return try route(translationId, reads: reads, request: .text, absent: missing()) { try $0.source() }
    }

    func countStrongsOccurrences(
        translationId: String,
        strongsNum: String,
        bookRange: ClosedRange<Int>? = nil
    ) throws -> Int {
        try route(translationId, reads: userDb.translations, request: .text, absent: 0) { target in
            let source = try target.source()
            if let count = index.count(translationId: target.id, key: strongsNum, bookRange: bookRange, source: source) {
                return count
            }
            return try source.read {
                try StrongsVerseQuery.count(in: $0, translationId: target.id, key: strongsNum, bookRange: bookRange)
            }
        }
    }

    func searchVersesByStrongs(
        translationId: String,
        strongsNum: String,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int = 50
    ) throws -> [TranslationSearchResult] {
        try route(translationId, reads: userDb.translations, request: .text, absent: []) { target in
            let source = try target.source()
            if let refs = index.refs(translationId: target.id, key: strongsNum, bookRange: bookRange,
                                     limit: limit, source: source) {
                return try source.read {
                    try StrongsVerseQuery.verses(in: $0, translationId: target.id, key: strongsNum, refs: refs)
                }
            }
            return try source.read {
                try StrongsVerseQuery.verses(in: $0, translationId: target.id, key: strongsNum,
                                             bookRange: bookRange, limit: limit)
            }
        }
    }

    func strongsReferences(
        translationId: String,
        key: String,
        bookRange: ClosedRange<Int>? = nil,
        limit: Int? = nil
    ) throws -> [Int] {
        try route(translationId, reads: userDb.translations, request: .text, absent: []) { target in
            let source = try target.source()
            if let refs = index.refs(translationId: target.id, key: key, bookRange: bookRange,
                                     limit: limit, source: source) { return refs }
            return try source.read {
                try StrongsVerseQuery.verses(in: $0, translationId: target.id, key: key,
                                             bookRange: bookRange, limit: limit ?? 100_000).map(\.ref)
            }
        }
    }

    func versification(of translation: TranslationModule) -> LampVersification {
        (try? shape(translation.id, absent: LampVersification.standard(.english), summary: { $0.versification }) {
            reads, id in
            try reads.store.read { try LampVersification.declared(in: $0, translationID: id) }
        }) ?? .standard(.english)
    }

    func tagSources(of translationId: String) -> [LampTranslationSource] {
        (try? shape(translationId, absent: [], summary: { $0.tagSources }) { reads, id in
            try reads.store.read { try LampTranslationSource.declared(in: $0, translationID: id) }
        }) ?? []
    }

    func getHeadingsForChapter(translationId: String, book: Int, chapter: Int) throws -> [TranslationHeading] {
        try route(translationId, reads: userDb.translations, request: .text, absent: []) { target in
            try target.source().read {
                try TranslationRows.getHeadingsForChapter($0, translationId: target.id, book: book, chapter: chapter)
            }
        }
    }
}

extension TranslationVerseSource {
    func versification(of translation: TranslationModule) throws -> LampVersification {
        try read { try LampVersification.declared(in: $0, translationID: translation.id) }
    }
}

/// The verses a Strong's key tags, in either database: core's prefilter by
/// the key's letters and number, then each candidate's tags read with the
/// scanner the analysis uses. A key inside a comma-joined tag ("H996,H914")
/// is found, so a key's count, its verse list and its analysis agree.
enum StrongsVerseQuery {
    static func count(
        in db: Database,
        translationId: String,
        key: String,
        bookRange: ClosedRange<Int>? = nil
    ) throws -> Int {
        let prefilter = LampStrongsSearch.sqlPrefilter(for: key, column: "annotations_json")
        var arguments = StatementArguments([translationId] + prefilter.arguments)
        var books = ""
        if let bookRange {
            books = " AND book BETWEEN ? AND ?"
            arguments += [bookRange.lowerBound, bookRange.upperBound]
        }
        let rows = try Row.fetchCursor(db, sql: """
            SELECT annotations_json FROM translation_verses
            WHERE translation_id = ? AND \(prefilter.condition)\(books)
            """, arguments: arguments)
        var count = 0
        while let row = try rows.next() {
            if try LampStrongsSearch.holdsKey(row.translationValue(String.self, column: "annotations_json"), key: key) { count += 1 }
        }
        return count
    }

    static func verses(
        in db: Database,
        translationId: String,
        key: String,
        bookRange: ClosedRange<Int>?,
        limit: Int
    ) throws -> [TranslationSearchResult] {
        let prefilter = LampStrongsSearch.sqlPrefilter(for: key, column: "v.annotations_json")
        var conditions = ["v.translation_id = ?", prefilter.condition]
        var arguments: [DatabaseValueConvertible] = [translationId] + prefilter.arguments
        if let range = bookRange {
            conditions.append("v.book BETWEEN ? AND ?")
            arguments.append(range.lowerBound)
            arguments.append(range.upperBound)
        }
        let rows = try Row.fetchCursor(db, sql: """
            SELECT v.translation_id, t.name AS translation_name, t.abbreviation AS translation_abbrev,
                   v.ref, v.book, v.chapter, v.verse, v.text, v.annotations_json
            FROM translation_verses v
            JOIN translations t ON v.translation_id = t.id
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY v.ref
            """, arguments: StatementArguments(arguments))
        var results: [TranslationSearchResult] = []
        while results.count < limit, let row = try rows.next() {
            let annotationsJson = try row.translationValue(String?.self, column: "annotations_json")
            guard LampStrongsSearch.holdsKey(annotationsJson, key: key) else { continue }
            results.append(try result(from: row, key: key))
        }
        return results
    }

    /// The verses at `refs`, which the Strong's index found tagging `key`,
    /// in order.
    static func verses(in db: Database, translationId: String, key: String, refs: [Int]) throws -> [TranslationSearchResult] {
        var results: [TranslationSearchResult] = []
        var start = 0
        while start < refs.count {
            let chunk = refs[start..<min(start + 500, refs.count)]
            start += chunk.count
            results += try Row.fetchAll(db, sql: """
                SELECT v.translation_id, t.name AS translation_name, t.abbreviation AS translation_abbrev,
                       v.ref, v.book, v.chapter, v.verse, v.text, v.annotations_json
                FROM translation_verses v
                JOIN translations t ON v.translation_id = t.id
                WHERE v.translation_id = ? AND v.ref IN (\(chunk.map { _ in "?" }.joined(separator: ", ")))
                ORDER BY v.ref
                """, arguments: StatementArguments([translationId] + Array(chunk))
            ).map { try result(from: $0, key: key) }
        }
        return results
    }

    private static func result(from row: Row, key: String) throws -> TranslationSearchResult {
        let annotationsJson = try row.translationValue(String?.self, column: "annotations_json")
        let text: String = try row.translationValue(column: "text")
        let id: String = try row.translationValue(column: "translation_id")
        let ref: Int = try row.translationValue(column: "ref")
        return try TranslationSearchResult(
            id: "\(id):\(ref)",
            translationId: id,
            translationName: row.translationValue(column: "translation_name"),
            translationAbbrev: row.translationValue(column: "translation_abbrev"),
            ref: ref,
            book: row.translationValue(column: "book"),
            chapter: row.translationValue(column: "chapter"),
            verse: row.translationValue(column: "verse"),
            snippet: LampStrongsSearch.markedText(text, annotationsJSON: annotationsJson, key: key),
            rank: 1.0,
            rawText: annotationsJson
        )
    }
}

extension BundledModuleDatabase.Lexicon {
    /// The remaining original lexicons, by the keys saved lexicon orders,
    /// hidden lists and search filters still name them by, and the short
    /// names it has always shown. Any other goes by its module ID and the
    /// name the bundle gives it.
    static let firstShipped: [(moduleId: String, key: String, searchId: String, name: String)] = [
        ("strongs_greek", "strongs", "strongs-greek", "Strong's Greek"),
        ("strongs_hebrew", "strongs", "strongs-hebrew", "Strong's Hebrew"),
        ("bdb", "bdb", "bdb", "Brown-Driver-Briggs"),
    ]

    private var shipped: (moduleId: String, key: String, searchId: String, name: String)? {
        Self.firstShipped.first { $0.moduleId == moduleId }
    }

    var dictionaryReader: LampDictionaryReader.Module {
        .init(id: moduleId, name: name, isHeadword: isHeadword)
    }

    var shelfName: String {
        switch moduleId {
        case "bdb": "BDB"
        case "tbesg": "TBESG"
        default: shortName
        }
    }

    /// The key an entry, a lexicon order and a hidden list name it by.
    var lexiconKey: String { Self.lexiconKey(forModuleId: moduleId) }

    /// The key a lexicon order names the bundled lexicon `moduleId` by.
    static func lexiconKey(forModuleId moduleId: String) -> String {
        firstShipped.first { $0.moduleId == moduleId }?.key ?? moduleId
    }

    /// The ID a search filter and its results name it by.
    var searchId: String { shipped?.searchId ?? moduleId }

    /// What a page of the sheet and the settings call it.
    var shortName: String { shipped?.name ?? name }

    /// Whether its entries are keyed by Strong's numbers in its language;
    /// one that isn't, as BDB, is reached through the bundle's mappings.
    var isKeyedByStrongs: Bool { keyType == "strongs-\(language)" }

    /// Whether it is a Bible dictionary, whose entries open as articles and
    /// give way to an installed copy.
    var isHeadword: Bool { LampDictionaryKeyType.isHeadword(keyType) }

    /// Whether `key` is asked of it (`DictionaryKeyRule`).
    func answers(_ key: String) -> Bool { DictionaryKeyRule.answers(key, keyType: keyType) }

    /// The language a Strong's number is in: "greek" for G, "hebrew" for H.
    static func language(ofStrongs key: String) -> String? {
        key.hasPrefix("G") ? "greek" : key.hasPrefix("H") ? "hebrew" : nil
    }
}

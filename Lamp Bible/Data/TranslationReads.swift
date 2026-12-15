import Foundation
import GRDB
import LampCore
import LampModuleKit

extension Row {
    /// Row subscripts trap on a missing or malformed required value.
    func translationValue<T: DatabaseValueConvertible>(_ type: T.Type = T.self, column: String) throws -> T {
        guard let value = optionalTranslationValue(type, column: column) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    func optionalTranslationValue<T: DatabaseValueConvertible>(_ type: T.Type = T.self, column: String) -> T? {
        (self[column] as DatabaseValue?).flatMap(T.fromDatabaseValue)
    }
}

extension ModuleDatabase {
    var translations: TranslationReads { TranslationReads(store: self, claimed: isClaimed(.translation)) }
}

struct TranslationSearchPage {
    static let library = "the library"
    var results: [TranslationSearchResult] = []
    var unsearched: [String] = []
}

/// Carry the claim and the published catalog together for one operation.
/// Before the flip even a fully staged library is invisible.
struct TranslationReads {
    let store: ModuleDatabase
    let claimed: Bool
    let catalog: PhoneLibrary.TranslationCatalog?
    let legacy: LegacyTranslationCatalog.Snapshot?

    init(store: ModuleDatabase, claimed: Bool) {
        self.store = store
        self.claimed = claimed
        catalog = claimed ? store.phone.translationCatalog() : nil
        legacy = !claimed && Thread.isMainThread ? store.legacyTranslations.snapshot : nil
    }

    private func summary(_ id: String) throws -> TranslationSummary? {
        guard let catalog else { return nil }
        switch catalog.entry(LampExactID(id)) {
        case .readable(let row): return row
        case .absent: return nil
        case .unknown, .unreadable: throw PhoneLibrary.ReadError.unresolved
        }
    }

    private func read<T>(_ id: String, missing: T, _ body: (Database) throws -> T) throws -> T {
        guard !id.utf8.contains(0) else { return missing }
        guard claimed else { return try store.read(body) }
        return try store.phone.read(moduleID: id, kind: .translation, body)
    }

    func verseSource(for id: String) throws -> TranslationVerseSource {
        if claimed { return try store.phone.translationSource(id) }
        return store
    }

    func getTranslation(id: String) throws -> TranslationModule? {
        if claimed { return try summary(id)?.module }
        guard !id.utf8.contains(0) else { return nil }
        return try store.read { try TranslationRows.getTranslation($0, id: id) }
    }

    func getAllTranslations() throws -> [TranslationModule] {
        if let catalog {
            return catalog.rows.values.map(\.module).sorted {
                $0.name == $1.name ? LampExactID($0.id) < LampExactID($1.id) : $0.name < $1.name
            }
        }
        if Thread.isMainThread {
            guard let legacy else { return [] }
            return legacy.modules.values.filter { !$0.isBundled }.sorted { $0.name < $1.name }
        }
        return try store.read { try TranslationRows.getAllTranslations($0, bundledOnly: false) }
    }

    func getTranslationsByLanguage(_ language: String) throws -> [TranslationModule] {
        if claimed { return try getAllTranslations().filter { LampExactID.same($0.language, language) } }
        return try store.read { try TranslationRows.getTranslationsByLanguage($0, language: language) }
    }

    func getVerses(translationIds: [String], ref: Int) throws -> [String: TranslationVerse] {
        let ids = translationIds.filter { !$0.utf8.contains(0) }
        guard claimed else {
            return try store.read { try TranslationRows.getVerses($0, translationIds: ids, ref: ref) }
        }
        var result: [String: TranslationVerse] = [:]
        for id in ids {
            if let verse = try getVerse(translationId: id, ref: ref) { result[id] = verse }
        }
        return result
    }

    func getChapters(translationId: String, chapters: [(book: Int, chapter: Int)]) throws -> [ChapterContent] {
        try read(translationId, missing: chapters.map { _ in ChapterContent(verses: [], headings: []) }) { db in
            try chapters.map { book, chapter in
                try TranslationRows.getChapter(db, translationId: translationId, book: book, chapter: chapter)
            }
        }
    }

    func getVerseRangeStats(translationId: String, startRef: Int, endRef: Int) throws -> VerseRangeStats {
        return try read(translationId, missing: .unresolved) { db in
            let stats = try VerseRangeStats.fetch(db, translationId: translationId, startRef: startRef, endRef: endRef)
            if !claimed && stats.verseCount == 0 {
                return try TranslationRows.getTranslation(db, id: translationId) == nil ? .unresolved : stats
            }
            return stats
        }
    }

    /// Search may join the first enumeration once. Keep its answer for
    /// resolution, enumeration and the reads that follow.
    func forSearch() throws -> TranslationReads {
        try Task.checkCancellation()
        guard let catalog else { return self }
        guard !Thread.isMainThread else { throw PhoneLibrary.ReadError.mainThread }
        guard catalog.unavailable == nil else { return self }
        catalog.waitForFirstListing()
        try Task.checkCancellation()
        return TranslationReads(store: store, claimed: true)
    }

    func searchVerses(
        query: String, translationIds: Set<String>?, bookRange: ClosedRange<Int>?, limit: Int
    ) throws -> TranslationSearchPage {
        let reads = try forSearch()
        let query = LampSearchQuery(query)
        guard let catalog = reads.catalog else {
            let results = try store.read {
                try TranslationVerseSearch.results(in: $0, query: query, translationIds: translationIds,
                                                   bookRange: bookRange, limit: limit)
            }
            try Task.checkCancellation()
            return TranslationSearchPage(results: results)
        }
        guard let unavailable = catalog.unavailable else {
            return TranslationSearchPage(unsearched: [TranslationSearchPage.library])
        }
        // A failed stat leaves no location, but the ID still belongs to the sweep.
        let ids = translationIds.map { $0.map(LampExactID.init) }
            ?? Array(Set(catalog.rows.keys).union(unavailable))
        var page = TranslationSearchPage()
        for id in ids.sorted() {
            try Task.checkCancellation()
            switch catalog.entry(id) {
            case .absent: continue
            case .unknown, .unreadable:
                page.unsearched.append(id.string)
                continue
            case .readable: break
            }
            // A file may disappear after publication. Catch only opening
            // the source, so a query or decoding error still escapes.
            let source: TranslationVerseSource
            do {
                source = try reads.verseSource(for: id.string)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || error as? PhoneLibrary.ReadError == .mainThread { throw error }
                page.unsearched.append(id.string)
                continue
            }
            page.results += try source.read {
                try TranslationVerseSearch.results(in: $0, query: query, translationIds: [id.string],
                                                   bookRange: bookRange, limit: limit)
            }
        }
        try Task.checkCancellation()
        return page
    }

    func getTranslationBook(translationId: String, bookNumber: Int) throws -> TranslationBook? {
        if claimed { return try summary(translationId)?.books.first { $0.bookNumber == bookNumber } }
        return try store.read { try TranslationRows.getTranslationBook($0, translationId: translationId, bookNumber: bookNumber) }
    }

    func getTranslationBooks(translationId: String) throws -> [TranslationBook] {
        if claimed { return try summary(translationId)?.books ?? [] }
        return try store.read { try TranslationRows.getTranslationBooks($0, translationId: translationId) }
    }

    func getVerse(translationId: String, ref: Int) throws -> TranslationVerse? {
        try read(translationId, missing: nil) {
            try TranslationRows.getVerse($0, translationId: translationId, ref: ref)
        }
    }

    func getChapter(translationId: String, book: Int, chapter: Int) throws -> ChapterContent {
        try read(translationId, missing: ChapterContent(verses: [], headings: [])) {
            try TranslationRows.getChapter($0, translationId: translationId, book: book, chapter: chapter)
        }
    }

    func getVerseRange(translationId: String, startRef: Int, endRef: Int) throws -> [TranslationVerse] {
        try read(translationId, missing: []) {
            try TranslationRows.getVerseRange($0, translationId: translationId, startRef: startRef, endRef: endRef)
        }
    }

    func getChapterCount(translationId: String, book: Int) throws -> Int {
        if claimed { return try summary(translationId)?.lastChapter(book) ?? 0 }
        return try store.read { try TranslationRows.getChapterCount($0, translationId: translationId, book: book) }
    }

    func getVerseCount(translationId: String, book: Int, chapter: Int) throws -> Int {
        if claimed { return try summary(translationId)?.chapter(book, chapter).count ?? 0 }
        return try store.read { try TranslationRows.getVerseCount($0, translationId: translationId, book: book, chapter: chapter) }
    }

    func titleVerses(translationId: String) throws -> Set<Int> {
        if claimed { return try summary(translationId)?.titles ?? [] }
        return try store.read { try TranslationRows.titleVerses($0, translationId: translationId) }
    }

    func getVerseNumbers(translationId: String, book: Int, chapter: Int) throws -> [Int] {
        if claimed { return try summary(translationId)?.chapter(book, chapter).map { Int($0 % 1000) } ?? [] }
        return try store.read { try TranslationRows.getVerseNumbers($0, translationId: translationId, book: book, chapter: chapter) }
    }

    func getTotalVerseCount(translationId: String) throws -> Int {
        if claimed { return try summary(translationId)?.refs.count ?? 0 }
        return try store.read { try TranslationRows.getTotalVerseCount($0, translationId: translationId) }
    }

    func getLastVerseRef(translationId: String, book: Int, chapter: Int) throws -> Int {
        if claimed { return try summary(translationId)?.chapter(book, chapter).last.map(Int.init) ?? 0 }
        return try store.read { try TranslationRows.getLastVerseRef($0, translationId: translationId, book: book, chapter: chapter) }
    }

    func verseExists(translationId: String, ref: Int) throws -> Bool {
        if claimed { return try summary(translationId)?.contains(ref) ?? false }
        return try store.read { try TranslationRows.verseExists($0, translationId: translationId, ref: ref) }
    }

    func getHeadingsForChapter(translationId: String, book: Int, chapter: Int) throws -> [TranslationHeading] {
        try read(translationId, missing: []) {
            try TranslationRows.getHeadingsForChapter($0, translationId: translationId, book: book, chapter: chapter)
        }
    }

    func countStrongsOccurrences(translationId: String, strongsNum: String, bookRange: ClosedRange<Int>?) throws -> Int {
        try read(translationId, missing: 0) {
            try StrongsVerseQuery.count(in: $0, translationId: translationId, key: strongsNum, bookRange: bookRange)
        }
    }

    func searchVersesByStrongs(
        translationId: String, strongsNum: String, bookRange: ClosedRange<Int>?, limit: Int
    ) throws -> [TranslationSearchResult] {
        try read(translationId, missing: []) {
            try StrongsVerseQuery.verses(in: $0, translationId: translationId, key: strongsNum,
                                         bookRange: bookRange, limit: limit)
        }
    }
}

extension TranslationSummary {
    /// Binary search the published refs, including title verses (verse zero).
    func lowerBound(_ ref: Int) -> Int {
        var low = 0, high = refs.count
        while low < high {
            let middle = (low + high) / 2
            if refs[middle] < ref { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func contains(_ ref: Int) -> Bool {
        let i = lowerBound(ref)
        return i < refs.count && refs[i] == ref
    }

    func chapter(_ book: Int, _ chapter: Int) -> ArraySlice<Int32> {
        guard (0...2147).contains(book), (0...999).contains(chapter) else { return [] }
        let start = book * 1_000_000 + chapter * 1000
        return refs[lowerBound(start)..<lowerBound(start + 1000)]
    }

    func lastChapter(_ book: Int) -> Int {
        guard (0...2147).contains(book) else { return 0 }
        let i = lowerBound((book + 1) * 1_000_000)
        guard i > 0, refs[i - 1] / 1_000_000 == book else { return 0 }
        return Int(refs[i - 1] / 1000 % 1000)
    }

    var titles: Set<Int> { Set(refs.lazy.filter { $0 % 1000 == 0 }.map(Int.init)) }
}

enum TranslationRows {
    static func coverage(_ db: Database, id: String) throws -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT book, MAX(chapter) AS chapters FROM translation_verses
            WHERE translation_id = ? GROUP BY book
            """, arguments: [id]) {
            guard let book = Int.fromDatabaseValue(row["book"]),
                  let chapters = Int.fromDatabaseValue(row["chapters"]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            counts[book] = chapters
        }
        return counts
    }

    static func refs(_ db: Database, id: String) throws -> [Int32] {
        var refs: [Int32] = []
        let rows = try DatabaseValue.fetchCursor(db, sql: """
            SELECT ref FROM translation_verses WHERE translation_id = ? ORDER BY ref
            """, arguments: [id])
        while let value = try rows.next() {
            guard let ref = Int32.fromDatabaseValue(value) else { throw CocoaError(.fileReadCorruptFile) }
            refs.append(ref)
        }
        return refs
    }

    static func getTranslation(_ db: Database, id: String) throws -> TranslationModule? {
        try TranslationModule.filter(Column("id") == id).fetchOne(db)
    }

    static func getAllTranslations(_ db: Database, bundledOnly: Bool? = nil) throws -> [TranslationModule] {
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

    static func getTranslationsByLanguage(_ db: Database, language: String) throws -> [TranslationModule] {
        try TranslationModule
            .filter(Column("language") == language)
            .order(Column("name"))
            .fetchAll(db)
    }

    static func getTranslationBook(_ db: Database, translationId: String, bookNumber: Int) throws -> TranslationBook? {
        try TranslationBook
            .filter(Column("translation_id") == translationId)
            .filter(Column("book_number") == bookNumber)
            .fetchOne(db)
    }

    static func getTranslationBooks(_ db: Database, translationId: String) throws -> [TranslationBook] {
        try TranslationBook
            .filter(Column("translation_id") == translationId)
            .order(Column("book_number"))
            .fetchAll(db)
    }

    static func getVerse(_ db: Database, translationId: String, ref: Int) throws -> TranslationVerse? {
        try TranslationVerse
            .filter(Column("translation_id") == translationId)
            .filter(Column("ref") == ref)
            .fetchOne(db)
    }

    static func getVerses(_ db: Database, translationIds: [String], ref: Int) throws -> [String: TranslationVerse] {
        let verses = try TranslationVerse
            .filter(translationIds.contains(Column("translation_id")))
            .filter(Column("ref") == ref)
            .fetchAll(db)
        return Dictionary(verses.map { ($0.translationId, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func getChapter(_ db: Database, translationId: String, book: Int, chapter: Int) throws -> ChapterContent {
        let verses = try TranslationVerse
            .filter(Column("translation_id") == translationId)
            .filter(Column("book") == book)
            .filter(Column("chapter") == chapter)
            .order(Column("verse"), Column("id"))
            .fetchAll(db)

        let headings = try getHeadingsForChapter(db, translationId: translationId, book: book, chapter: chapter)
        return ChapterContent(verses: verses, headings: headings)
    }

    static func getVerseRange(_ db: Database, translationId: String, startRef: Int, endRef: Int) throws -> [TranslationVerse] {
        try TranslationVerse
            .filter(Column("translation_id") == translationId)
            .filter(Column("ref") >= startRef)
            .filter(Column("ref") <= endRef)
            .order(Column("ref"))
            .fetchAll(db)
    }

    static func getChapterCount(_ db: Database, translationId: String, book: Int) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT MAX(chapter) as max_chapter
            FROM translation_verses
            WHERE translation_id = ? AND book = ?
        """, arguments: [translationId, book]) ?? 0
    }

    static func getVerseCount(_ db: Database, translationId: String, book: Int, chapter: Int) throws -> Int {
        try TranslationVerse
            .filter(Column("translation_id") == translationId)
            .filter(Column("book") == book)
            .filter(Column("chapter") == chapter)
            .fetchCount(db)
    }

    static func titleVerses(_ db: Database, translationId: String) throws -> Set<Int> {
        // By `ref`, which the (translation_id, ref) index covers: on
        // `verse` it read every row of the translation (Codex: BSB,
        // 20,387 page misses against 138)
        Set(try Int.fetchAll(db, sql: """
            SELECT ref FROM translation_verses
            WHERE translation_id = ? AND ref % 1000 = 0
            """, arguments: [translationId]))
    }

    static func getVerseNumbers(_ db: Database, translationId: String, book: Int, chapter: Int) throws -> [Int] {
        try Int.fetchAll(db, TranslationVerse
            .select(Column("verse"))
            .filter(Column("translation_id") == translationId)
            .filter(Column("book") == book)
            .filter(Column("chapter") == chapter)
            .order(Column("verse")))
    }

    static func getTotalVerseCount(_ db: Database, translationId: String) throws -> Int {
        try TranslationVerse
            .filter(Column("translation_id") == translationId)
            .fetchCount(db)
    }

    static func getLastVerseRef(_ db: Database, translationId: String, book: Int, chapter: Int) throws -> Int {
        let ref = try Int.fetchOne(db, sql: """
            SELECT MAX(ref) FROM translation_verses
            WHERE translation_id = ? AND book = ? AND chapter = ?
        """, arguments: [translationId, book, chapter])
        return ref ?? 0
    }

    static func verseExists(_ db: Database, translationId: String, ref: Int) throws -> Bool {
        try TranslationVerse
            .filter(Column("translation_id") == translationId)
            .filter(Column("ref") == ref)
            .fetchCount(db) > 0
    }

    static func getHeadingsForChapter(_ db: Database, translationId: String, book: Int, chapter: Int) throws -> [TranslationHeading] {
        try TranslationHeading
            .filter(Column("translation_id") == translationId)
            .filter(Column("book") == book)
            .filter(Column("chapter") == chapter)
            .order(Column("before_verse"), Column("id"))
            .fetchAll(db)
    }
}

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
                (LampExactID(try $0.translationValue(String.self, column: "id")),
                 (name: try $0.translationValue(String.self, column: "name"),
                  abbreviation: try $0.translationValue(String.self, column: "abbreviation")))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let hits = try LampModuleSearch.verses(
            in: db,
            translations: translationIds.flatMap { $0.isEmpty ? nil : $0.sorted() },
            query: query, bookRange: bookRange, limit: limit
        )
        var place: [LampExactID: Int] = [:]
        return hits.map { hit in
            let id = LampExactID(hit.translationID)
            place[id, default: 0] += 1
            return TranslationSearchResult(
                id: "\(hit.translationID):\(hit.reference)",
                translationId: hit.translationID,
                translationName: names[id]?.name ?? hit.translationID,
                translationAbbrev: names[id]?.abbreviation ?? hit.translationID,
                ref: hit.reference,
                book: hit.book,
                chapter: hit.chapter,
                verse: hit.verse,
                snippet: query.markedSnippet(hit.text, limit: 200),
                // Its place in its translation, the best highest, as the
                // results lists sort on rank descending.
                rank: -Double(place[id] ?? 0)
            )
        }
    }
}

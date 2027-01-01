//
//  ModuleModels.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-30.
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

// MARK: - Book OSIS Cache

/// Cache for book OSIS IDs and names to avoid repeated database queries
class BookOsisCache {
    static let shared = BookOsisCache()
    private var osisCache: [Int: String] = [:]
    private var nameCache: [Int: String] = [:]
    /// Searches read it off the main thread while rows read it on it.
    private let lock = NSLock()

    func getOsisId(for bookId: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cached = osisCache[bookId] {
            return cached
        }
        let book = try? BundledModuleDatabase.shared.getBook(id: bookId)
        let osisId = book?.osisId ?? ""
        osisCache[bookId] = osisId
        if let name = book?.name {
            nameCache[bookId] = name
        }
        return osisId
    }

    func getName(for bookId: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cached = nameCache[bookId] {
            return cached
        }
        let book = try? BundledModuleDatabase.shared.getBook(id: bookId)
        let name = book?.name ?? ""
        nameCache[bookId] = name
        if let osisId = book?.osisId {
            osisCache[bookId] = osisId
        }
        return name
    }

    /// The book's name, or "Book N" (or `fallback`) for one the bundle lacks.
    func displayName(for bookId: Int, fallback: String? = nil) -> String {
        let name = getName(for: bookId)
        return name.isEmpty ? fallback ?? "Book \(bookId)" : name
    }
}

// MARK: - Module Type

typealias ModuleType = LampModuleKind

extension LampModuleKind {
    /// Module types that are searchable in the module search UI
    /// Excludes plan and quiz (have dedicated UI)
    static var searchableTypes: [ModuleType] {
        [.translation, .dictionary, .commentary, .book, .devotional, .notes, .plan, .highlights, .quiz]
    }

    static func detected(fromTableNames tables: Set<String>) -> ModuleType? {
        if tables.contains("translation_verses") || tables.contains("translations") || tables.contains("translation_meta") {
            return .translation
        } else if tables.contains("note_entries") {
            return .notes
        } else if tables.contains("devotional_entries") {
            return .devotional
        } else if tables.contains("highlight_sets") || tables.contains("highlights") {
            return .highlights
        } else if tables.contains("commentary_entries") || tables.contains("commentary_units") {
            return .commentary
        } else if tables.contains("book_modules") && tables.contains("book_sections") {
            return .book
        } else if tables.contains("dictionary_entries") {
            return .dictionary
        } else if tables.contains("quiz_modules") && tables.contains("quiz_questions") {
            return .quiz
        } else if tables.contains("plans") || tables.contains("plan_days") {
            return .plan
        }
        return nil
    }
}

// MARK: - Bible Metadata

/// Genre/category of Bible books (Law, History, Wisdom, Prophets, Gospels, etc.)
struct BibleGenre: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "genres"

    var id: Int
    var name: String

    enum CodingKeys: String, CodingKey {
        case id, name
    }
}

/// Bible book metadata (Genesis through Revelation)
struct BibleBook: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "books"

    var id: Int                      // Book number (1-66)
    var genre: Int                   // Foreign key to BibleGenre
    var name: String                 // Full name (e.g., "Genesis")
    var osisId: String               // OSIS identifier (e.g., "Gen")
    var osisParatextAbbreviation: String  // Paratext abbreviation (e.g., "GEN")
    var testament: String            // "OT" or "NT"

    enum CodingKeys: String, CodingKey {
        case id, genre, name
        case osisId = "osis_id"
        case osisParatextAbbreviation = "osis_paratext_abbreviation"
        case testament
    }

    /// Check if this is an Old Testament book
    var isOldTestament: Bool {
        testament == "OT"
    }

    /// Check if this is a New Testament book
    var isNewTestament: Bool {
        testament == "NT"
    }
}

// MARK: - Module Registry

struct Module: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "modules"

    var id: String
    var type: ModuleType
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var filePath: String
    var fileHash: String?
    var lastSynced: Int?
    var isEditable: Bool
    var keyType: String?  // For dictionaries: "strongs-greek", "strongs-hebrew", "custom"
    var seriesFull: String?   // For dictionaries: full series name (e.g., "Theological Dictionary of the NT")
    var seriesAbbrev: String? // For dictionaries: abbreviated series name (e.g., "TDNT")
    var seriesId: String?     // For commentaries: foreign key to commentary_series table
    var createdAt: Int?
    var updatedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, type, name, description, author, version
        case filePath = "file_path"
        case fileHash = "file_hash"
        case lastSynced = "last_synced"
        case isEditable = "is_editable"
        case keyType = "key_type"
        case seriesFull = "series_full"
        case seriesAbbrev = "series_abbrev"
        case seriesId = "series_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(
        id: String = UUID().uuidString,
        type: ModuleType,
        name: String,
        description: String? = nil,
        author: String? = nil,
        version: String? = nil,
        filePath: String,
        fileHash: String? = nil,
        lastSynced: Int? = nil,
        isEditable: Bool = false,
        keyType: String? = nil,
        seriesFull: String? = nil,
        seriesAbbrev: String? = nil,
        seriesId: String? = nil,
        createdAt: Int? = nil,
        updatedAt: Int? = nil
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.description = description
        self.author = author
        self.version = version
        self.filePath = filePath
        self.fileHash = fileHash
        self.lastSynced = lastSynced
        self.isEditable = isEditable
        self.keyType = keyType
        self.seriesFull = seriesFull
        self.seriesAbbrev = seriesAbbrev
        self.seriesId = seriesId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    // Custom encoding for database (convert Bool to Int)
    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["type"] = type.rawValue
        container["name"] = name
        container["description"] = description
        container["author"] = author
        container["version"] = version
        container["file_path"] = filePath
        container["file_hash"] = fileHash
        container["last_synced"] = lastSynced
        container["is_editable"] = isEditable ? 1 : 0
        container["key_type"] = keyType
        container["series_full"] = seriesFull
        container["series_abbrev"] = seriesAbbrev
        container["series_id"] = seriesId
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
    }

    // Custom decoding from database
    init(row: Row) throws {
        id = row["id"]
        type = ModuleType(rawValue: row["type"]) ?? .notes
        name = row["name"]
        description = row["description"]
        author = row["author"]
        version = row["version"]
        filePath = row["file_path"]
        fileHash = row["file_hash"]
        lastSynced = row["last_synced"]
        isEditable = row["is_editable"] == 1
        keyType = row["key_type"]
        seriesFull = row["series_full"]
        seriesAbbrev = row["series_abbrev"]
        seriesId = row["series_id"]
        createdAt = row["created_at"]
        updatedAt = row["updated_at"]
    }
}

// MARK: - Long-form Books

struct BookModule: Codable, FetchableRecord, PersistableRecord, Identifiable, Equatable {
    static let databaseTableName = "book_modules"

    var id: String
    var title: String
    var subtitle: String?
    var description: String?
    var author: String?
    var editor: String?
    var publisher: String?
    var year: Int?
    var edition: String?
    var isbn: String?
    var language: String
    var textDirection: String
    var copyright: String?
    var license: String?
    var version: String?
    var schemaVersion: String
    var tagsJson: String?
    var coverMediaId: String?
    var isEditable: Int
    var created: Int?
    var lastModified: Int?
    var footnotesJson: String?
    var mediaJson: String?
    /// The id of the book's genre, which the bundle's `book_genres` names
    /// and groups; nil for a book built before books had genres.
    var genre: String?

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, description, author, editor, publisher, year
        case edition, isbn, language, copyright, license, version, created, genre
        case textDirection = "text_direction"
        case schemaVersion = "schema_version"
        case tagsJson = "tags_json"
        case coverMediaId = "cover_media_id"
        case isEditable = "is_editable"
        case lastModified = "last_modified"
        case footnotesJson = "footnotes_json"
        case mediaJson = "media_json"
    }

    var tags: [String] {
        guard let tagsJson, let data = tagsJson.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    var mediaReferences: [MediaReference] {
        LampPortableBookJSON.decodeArray(mediaJson, as: MediaReference.self).items
    }

    var footnotes: [BookFootnote] {
        LampPortableBookJSON.decodeArray(footnotesJson, as: BookFootnote.self).items
    }

    var coverMediaReference: MediaReference? {
        guard let coverMediaId else { return nil }
        return mediaReferences.first { $0.id == coverMediaId }
    }
}

struct BookSection: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "book_sections"

    var id: String
    var moduleId: String
    var sectionId: String
    var parentId: String?
    var sectionType: String
    var number: String?
    var title: String
    var subtitle: String?
    var depth: Int
    var orderIndex: Int
    var keyScripturesJson: String?
    var contentJson: String
    var searchText: String

    enum CodingKeys: String, CodingKey {
        case id, number, title, subtitle, depth
        case moduleId = "module_id"
        case sectionId = "section_id"
        case parentId = "parent_id"
        case sectionType = "section_type"
        case orderIndex = "order_index"
        case keyScripturesJson = "key_scriptures_json"
        case contentJson = "content_json"
        case searchText = "search_text"
    }

    var contentBlocks: [BookContentBlock] {
        LampPortableBookJSON.decodeArray(contentJson, as: BookContentBlock.self).items
    }

    var keyScriptures: [BookScriptureRange] {
        guard let keyScripturesJson,
              let data = keyScripturesJson.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([BookScriptureRange].self, from: data)) ?? []
    }
}

struct BookSectionNode: Identifiable {
    let section: BookSection
    let children: [BookSectionNode]?

    var id: String { section.id }
}

enum BookSectionHierarchy {
    static func roots(from sections: [BookSection]) -> [BookSectionNode] {
        // Parent links and cycles follow the exact IDs in the book.
        let knownIDs = Set(sections.map { LampExactID($0.id) })
        let childrenByParent = Dictionary(grouping: sections.filter { section in
            section.parentId.map { knownIDs.contains(LampExactID($0)) } == true
        }) { LampExactID($0.parentId!) }

        func node(for section: BookSection, ancestors: Set<LampExactID>) -> BookSectionNode {
            let id = LampExactID(section.id)
            guard !ancestors.contains(id) else {
                return BookSectionNode(section: section, children: nil)
            }
            let childSections = childrenByParent[id] ?? []
            let nextAncestors = ancestors.union([id])
            let children = childSections.map { node(for: $0, ancestors: nextAncestors) }
            return BookSectionNode(section: section, children: children.isEmpty ? nil : children)
        }

        return sections
            .filter { section in
                guard let parentID = section.parentId else { return true }
                return !knownIDs.contains(LampExactID(parentID))
            }
            .map { node(for: $0, ancestors: []) }
    }
}

struct BookJSONImportDescriptor: Equatable {
    let id: String
    let title: String
    let author: String?
    let sectionCount: Int
    let mediaReferences: [MediaReference]

    static func decode(from data: Data) throws -> BookJSONImportDescriptor {
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.meta.type == "book" else {
            throw BookJSONImportError.notABook
        }
        let id = document.meta.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = document.meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw BookJSONImportError.missingModuleID }
        guard !title.isEmpty else { throw BookJSONImportError.missingTitle }
        guard !document.sections.isEmpty else { throw BookJSONImportError.missingSections }
        let mediaReferences = document.media ?? []
        guard mediaReferences.allSatisfy({ BookMediaPath.isBookPicture($0.filename) }) else {
            throw BookJSONImportError.unsafeMediaFilename
        }

        return BookJSONImportDescriptor(
            id: id,
            title: title,
            author: document.meta.author,
            sectionCount: document.sections.reduce(0) { $0 + $1.recursiveCount },
            mediaReferences: mediaReferences
        )
    }

    private struct Document: Decodable {
        let meta: Meta
        let sections: [Section]
        let media: [MediaReference]?
    }

    private struct Meta: Decodable {
        let id: String
        let type: String
        let title: String
        let author: String?
    }

    private struct Section: Decodable {
        let sections: [Section]?
        var recursiveCount: Int {
            1 + (sections ?? []).reduce(0) { $0 + $1.recursiveCount }
        }
    }
}

enum BookJSONImportError: LocalizedError, Equatable {
    case notABook
    case missingModuleID
    case missingTitle
    case missingSections
    case unsafeMediaFilename

    var errorDescription: String? {
        switch self {
        case .notABook: "The selected JSON document is not a book module."
        case .missingModuleID: "The book metadata is missing its module ID."
        case .missingTitle: "The book metadata is missing its title."
        case .missingSections: "The book does not contain any sections."
        case .unsafeMediaFilename: "The book names a picture by a name that can't be kept or synced."
        }
    }
}

enum BookMediaPath {
    static func isSafeFilename(_ filename: String) -> Bool {
        LampPortableBookJSON.isSafeFilename(filename)
    }

    static func isSafeMediaPath(_ path: String) -> Bool {
        LampPortableBookJSON.safeRelativeMediaPath(path) != nil
    }

    /// Whether a book may name this picture: by a web address, or by a name
    /// core can keep and sync (`LampBookMediaFiles.relativePath`). One that
    /// decodes to a hidden file, say, would be saved with the book and then
    /// never brought in with it.
    static func isBookPicture(_ filename: String) -> Bool {
        if let scheme = URL(string: filename)?.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            return true
        }
        return LampBookMediaFiles.relativePath(forFilename: filename) != nil
    }
}

extension Notification.Name {
    /// Where a book was left, or what is bookmarked in it, changed on another
    /// device and came in with a sync pass.
    static let bookReadingDidChange = Notification.Name("bookReadingDidChange")
    /// A sync pass took in or removed modules: another device's new book,
    /// commentary or notes. Posted once a pass ends, with the kinds it
    /// touched under `LibraryModulesChange.typesKey`.
    static let libraryModulesDidChange = Notification.Name("libraryModulesDidChange")
}

/// What a `libraryModulesDidChange` notice says changed.
enum LibraryModulesChange {
    static let typesKey = "types"

    /// The kinds of module the notice names; every kind when it names none.
    static func types(in notification: Notification) -> Set<ModuleType> {
        notification.userInfo?[typesKey] as? Set<ModuleType> ?? Set(ModuleType.allCases)
    }
}

/// Where each book was left and what is bookmarked in it, in the store both
/// apps keep (`LampBookReadingStateStore`), which a sync pass carries between
/// devices.
enum BookReadingState {
    static func store(defaults: UserDefaults = .standard) -> LampBookReadingStateStore {
        #if DEBUG && targetEnvironment(simulator)
        if StudyUITestLibrary.current != nil {
            return LampBookReadingStateStore(defaults: StudyUITestLibrary.preferences)
        }
        #endif
        migrateEarlierPositions(in: defaults)
        return LampBookReadingStateStore(defaults: defaults)
    }

    private static let migratedKey = "books.readerState.migratedFromPhone"
    private static let positionPrefix = "books.readingPosition."
    private static let sectionPrefix = "books.readingProgress."

    /// Moves what earlier versions kept, each book under keys of its own that
    /// never synced, into the shared store, once and before a sync pass
    /// contributes it. A section kept without a time is left at 0, so a
    /// position another device recorded outranks it.
    static func migrateEarlierPositions(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: migratedKey) else { return }
        let store = LampBookReadingStateStore(defaults: defaults)
        let keys = Array(defaults.dictionaryRepresentation().keys)
        for key in keys where key.hasPrefix(positionPrefix) {
            if let data = defaults.data(forKey: key),
               let earlier = try? JSONDecoder().decode(EarlierPosition.self, from: data) {
                store.save(
                    position: LampBookReadingPosition(
                        sectionID: earlier.sectionID,
                        blockIndex: earlier.blockIndex,
                        updatedAt: earlier.updatedAt
                    ),
                    for: String(key.dropFirst(positionPrefix.count))
                )
            }
            defaults.removeObject(forKey: key)
        }
        for key in keys where key.hasPrefix(sectionPrefix) {
            let moduleID = String(key.dropFirst(sectionPrefix.count))
            if store.position(for: moduleID) == nil, let sectionID = defaults.string(forKey: key) {
                store.save(
                    position: LampBookReadingPosition(
                        sectionID: sectionID,
                        updatedAt: Date(timeIntervalSince1970: 0)
                    ),
                    for: moduleID
                )
            }
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: migratedKey)
    }

    private struct EarlierPosition: Decodable {
        let sectionID: String
        let blockIndex: Int
        let updatedAt: Date
    }
}

struct BookScriptureRange: Codable, Hashable {
    let sv: Int
    let ev: Int?
    let label: String?
}

typealias BookAnnotatedText = LampBookAnnotatedText
typealias BookTextAnnotation = LampBookAnnotation
typealias BookTextAnnotationData = LampBookAnnotationData
typealias BookFootnoteReference = LampBookFootnoteReference
typealias BookFootnote = LampBookFootnote
typealias BookListItem = LampBookListItem
typealias BookContentBlock = LampBookContentBlock
typealias BookTextValue = LampBookTextValue

// MARK: - Translation Usage (word counts from Bible versions)

/// A single translation word with optional count
struct TranslationWord: Codable {
    var word: String
    var count: Int?
}

/// Translation usage data for a specific Bible version
struct TranslationUsage: Codable {
    var version: String  // Bible version abbreviation (KJV, ESV, etc.)
    var translations: [TranslationWord]
}

// MARK: - Dictionary Sense (definition within an entry)

/// A single sense/definition for a dictionary entry
/// Each key (e.g., Strong's number) can have multiple senses
struct DictionarySense: Codable, Identifiable {
    var id: String?  // Optional sense identifier
    var partOfSpeech: String?
    var definition: FlexibleTextField?      // Can be plain string or AnnotatedText (v2.0)
    var shortDefinition: FlexibleTextField? // Can be plain string or AnnotatedText (v2.0)
    var usage: String?
    var derivation: FlexibleTextField?      // Can be plain string or AnnotatedText (v2.0)
    var references: [VerseRef]?  // Verse references with optional ranges
    var gloss: String?  // Brief gloss/translation
    var translationUsages: [TranslationUsage]?  // Word translation usage counts from Bible versions
    /// The mark the lexicon prints for this sense ("1.", "a.", "Qal"), not
    /// repeated in its text. Nil where it gives none, as a 2.x lexicon doesn't.
    var label: String?
    /// The senses printed under this one, in print order. Each holds only its
    /// own level's text and links.
    var senses: [DictionarySense]?
    /// How deep in the entry's outline this sense is printed, 0 for a
    /// top-level sense: set by `outline(_:)`, never read from a file.
    var depth: Int = 0
    /// The lettered numbers this sense stands for (TBESG's `G2424K`), which a
    /// word's `subKey` opens it by (`LexiconSubMeaningPick`).
    var subMeanings: [String]?

    enum CodingKeys: String, CodingKey {
        case id, partOfSpeech, definition, shortDefinition, usage, derivation, references, gloss, translationUsages
        case label, senses, subMeanings
    }

    // MARK: - Memberwise Init

    init(
        id: String? = nil,
        partOfSpeech: String? = nil,
        definition: FlexibleTextField? = nil,
        shortDefinition: FlexibleTextField? = nil,
        usage: String? = nil,
        derivation: FlexibleTextField? = nil,
        references: [VerseRef]? = nil,
        gloss: String? = nil,
        translationUsages: [TranslationUsage]? = nil,
        subMeanings: [String]? = nil
    ) {
        self.id = id
        self.partOfSpeech = partOfSpeech
        self.definition = definition
        self.shortDefinition = shortDefinition
        self.usage = usage
        self.derivation = derivation
        self.references = references
        self.gloss = gloss
        self.translationUsages = translationUsages
        self.subMeanings = subMeanings
    }

    // MARK: - Custom Decoder (handles id as String/Int, FlexibleTextField for text fields)

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Handle id as either String or Int
        if let stringId = try? container.decodeIfPresent(String.self, forKey: .id) {
            id = stringId
        } else if let intId = try? container.decodeIfPresent(Int.self, forKey: .id) {
            id = String(intId)
        } else {
            id = nil
        }

        partOfSpeech = try container.decodeIfPresent(String.self, forKey: .partOfSpeech)
        usage = try container.decodeIfPresent(String.self, forKey: .usage)
        gloss = try container.decodeIfPresent(String.self, forKey: .gloss)
        references = try container.decodeIfPresent([VerseRef].self, forKey: .references)

        // Decode flexible text fields (can be String or AnnotatedText)
        definition = try container.decodeIfPresent(FlexibleTextField.self, forKey: .definition)
        shortDefinition = try container.decodeIfPresent(FlexibleTextField.self, forKey: .shortDefinition)
        derivation = try container.decodeIfPresent(FlexibleTextField.self, forKey: .derivation)

        // Decode translation usages
        translationUsages = try container.decodeIfPresent([TranslationUsage].self, forKey: .translationUsages)

        label = try container.decodeIfPresent(String.self, forKey: .label)
        // Leniently: a sense whose list is malformed is still a sense. Each
        // number trimmed, as core reads it, so a padded one still matches.
        // A malformed item is dropped, not the list, as core keeps its strings.
        subMeanings = (try? container.decodeIfPresent([LossyString].self, forKey: .subMeanings))?
            .compactMap { $0.value?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // The senses under this one, each read alone, so a malformed one is
        // dropped and its siblings and this sense are kept. Read no deeper
        // than a lexicon may nest, as core's reader is bounded.
        let depth = decoder.codingPath.filter { $0.stringValue == CodingKeys.senses.stringValue }.count
        senses = depth + 1 < LampLexiconOutline.deepestLevel
            ? (try? container.decodeIfPresent([LossyDictionarySense].self, forKey: .senses))?.compactMap(\.sense)
            : nil
    }

    /// An entry's senses from its `senses_json`, each read alone: one that
    /// doesn't read is dropped, not the entry. None where the JSON isn't a
    /// list.
    static func senses(fromJSON json: String?) -> [DictionarySense] {
        guard let json, let data = json.data(using: .utf8),
              let senses = try? JSONDecoder().decode([LossyDictionarySense].self, from: data) else { return [] }
        return senses.compactMap(\.sense)
    }

    /// Every sense at every level, in print order (a sense, then the senses
    /// under it), each with its `depth`: the rows an entry is drawn, counted
    /// and searched by.
    static func outline(_ senses: [DictionarySense]) -> [DictionarySense] {
        var rows: [DictionarySense] = []
        func add(_ senses: [DictionarySense], depth: Int) {
            for var sense in senses {
                sense.depth = depth
                rows.append(sense)
                add(sense.senses ?? [], depth: depth + 1)
            }
        }
        add(senses, depth: 0)
        return rows
    }

    /// The mark drawn beside each row of `outline`: the lexicon's own labels
    /// where it gives any, and an unlabelled sense among them none; else, as
    /// a 2.x lexicon has always been drawn, the top-level senses numbered.
    static func marks(for outline: [DictionarySense]) -> [String?] {
        if outline.contains(where: { !($0.label ?? "").isEmpty }) {
            return outline.map { ($0.label ?? "").isEmpty ? nil : $0.label }
        }
        var number = 0
        return outline.map { row in
            guard row.depth == 0 else { return nil }
            number += 1
            return String(number)
        }
    }

    /// Whether this sense's own level says anything: a definition, a short
    /// definition or a gloss.
    var hasOwnText: Bool {
        [definitionText, shortDefinitionText, gloss].contains { !($0 ?? "").isEmpty }
    }

    // MARK: - Convenience Accessors

    /// Plain text definition for display fallback and search indexing
    var definitionText: String? {
        definition?.plainText
    }

    /// Plain text short definition
    var shortDefinitionText: String? {
        shortDefinition?.plainText
    }

    /// Plain text derivation
    var derivationText: String? {
        derivation?.plainText
    }
}

/// A string in a list, nil where the item isn't one, so the list keeps the
/// strings it has.
private struct LossyString: Decodable {
    let value: String?

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}

/// A sense read on its own, nil where it doesn't read, so a list keeps the
/// senses that do.
private struct LossyDictionarySense: Decodable {
    let sense: DictionarySense?

    init(from decoder: Decoder) throws {
        sense = try? DictionarySense(from: decoder)
    }
}

extension LampDictionarySense {
    /// An entry's senses at every level, in print order, for a reader that
    /// gathers from all of them, as search's glosses do.
    static func everySense(fromJSON json: String?) -> [LampDictionarySense] {
        func every(_ senses: [LampDictionarySense]) -> [LampDictionarySense] {
            senses.flatMap { [$0] + every($0.children) }
        }
        return every(senses(fromJSON: json))
    }
}

/// A Strong's lookup skips headword dictionaries and dictionaries keyed
/// in the other language. A dictionary with no declared language can still
/// answer a key whose stored spelling supplies the prefix.
enum DictionaryKeyRule {
    static func strongsPrefix(for keyType: String?) -> Character? {
        switch keyType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "strongs-greek", "greek": return "G"
        case "strongs-hebrew", "hebrew": return "H"
        default: return nil
        }
    }

    static func answers(_ key: String, keyType: String?) -> Bool {
        guard let number = LampStrongsKey.typedKey(key) else { return true }
        guard !LampDictionaryKeyType.isHeadword(keyType) else { return false }
        guard let prefix = strongsPrefix(for: keyType), !number.hasPrefix("TH") else { return true }
        return number.first == prefix
    }
}

// MARK: - Dictionary Entry

struct DictionaryEntry: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "dictionary_entries"

    var id: String
    var moduleId: String
    var key: String
    var lemma: String
    var transliteration: String?
    var pronunciation: String?
    var sensesJson: String?  // Array of DictionarySense as JSON
    var metadataJson: String?

    enum CodingKeys: String, CodingKey {
        case id, key, lemma, transliteration, pronunciation
        case moduleId = "module_id"
        case sensesJson = "senses_json"
        case metadataJson = "metadata_json"
    }

    init(
        id: String? = nil,
        moduleId: String,
        key: String,
        lemma: String,
        transliteration: String? = nil,
        pronunciation: String? = nil,
        senses: [DictionarySense]? = nil,
        metadata: [String: String]? = nil
    ) {
        self.id = id ?? "\(moduleId):\(key)"
        self.moduleId = moduleId
        self.key = key
        self.lemma = lemma
        self.transliteration = transliteration
        self.pronunciation = pronunciation
        self.sensesJson = senses.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.metadataJson = metadata.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Convenience initializer for backwards compatibility with single sense
    init(
        id: String? = nil,
        moduleId: String,
        key: String,
        lemma: String,
        transliteration: String? = nil,
        pronunciation: String? = nil,
        partOfSpeech: String?,
        definition: String?,
        shortDefinition: String?,
        usage: String?,
        derivation: String?,
        references: [VerseRef]?,
        metadata: [String: String]? = nil
    ) {
        let sense = DictionarySense(
            partOfSpeech: partOfSpeech,
            definition: definition.map { FlexibleTextField.plain($0) },
            shortDefinition: shortDefinition.map { FlexibleTextField.plain($0) },
            usage: usage,
            derivation: derivation.map { FlexibleTextField.plain($0) },
            references: references
        )
        self.init(
            id: id,
            moduleId: moduleId,
            key: key,
            lemma: lemma,
            transliteration: transliteration,
            pronunciation: pronunciation,
            senses: [sense],
            metadata: metadata
        )
    }

    /// A letter's case can distinguish people (H2148z and H2148Z). Try the
    /// link's spelling first, then the normalized number, before scanning
    /// stored keys for other spellings.
    static func strongsEntry(
        for key: String, in moduleID: String, keyType: String?, db: Database
    ) throws -> DictionaryEntry? {
        guard let normalized = LampStrongsKey.typedKey(key) else {
            return try matching(key: key, in: moduleID).fetchOne(db)
        }
        let entries = DictionaryEntry.filter(Column("module_id") == moduleID)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = try entries.filter(Column("key") == trimmed).fetchOne(db) { return exact }
        if normalized != trimmed,
           let entry = try entries.filter(Column("key") == normalized).fetchOne(db) { return entry }
        let allowsBareNumber = DictionaryKeyRule.strongsPrefix(for: keyType) == normalized.first
        let candidates = try String.fetchCursor(db, sql: """
            SELECT key FROM dictionary_entries
            WHERE module_id = ? AND key LIKE ?
            ORDER BY key
            """, arguments: [moduleID, LampStrongsSearch.sqlPrefilterPattern(for: normalized)])
        var bareNumber: String?
        while let stored = try candidates.next() {
            if LampStrongsKey.normalized(stored) == normalized {
                return try entries.filter(Column("key") == stored).fetchOne(db)
            }
            // Only the dictionary can tell us whether "26" means G26 or H26.
            if allowsBareNumber, bareNumber == nil, LampStrongsKey.matches(stored, normalized) {
                bareNumber = stored
            }
        }
        guard let bareNumber else { return nil }
        return try entries.filter(Column("key") == bareNumber).fetchOne(db)
    }

    /// A module's entry by its key in any case, the exact spelling first, as
    /// a lexicon's keys match without regard to case.
    static func matching(key: String, in moduleId: String) -> QueryInterfaceRequest<DictionaryEntry> {
        DictionaryEntry
            .filter(Column("module_id") == moduleId)
            .filter(sql: "key = ? COLLATE NOCASE", arguments: [key])
            .order(sql: "key = ? DESC", arguments: [key])
    }

    /// The top-level senses, each holding those printed under it.
    var senses: [DictionarySense] {
        DictionarySense.senses(fromJSON: sensesJson)
    }

    var metadata: [String: String]? {
        guard let json = metadataJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    // MARK: - Convenience accessors for primary sense (first sense)

    /// Primary definition (from first sense)
    var definition: String? {
        senses.first?.definitionText
    }

    /// Primary short definition (from first sense)
    var shortDefinition: String? {
        senses.first?.shortDefinitionText
    }

    /// Primary part of speech (from first sense)
    var partOfSpeech: String? {
        senses.first?.partOfSpeech
    }

    /// Primary usage (from first sense)
    var usage: String? {
        senses.first?.usage
    }

    /// Primary derivation (from first sense)
    var derivation: String? {
        senses.first?.derivationText
    }

    /// Primary references (from first sense)
    var references: [VerseRef]? {
        senses.first?.references
    }
}

// MARK: - Commentary Entry

struct CommentaryEntry: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "commentary_entries"

    var id: String
    var moduleId: String
    var verseId: Int
    var book: Int
    var chapter: Int
    var verse: Int
    var heading: String?
    var content: String
    var segmentsJson: String?

    enum CodingKeys: String, CodingKey {
        case id, book, chapter, verse, heading, content
        case moduleId = "module_id"
        case verseId = "verse_id"
        case segmentsJson = "segments_json"
    }

    init(
        id: String? = nil,
        moduleId: String,
        verseId: Int,
        heading: String? = nil,
        content: String,
        segments: [[String: Any]]? = nil
    ) {
        self.id = id ?? "\(moduleId):\(verseId)"
        self.moduleId = moduleId
        self.verseId = verseId
        self.book = verseId / 1000000
        self.chapter = (verseId % 1000000) / 1000
        self.verse = verseId % 1000
        self.heading = heading
        self.content = content
        self.segmentsJson = segments.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    var segments: [[String: Any]]? {
        guard let json = segmentsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    }
}

// MARK: - Devotional Entry
// Note: DevotionalEntry is defined in DevotionalModels.swift with the full schema

// MARK: - Note Entry

struct NoteEntry: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "note_entries"

    var id: String
    var moduleId: String
    var verseId: Int
    var book: Int
    var chapter: Int
    var verse: Int
    var title: String?
    var content: String
    var verseRefsJson: String?
    var lastModified: Int?
    var footnotesJson: String?    // JSON array of UserNotesFootnote
    var searchText: String?       // Combined text for FTS (content + footnotes)
    var recordChangeTag: String?  // CloudKit record change tag for sync
    /// The note's pictures, as the JSON they were stored as rather than
    /// decoded and rebuilt, so a field a newer Lamp wrote survives a save
    /// here. Nil says nothing about them; a note whose pictures were all
    /// taken off holds an empty list.
    var mediaJson: String?

    enum CodingKeys: String, CodingKey {
        case id, book, chapter, verse, title, content
        case moduleId = "module_id"
        case verseId = "verse_id"
        case verseRefsJson = "verse_refs_json"
        case lastModified = "last_modified"
        case footnotesJson = "footnotes_json"
        case searchText = "search_text"
        case recordChangeTag = "record_change_tag"
        case mediaJson = "media_json"
    }

    init(
        id: String = UUID().uuidString,
        moduleId: String,
        verseId: Int,
        title: String? = nil,
        content: String,
        verseRefs: [Int]? = nil,
        lastModified: Int? = nil,
        footnotes: [UserNotesFootnote]? = nil,
        mediaJson: String? = nil
    ) {
        self.id = id
        self.moduleId = moduleId
        self.verseId = verseId
        self.book = verseId / 1000000
        self.chapter = (verseId % 1000000) / 1000
        self.verse = verseId % 1000
        self.title = title
        self.content = content
        self.verseRefsJson = verseRefs.flatMap { StoredJSON.string($0) }
        self.lastModified = lastModified ?? Int(Date().timeIntervalSince1970)
        self.footnotesJson = footnotes.flatMap { StoredJSON.string($0) }
        self.searchText = Self.searchText(content: content, footnotes: footnotes)
        self.mediaJson = mediaJson
    }

    /// What a search here matches a note on: its text and its footnotes'.
    static func searchText(content: String, footnotes: [UserNotesFootnote]?) -> String {
        ([content] + (footnotes ?? []).map(\.plainText)).joined(separator: " ")
    }

    /// The id a note saved here is given. The reader's own collection names
    /// a note as the Mac does, `personal-notes:<verse>`, so a deletion made
    /// on either device names the same note on both; a module of the
    /// reader's own making keeps `<module>:<verse>`.
    static func panelID(moduleId: String, verseId: Int) -> String {
        moduleId == LampSyncLocalDeletion.notesCollectionID
            ? "\(LampPersonalModule.notes.id):\(verseId)"
            : "\(moduleId):\(verseId)"
    }

    /// The note's pictures, each read on its own: one this version can't
    /// read costs its own picture, not every one in the note.
    var media: [DevotionalMediaReference] {
        DevotionalMediaReference.list(fromJSON: mediaJson)
    }

    var verseRefs: [Int]? {
        guard let json = verseRefsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([Int].self, from: data)
    }

    /// Decoded footnotes array
    var footnotes: [UserNotesFootnote]? {
        guard let json = footnotesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([UserNotesFootnote].self, from: data)
    }
}

// MARK: - JSON Module File Structures

struct ModuleFile: Codable {
    var id: String
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var type: ModuleType
    var isEditable: Bool?
    var keyType: String?  // For dictionaries: "strongs-greek", "strongs-hebrew", "custom"
}

struct DictionaryModuleFile: Codable {
    var id: String
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var type: String
    var keyType: String?
    var seriesFull: String?   // Full series name (e.g., "Theological Dictionary of the NT")
    var seriesAbbrev: String? // Abbreviated series name (e.g., "TDNT")
    var entries: [DictionaryEntryFile]
    var media: [MediaReference]?  // Embedded media files (v2.1)
}

/// A sense/definition in a JSON file (v2.0 supports FlexibleTextField for annotated definitions)
struct DictionarySenseFile: Codable {
    var id: String?
    var partOfSpeech: String?
    var definition: FlexibleTextField?      // Can be plain string or AnnotatedText (v2.0)
    var shortDefinition: FlexibleTextField? // Can be plain string or AnnotatedText (v2.0)
    var usage: String?
    var derivation: FlexibleTextField?      // Can be plain string or AnnotatedText (v2.0)
    var references: [VerseRef]?  // Verse refs with optional ranges { sv: 1001001, ev: 1001003 }
    var gloss: String?

    enum CodingKeys: String, CodingKey {
        case id, partOfSpeech, definition, shortDefinition, usage, derivation, references, gloss
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Handle id as either String or Int
        if let stringId = try? container.decodeIfPresent(String.self, forKey: .id) {
            id = stringId
        } else if let intId = try? container.decodeIfPresent(Int.self, forKey: .id) {
            id = String(intId)
        } else {
            id = nil
        }

        partOfSpeech = try container.decodeIfPresent(String.self, forKey: .partOfSpeech)
        usage = try container.decodeIfPresent(String.self, forKey: .usage)
        gloss = try container.decodeIfPresent(String.self, forKey: .gloss)
        references = try container.decodeIfPresent([VerseRef].self, forKey: .references)

        // Decode flexible text fields (can be String or AnnotatedText)
        definition = try container.decodeIfPresent(FlexibleTextField.self, forKey: .definition)
        shortDefinition = try container.decodeIfPresent(FlexibleTextField.self, forKey: .shortDefinition)
        derivation = try container.decodeIfPresent(FlexibleTextField.self, forKey: .derivation)
    }

    init(
        id: String? = nil,
        partOfSpeech: String? = nil,
        definition: FlexibleTextField? = nil,
        shortDefinition: FlexibleTextField? = nil,
        usage: String? = nil,
        derivation: FlexibleTextField? = nil,
        references: [VerseRef]? = nil,
        gloss: String? = nil
    ) {
        self.id = id
        self.partOfSpeech = partOfSpeech
        self.definition = definition
        self.shortDefinition = shortDefinition
        self.usage = usage
        self.derivation = derivation
        self.references = references
        self.gloss = gloss
    }

    func toSense() -> DictionarySense {
        DictionarySense(
            id: id,
            partOfSpeech: partOfSpeech,
            definition: definition,
            shortDefinition: shortDefinition,
            usage: usage,
            derivation: derivation,
            references: references,
            gloss: gloss
        )
    }
}

struct DictionaryEntryFile: Codable {
    var key: String
    var lemma: String
    var transliteration: String?
    var pronunciation: String?
    var senses: [DictionarySenseFile]?

    // Legacy single-sense fields for backwards compatibility
    var partOfSpeech: String?
    var definition: String?
    var shortDefinition: String?
    var usage: String?
    var derivation: String?
    var references: [VerseRef]?  // Verse refs with optional ranges { sv: 1001001, ev: 1001003 }

    /// Returns senses array, converting legacy single-sense format if needed
    func allSenses() -> [DictionarySense] {
        // If senses array is provided, use it
        if let senses = senses, !senses.isEmpty {
            return senses.map { $0.toSense() }
        }

        // Otherwise, create single sense from legacy fields
        // Wrap plain strings in FlexibleTextField for type compatibility
        let legacySense = DictionarySense(
            partOfSpeech: partOfSpeech,
            definition: definition.map { FlexibleTextField.plain($0) },
            shortDefinition: shortDefinition.map { FlexibleTextField.plain($0) },
            usage: usage,
            derivation: derivation.map { FlexibleTextField.plain($0) },
            references: references
        )

        // Only include if there's actual content
        if legacySense.definition != nil || legacySense.shortDefinition != nil {
            return [legacySense]
        }

        return []
    }
}

struct CommentaryModuleFile: Codable {
    var id: String
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var type: String
    var entries: [CommentaryEntryFile]
}

struct CommentaryEntryFile: Codable {
    var verseId: Int
    var heading: String?
    var content: String
    var segments: [[String: Any]]?

    enum CodingKeys: String, CodingKey {
        case verseId, heading, content, segments
    }

    init(verseId: Int, heading: String?, content: String, segments: [[String: Any]]?) {
        self.verseId = verseId
        self.heading = heading
        self.content = content
        self.segments = segments
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        verseId = try container.decode(Int.self, forKey: .verseId)
        heading = try container.decodeIfPresent(String.self, forKey: .heading)
        content = try container.decode(String.self, forKey: .content)
        // Segments decoded separately due to Any type
        segments = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(verseId, forKey: .verseId)
        try container.encodeIfPresent(heading, forKey: .heading)
        try container.encode(content, forKey: .content)
    }
}

/// Legacy file format for simple devotional modules (plain text content)
struct LegacyDevotionalModuleFile: Codable {
    var id: String
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var type: String
    var isEditable: Bool?
    var entries: [DevotionalEntryFile]
}

/// Legacy entry format for simple devotional entries
struct DevotionalEntryFile: Codable {
    var id: String
    var monthDay: String?
    var tags: [String]?
    var title: String
    var content: String
    var verseRefs: [VerseRef]?
    var lastModified: Int?
}

struct NoteModuleFile: Codable {
    var id: String
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var type: String
    var isEditable: Bool?
    var entries: [NoteEntryFile]
    var media: [MediaReference]?  // Embedded media files (v1.1)
}

struct NoteEntryFile: Codable {
    var id: String
    var verseId: Int
    var title: String?
    var content: String
    var verseRefs: [VerseRef]?
    var lastModified: Int?
    var footnotes: [UserNotesFootnote]?
}

// MARK: - User Notes (Commentary-like Schema)

/// Field that can be either plain text or annotated text (for JSON decoding flexibility)
enum AnnotatedTextField: Codable, Equatable {
    case text(String)
    case annotated(AnnotatedText)

    static func == (lhs: AnnotatedTextField, rhs: AnnotatedTextField) -> Bool {
        // Compare by plain text content for simplicity
        lhs.plainText == rhs.plainText
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Try decoding as string first
        if let text = try? container.decode(String.self) {
            self = .text(text)
            return
        }
        // Then try as AnnotatedText
        if let annotated = try? container.decode(AnnotatedText.self) {
            self = .annotated(annotated)
            return
        }
        throw DecodingError.typeMismatch(
            AnnotatedTextField.self,
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected String or AnnotatedText")
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .annotated(let annotated):
            try container.encode(annotated)
        }
    }

    /// Get plain text content regardless of type
    var plainText: String {
        switch self {
        case .text(let text): return text
        case .annotated(let at): return at.text
        }
    }

    /// Check if content is empty
    var isEmpty: Bool {
        plainText.isEmpty
    }

    /// Create from plain text
    static func plain(_ text: String) -> AnnotatedTextField {
        .text(text)
    }
}

/// Metadata for user notes module
struct UserNotesMeta: Codable {
    var id: String
    var type: String = "notes"
    var name: String?
    var author: String?
    var schemaVersion: String = "1.0"

    enum CodingKeys: String, CodingKey {
        case id, type, name, author
        case schemaVersion = "schemaVersion"
    }

    init(id: String, name: String? = nil, author: String? = nil) {
        self.id = id
        self.name = name
        self.author = author
    }
}

// MARK: - Stored JSON

/// JSON for a column of a module this device publishes.
///
/// Keys are sorted so one value is always one text. The default encoder's key
/// order is not fixed — the same footnote came out `{"id":…,"content":…}` on
/// one save and the other way round on the next — and an export is compared
/// byte for byte with this device's last upload, so a note saved again
/// unchanged read as edited.
enum StoredJSON {
    /// Spelled as core spells the JSON it writes into a file
    /// (`LampPersonalFile.jsonFragment`): keys sorted, slashes as they are.
    /// What is stored here goes out as it is stored, so the same value has
    /// to be the same text on either device.
    static func string<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// Footnote for user notes (same structure as CommentaryFootnote)
struct UserNotesFootnote: Codable, Identifiable {
    var id: String
    var content: AnnotatedTextField
    /// What kind of footnote another app says it is. Kept as it came, so a
    /// note edited here doesn't lose it on the way back.
    var type: String?

    /// Get plain text content for searching
    var plainText: String {
        content.plainText
    }
}

/// A single verse note with optional end verse for ranges
struct UserNotesVerse: Codable {
    var sv: Int                         // Start verse in BBCCCVVV format
    var ev: Int?                        // End verse for ranges (optional)
    var commentary: AnnotatedTextField  // Note content
    var footnotes: [UserNotesFootnote]?
    var lastModified: Int?

    /// Computed book number
    var book: Int { sv / 1_000_000 }

    /// Computed chapter number
    var chapter: Int { (sv % 1_000_000) / 1000 }

    /// Computed start verse number
    var verse: Int { sv % 1000 }

    /// Computed end verse number (nil if single verse)
    var endVerse: Int? {
        guard let ev = ev else { return nil }
        return ev % 1000
    }

    /// Get plain text content for searching
    var plainText: String {
        commentary.plainText
    }

    /// Build search text combining all text fields
    var searchText: String {
        var parts = [commentary.plainText]
        if let notes = footnotes {
            parts.append(contentsOf: notes.map { $0.plainText })
        }
        return parts.joined(separator: " ")
    }
}

/// Notes for a single chapter
struct UserNotesChapter: Codable {
    var chapter: Int
    var introduction: AnnotatedTextField?   // Chapter-level intro (verse 0)
    var verses: [UserNotesVerse]?
    var footnotes: [UserNotesFootnote]?     // Chapter-level footnotes

    /// Get all verse notes sorted by verse number
    var sortedVerses: [UserNotesVerse] {
        (verses ?? []).sorted { $0.sv < $1.sv }
    }

    /// Get verse note for specific verse
    func verse(_ verseNum: Int, inBook bookNum: Int) -> UserNotesVerse? {
        let targetSv = bookNum * 1_000_000 + chapter * 1000 + verseNum
        return verses?.first { $0.sv == targetSv }
    }

    /// Build search text for this chapter
    var searchText: String {
        var parts: [String] = []
        if let intro = introduction {
            parts.append(intro.plainText)
        }
        if let verses = verses {
            for verse in verses {
                parts.append(verse.searchText)
            }
        }
        if let notes = footnotes {
            parts.append(contentsOf: notes.map { $0.plainText })
        }
        return parts.joined(separator: " ")
    }
}

/// User notes for an entire book - matches notes_schema.json
struct UserNotesBook: Codable {
    var meta: UserNotesMeta
    var book: String                    // Book abbreviation (e.g., "Matt", "Gen")
    var bookNumber: Int                 // Canonical book number 1-66
    var chapters: [UserNotesChapter]
    var media: [MediaReference]?        // Embedded media files (v1.1)

    /// Get chapter notes by chapter number
    func chapter(_ chapterNum: Int) -> UserNotesChapter? {
        chapters.first { $0.chapter == chapterNum }
    }

    /// Get all chapters sorted by number
    var sortedChapters: [UserNotesChapter] {
        chapters.sorted { $0.chapter < $1.chapter }
    }
}

struct VerseRef: Codable, Equatable {
    var sv: Int      // Start verse
    var ev: Int?     // End verse (optional, for ranges)
}

// MARK: - Media Reference (Shared across module types)

/// Type of media (image or audio)
enum MediaType: String, Codable {
    case image
    case audio
}

/// Image alignment options for media display
enum MediaAlignment: String, Codable {
    case left
    case center
    case right
    case full
}

/// Reference to a media file (image or audio) - shared across commentary, dictionary, notes
/// Mirrors DevotionalMediaReference for consistency across module types
struct MediaReference: Codable, Identifiable, Equatable {
    var id: String
    var type: MediaType
    var filename: String
    var mimeType: String
    var size: Int?
    var width: Int?              // Images only
    var height: Int?             // Images only
    var duration: Double?        // Audio only (seconds)
    var waveform: [Float]?       // Audio only (normalized 0-1 samples)
    var transcription: String?   // Audio only (speech-to-text)
    var alt: String?             // Images only (accessibility)
    var caption: String?         // Optional caption text
    var created: Int?            // Unix timestamp

    init(
        id: String = UUID().uuidString,
        type: MediaType,
        filename: String,
        mimeType: String,
        size: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        duration: Double? = nil,
        waveform: [Float]? = nil,
        transcription: String? = nil,
        alt: String? = nil,
        caption: String? = nil,
        created: Int? = nil
    ) {
        self.id = id
        self.type = type
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.width = width
        self.height = height
        self.duration = duration
        self.waveform = waveform
        self.transcription = transcription
        self.alt = alt
        self.caption = caption
        self.created = created
    }
}

// MARK: - BDB Sense (separate from DictionarySense for BDB-specific format)

/// A single sense/definition for a BDB Hebrew lexicon entry
/// BDB uses a simpler format: id (number), def (with markers), references
struct BDBSense: Codable, Identifiable {
    var id: Int              // Sense number (1, 2, 3...)
    var def: String?         // Sense definition (with ⟦ref⟧, ⟨Strong's⟩, ⦃BDB⦄ markers)
    var references: [VerseRef]?  // Verse references for this sense
}

// MARK: - Commentary Annotation Types

/// Type of inline annotation within commentary text
enum CommentaryAnnotationType: String, Codable {
    case footnote       // Reference to a footnote
    case scripture      // Scripture reference (e.g., Matt 1:1)
    case strongs        // Strong's number reference
    case greek          // Greek text
    case hebrew         // Hebrew text
    case crossref       // Cross-reference
    case abbrev         // Abbreviation
    case page           // Page number marker
    case lexiconRef = "lexicon-ref"  // Cross-reference to another lexicon entry
    case bold           // Bold text
    case italic         // Italic text
    case emphasis       // Bold or italic, as its data's style says; italic when it says neither
    case media          // Embedded image or audio
}

/// Verse reference within a refs array (for discrete verse lists)
struct VerseRefData: Codable, Equatable {
    var sv: Int                     // Start verse ref (BBCCCVVV)
    var ev: Int?                    // End verse ref for ranges within the list
}

/// Data associated with a commentary annotation
struct CommentaryAnnotationData: Codable, Equatable {
    var sv: Int?                    // Start verse ref (BBCCCVVV) for scripture
    var ev: Int?                    // End verse ref for ranges
    var refs: [VerseRefData]?       // Array of discrete verse refs for comma-separated lists like '7:21, 28'
    var strongs: String?            // Strong's number (e.g., G1080, H1234)
    var transliteration: String?    // Transliteration of Greek/Hebrew
    var expansion: String?          // Expanded form of abbreviation
    var pageNum: String?            // Page number
    var lexiconId: String?          // Lexicon entry ID for lexicon-ref annotations (e.g., "BDB123", "G1234")
    var key: String?                // An entry's key, as a lexicon annotation may give it
    // Media annotation fields (v2.1)
    var mediaId: String?            // Reference to media item in top-level media array
    var mediaType: String?          // "image" or "audio"
    var caption: String?            // Optional caption for media
    var alignment: String?          // Image alignment: "left", "center", "right", "full"
    // Text kept in a legacy font encoding, as its source has it
    var unicode: String?            // What the span reads as
    var sourceEncoding: String?     // The encoding it is written in (e.g., "accordance-greek")
    var style: String?              // An emphasis's "bold" or "italic"
}

/// Inline annotation within commentary text
struct CommentaryAnnotation: Codable, Equatable {
    var type: CommentaryAnnotationType
    var start: Int                  // Character offset start position
    var end: Int                    // Character offset end position
    var id: String?                 // Reference ID (footnote number, strongs key, etc.)
    var text: String?               // The annotated text itself
    var implicit: Bool?             // True if implicit reference (e.g., 'v. 5') rather than explicit (e.g., 'Rom 10:5')
    var data: CommentaryAnnotationData?
}

extension CommentaryAnnotation {
    /// The passages a lexicon's scripture annotation opens, each its own: its
    /// own passage, then each of its list's (`data.refs`, as "7:21, 28" is
    /// written), once each, as core reads a lexicon's.
    var lexiconPassages: [(start: Int, end: Int?)] {
        var passages: [(start: Int, end: Int?)] = []
        if let start = data?.sv { passages.append((start, data?.ev)) }
        for reference in data?.refs ?? [] where !passages.contains(where: {
            $0.start == reference.sv && $0.end == reference.ev
        }) {
            passages.append((reference.sv, reference.ev))
        }
        return passages
    }

    /// The entry a lexicon reference opens: the first key it gives past a
    /// blank, its Strong's number or key before `lexiconId`, as core reads
    /// it, so an annotation's other key is still the one it opens.
    var lexiconTarget: String? {
        [data?.strongs, data?.key, data?.lexiconId, id].lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

/// Reference to a footnote, with position in clean text
struct FootnoteRef: Codable, Equatable {
    var id: String                  // Footnote ID (matches footnotes[].id)
    var offset: Int                 // Code-point offset in clean text
}

/// Text content with annotations - the core building block for rich commentary
struct AnnotatedText: Codable, Equatable {
    var text: String                // Plain text content (footnote numbers stripped for searchability)
    var annotations: [CommentaryAnnotation]?
    var footnoteRefs: [FootnoteRef]?

    enum CodingKeys: String, CodingKey {
        case text, annotations
        case footnoteRefs = "footnote_refs"
    }

    init(text: String = "", annotations: [CommentaryAnnotation]? = nil, footnoteRefs: [FootnoteRef]? = nil) {
        self.text = text
        self.annotations = annotations
        self.footnoteRefs = footnoteRefs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        // An annotation of a kind this version doesn't know is passed over:
        // failing, it took the whole text with it, and a dictionary entry
        // lost every sense.
        if var list = try? container.nestedUnkeyedContainer(forKey: .annotations) {
            var decoded: [CommentaryAnnotation] = []
            while !list.isAtEnd {
                if let annotation = try? list.decode(CommentaryAnnotation.self) {
                    decoded.append(annotation)
                } else if (try? list.decode(SkippedElement.self)) == nil {
                    break
                }
            }
            annotations = decoded
        } else {
            annotations = nil
        }
        footnoteRefs = try container.decodeIfPresent([FootnoteRef].self, forKey: .footnoteRefs)
        readEncodedSpans()
    }

    /// Reads past one element of a list without looking at it.
    private struct SkippedElement: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// A module keeps text set in a legacy font encoding as its source has it
    /// ("oJ lo/gos" for ὁ λόγος) and gives each such span its Unicode reading.
    /// It is read as that Unicode from here on, so the renderers, tap targets
    /// and search matches all have one text, and whatever follows a span moves
    /// with it. A span whose offsets don't land on its own text is left as
    /// written.
    private mutating func readEncodedSpans() {
        guard var annotations, annotations.contains(where: { $0.data?.sourceEncoding != nil }) else { return }
        let written = Array(text.unicodeScalars)
        var read: [Unicode.Scalar] = []
        read.reserveCapacity(written.count)
        var spans: [(start: Int, end: Int, readStart: Int, readEnd: Int)] = []
        var copied = 0

        for index in annotations.indices.sorted(by: { annotations[$0].start < annotations[$1].start }) {
            let annotation = annotations[index]
            guard annotation.data?.sourceEncoding != nil,
                  let unicode = annotation.data?.unicode, !unicode.isEmpty,
                  annotation.start >= copied, annotation.end > annotation.start, annotation.end <= written.count,
                  annotation.text?.unicodeScalars.elementsEqual(written[annotation.start..<annotation.end]) == true
            else { continue }
            read.append(contentsOf: written[copied..<annotation.start])
            let readStart = read.count
            read.append(contentsOf: unicode.unicodeScalars)
            spans.append((annotation.start, annotation.end, readStart, read.count))
            copied = annotation.end
            annotations[index].text = unicode
        }
        guard !spans.isEmpty else { return }
        read.append(contentsOf: written[copied...])

        // An offset inside a span falls at its start or end, so that whatever
        // it marks takes in the whole span.
        func readOffset(_ offset: Int, roundingUp: Bool) -> Int {
            var moved = offset
            for span in spans {
                if offset >= span.end {
                    moved = (offset - span.end).addingClamped(span.readEnd)
                } else if offset > span.start {
                    return roundingUp ? span.readEnd : span.readStart
                } else {
                    break
                }
            }
            return moved
        }

        for index in annotations.indices {
            annotations[index].start = readOffset(annotations[index].start, roundingUp: false)
            annotations[index].end = readOffset(annotations[index].end, roundingUp: true)
        }
        footnoteRefs = footnoteRefs?.map { FootnoteRef(id: $0.id, offset: readOffset($0.offset, roundingUp: true)) }
        self.annotations = annotations

        var readText = String.UnicodeScalarView()
        readText.append(contentsOf: read)
        text = String(readText)
    }
}

private extension Int {
    /// An annotation's offset moved along: one a module wrote far past its
    /// text stays far past it, rather than trapping as `+` would.
    func addingClamped(_ other: Int) -> Int {
        let (sum, overflowed) = addingReportingOverflow(other)
        return overflowed ? (other > 0 ? .max : .min) : sum
    }
}

extension AnnotatedText {
    /// Texts a module gives as a list, set one after another with a blank
    /// line between, their annotations and footnote markers moved along with
    /// them.
    static func joined(_ parts: [AnnotatedText], separator: String = "\n\n") -> AnnotatedText {
        var text = ""
        var annotations: [CommentaryAnnotation]?
        var footnoteRefs: [FootnoteRef]?
        for (index, part) in parts.enumerated() {
            if index > 0 { text += separator }
            // Offsets count scalars, which add up across a join as
            // characters needn't.
            let shift = text.unicodeScalars.count
            text += part.text
            if let partAnnotations = part.annotations {
                annotations = (annotations ?? []) + partAnnotations.map { annotation in
                    var moved = annotation
                    moved.start = moved.start.addingClamped(shift)
                    moved.end = moved.end.addingClamped(shift)
                    return moved
                }
            }
            if let partRefs = part.footnoteRefs {
                footnoteRefs = (footnoteRefs ?? []) + partRefs.map { FootnoteRef(id: $0.id, offset: $0.offset.addingClamped(shift)) }
            }
        }
        return AnnotatedText(text: text, annotations: annotations, footnoteRefs: footnoteRefs)
    }

    /// Where one annotation falls in the text. For all of a text's, make one
    /// `AnnotationPlaces`: this reads the whole text on each call.
    func nsRange(of annotation: CommentaryAnnotation, byText: Bool = false) -> NSRange? {
        AnnotationPlaces(text).nsRange(of: annotation, byText: byText)
    }
}

/// Where a text's annotations fall in it, the text read once for all of them.
/// A long BDB entry has 40,000 letters and 3,000 links, and reading it again
/// for each link takes seconds.
struct AnnotationPlaces {
    private let offsets: LampVerseOffsets
    private let string: NSString

    #if DEBUG
    /// For a test to count the texts read.
    @TaskLocal static var reading: (@Sendable () -> Void)?
    /// For a test to count the searches for a shifted annotation's words.
    @TaskLocal static var searching: (@Sendable () -> Void)?
    #endif

    init(_ text: String) {
        #if DEBUG
        Self.reading?()
        #endif
        offsets = LampVerseOffsets(text)
        string = text as NSString
    }

    /// An annotation's offsets count Unicode scalars. With `byText`, a
    /// stretch that doesn't read as the annotation's own `text` gives way to
    /// the place nearest it where that text does appear, as core reads a
    /// dictionary: offsets counted another way drift across pointed Hebrew,
    /// and the words still find their place.
    func nsRange(of annotation: CommentaryAnnotation, byText: Bool = false) -> NSRange? {
        // Code points, a range inside a letter taking the whole letter
        var given: NSRange?
        if annotation.start >= 0, annotation.start < annotation.end, annotation.end <= offsets.scalarCount {
            given = offsets.utf16Range(fromScalar: annotation.start, to: annotation.end)
        }
        guard byText, let expected = annotation.text, !expected.isEmpty else { return given }
        if let given, string.substring(with: given) == expected { return given }

        // The last place at or before it, then the first after it that is
        // nearer: a label printed hundreds of times is looked for no further.
        let anchor = given?.location ?? min(max(annotation.start, 0), string.length)
        let length = (expected as NSString).length
        let before = search(for: expected, from: 0, to: anchor + length, options: [.literal, .backwards])
        let reach = before.map { 2 * anchor - $0.location - 1 } ?? string.length
        let after = search(for: expected, from: anchor + 1, to: reach + length, options: .literal)
        return after ?? before ?? given
    }

    private func search(for words: String, from start: Int, to end: Int, options: NSString.CompareOptions) -> NSRange? {
        let end = min(end, string.length)
        guard start < end else { return nil }
        #if DEBUG
        Self.searching?()
        #endif
        let found = string.range(of: words, options: options, range: NSRange(location: start, length: end - start))
        return found.location == NSNotFound ? nil : found
    }
}

extension CommentaryAnnotation {
    /// An emphasis set bold; any other is italic.
    var isBoldEmphasis: Bool {
        data?.style == "bold"
    }
}

// MARK: - Flexible Text Field (Dictionary v2.0)

/// A text field that can be either a plain string or annotated text
/// This enables backwards compatibility with v1.0 dictionaries while supporting v2.0 annotations
enum FlexibleTextField: Codable {
    case plain(String)
    case annotated(AnnotatedText)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        // Try decoding as AnnotatedText first (object with "text" key)
        if let annotated = try? container.decode(AnnotatedText.self) {
            self = .annotated(annotated)
            return
        }

        // A list of them: set as one, a blank line between each
        if let parts = try? container.decode([AnnotatedText].self), !parts.isEmpty {
            self = .annotated(.joined(parts))
            return
        }

        // Fall back to plain string
        let text = try container.decode(String.self)
        self = .plain(text)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .plain(let text):
            try container.encode(text)
        case .annotated(let annotatedText):
            try container.encode(annotatedText)
        }
    }

    /// Extract plain text for display or search indexing
    var plainText: String {
        switch self {
        case .plain(let text):
            return text
        case .annotated(let annotated):
            return annotated.text
        }
    }

    /// Get as AnnotatedText (converts plain to annotated if needed)
    var asAnnotatedText: AnnotatedText {
        switch self {
        case .plain(let text):
            return AnnotatedText(text: text, annotations: nil, footnoteRefs: nil)
        case .annotated(let annotated):
            return annotated
        }
    }

    /// Check if this contains annotations
    var hasAnnotations: Bool {
        switch self {
        case .plain:
            return false
        case .annotated(let at):
            return at.annotations?.isEmpty == false
        }
    }
}

/// A footnote with its content
struct CommentaryFootnote: Codable, Identifiable {
    var id: String                  // Footnote identifier (typically a number)
    var content: AnnotatedText
}

/// Abbreviation entry for commentary
struct CommentaryAbbreviation: Codable {
    var abbrev: String
    var expansion: String
    var category: String?           // publication, bible, apocrypha, etc.
}

// MARK: - Commentary Database Records

/// Unit type for commentary content
enum CommentaryUnitType: String, Codable {
    case section
    case pericope
    case verse
}

/// Series-level metadata for a commentary series (e.g., NICNT, NIGTC)
/// Matches the commentary_series table in bundled_modules.db
struct CommentarySeries: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "commentary_series"

    var id: String                      // Series identifier (e.g., "nicnt", "nigtc")
    var name: String                    // Full series name
    var abbreviation: String            // Short abbreviation
    var seriesDescription: String?      // Brief description
    var editor: String?                 // Series editor
    var publisher: String?              // Publisher name
    var testament: String?              // "OT", "NT", or "both"
    var language: String?               // Language code
    var website: String?                // Publisher/series website
    var editorPrefaceJson: String?      // Editor's preface as AnnotatedText JSON
    var introductionJson: String?       // Series introduction as AnnotatedText JSON
    var abbreviationsJson: String?      // Series-wide abbreviations JSON array
    var bibliographyJson: String?       // Series bibliography JSON array
    var volumesJson: String?            // List of volumes in series JSON array

    enum CodingKeys: String, CodingKey {
        case id, name, abbreviation, editor, publisher, testament, language, website
        case seriesDescription = "description"
        case editorPrefaceJson = "editor_preface_json"
        case introductionJson = "introduction_json"
        case abbreviationsJson = "abbreviations_json"
        case bibliographyJson = "bibliography_json"
        case volumesJson = "volumes_json"
    }

    init(
        id: String,
        name: String,
        abbreviation: String,
        seriesDescription: String? = nil,
        editor: String? = nil,
        publisher: String? = nil,
        testament: String? = nil,
        language: String? = nil,
        website: String? = nil,
        editorPreface: AnnotatedText? = nil,
        introduction: AnnotatedText? = nil,
        abbreviations: [CommentaryAbbreviation]? = nil,
        bibliography: [BibliographyEntry]? = nil,
        volumes: [CommentarySeriesVolume]? = nil
    ) {
        self.id = id
        self.name = name
        self.abbreviation = abbreviation
        self.seriesDescription = seriesDescription
        self.editor = editor
        self.publisher = publisher
        self.testament = testament
        self.language = language
        self.website = website
        self.editorPrefaceJson = editorPreface.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.introductionJson = introduction.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.abbreviationsJson = abbreviations.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.bibliographyJson = bibliography.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.volumesJson = volumes.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Computed Properties

    var editorPreface: AnnotatedText? {
        guard let json = editorPrefaceJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnnotatedText.self, from: data)
    }

    var introduction: AnnotatedText? {
        guard let json = introductionJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnnotatedText.self, from: data)
    }

    var abbreviations: [CommentaryAbbreviation]? {
        guard let json = abbreviationsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([CommentaryAbbreviation].self, from: data)
    }

    var bibliography: [BibliographyEntry]? {
        guard let json = bibliographyJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([BibliographyEntry].self, from: data)
    }

    var volumes: [CommentarySeriesVolume]? {
        guard let json = volumesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([CommentarySeriesVolume].self, from: data)
    }
}

/// Volume info in a commentary series
struct CommentarySeriesVolume: Codable {
    var bookNumber: Int?        // Bible book number if single book
    var title: String?          // Volume title
    var author: String?         // Volume author
    var year: Int?              // Publication year
    var isbn: String?           // ISBN
}

/// Series metadata for standalone commentary module files (.lamp)
/// This is read from the series_meta table in standalone user commentary modules
struct CommentarySeriesMeta: Codable, FetchableRecord {
    static let databaseTableName = "series_meta"

    var id: String                      // Series identifier
    var name: String                    // Full series name
    var abbreviation: String            // Short abbreviation
    var seriesDescription: String?      // Brief description
    var editor: String?                 // Series editor
    var publisher: String?              // Publisher name
    var testament: String?              // "OT", "NT", or "both"
    var language: String?               // Language code
    var website: String?                // Publisher/series website
    var editorPrefaceJson: String?      // Editor's preface as AnnotatedText JSON
    var introductionJson: String?       // Series introduction as AnnotatedText JSON
    var abbreviationsJson: String?      // Series-wide abbreviations JSON array
    var bibliographyJson: String?       // Series bibliography JSON array
    var volumesJson: String?            // List of volumes in series JSON array

    enum CodingKeys: String, CodingKey {
        case id, name, abbreviation, editor, publisher, testament, language, website
        case seriesDescription = "description"
        case editorPrefaceJson = "editor_preface_json"
        case introductionJson = "introduction_json"
        case abbreviationsJson = "abbreviations_json"
        case bibliographyJson = "bibliography_json"
        case volumesJson = "volumes_json"
    }

    /// Convert to CommentarySeries for unified handling
    func toCommentarySeries() -> CommentarySeries {
        var series = CommentarySeries(id: id, name: name, abbreviation: abbreviation)
        series.seriesDescription = seriesDescription
        series.editor = editor
        series.publisher = publisher
        series.testament = testament
        series.language = language
        series.website = website
        series.editorPrefaceJson = editorPrefaceJson
        series.introductionJson = introductionJson
        series.abbreviationsJson = abbreviationsJson
        series.bibliographyJson = bibliographyJson
        series.volumesJson = volumesJson
        return series
    }
}

/// Book-level metadata for a commentary book
struct CommentaryBook: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "commentary_books"

    var id: String                  // module_id:book_number
    var moduleId: String
    var bookNumber: Int             // 1-66
    var seriesFull: String?         // Full series name (e.g., "New International Commentary")
    var seriesAbbrev: String?       // Abbreviated series name (e.g., "NIC")
    var title: String?
    var author: String?
    var editor: String?
    var publisher: String?
    var year: Int?
    var abbreviationsJson: String?  // [{abbrev, expansion, category}]
    var frontMatterJson: String?    // {dedication, editorPreface, authorPreface, introduction, bibliography}
    var indicesJson: String?        // {subjects, authors, scriptures, greekWords, hebrewWords}

    enum CodingKeys: String, CodingKey {
        case id, title, author, editor, publisher, year
        case moduleId = "module_id"
        case bookNumber = "book_number"
        case seriesFull = "series_full"
        case seriesAbbrev = "series_abbrev"
        case abbreviationsJson = "abbreviations_json"
        case frontMatterJson = "front_matter_json"
        case indicesJson = "indices_json"
    }

    init(
        id: String? = nil,
        moduleId: String,
        bookNumber: Int,
        seriesFull: String? = nil,
        seriesAbbrev: String? = nil,
        title: String? = nil,
        author: String? = nil,
        editor: String? = nil,
        publisher: String? = nil,
        year: Int? = nil,
        abbreviations: [CommentaryAbbreviation]? = nil,
        frontMatter: CommentaryFrontMatter? = nil,
        indices: CommentaryIndices? = nil
    ) {
        self.id = id ?? "\(moduleId):\(bookNumber)"
        self.moduleId = moduleId
        self.bookNumber = bookNumber
        self.seriesFull = seriesFull
        self.seriesAbbrev = seriesAbbrev
        self.title = title
        self.author = author
        self.editor = editor
        self.publisher = publisher
        self.year = year
        self.abbreviationsJson = abbreviations.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.frontMatterJson = frontMatter.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.indicesJson = indices.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Computed Properties

    var abbreviations: [CommentaryAbbreviation]? {
        guard let json = abbreviationsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([CommentaryAbbreviation].self, from: data)
    }

    var frontMatter: CommentaryFrontMatter? {
        guard let json = frontMatterJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CommentaryFrontMatter.self, from: data)
    }

    var indices: CommentaryIndices? {
        guard let json = indicesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CommentaryIndices.self, from: data)
    }
}

/// A content unit in commentary (section, pericope, or verse)
struct CommentaryUnit: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "commentary_units"

    var id: String                  // module_id:book:type:identifier
    var moduleId: String
    var book: Int
    var chapter: Int?               // NULL for book-level content
    var sv: Int                     // Start verse (BBCCCVVV)
    var ev: Int?                    // End verse (BBCCCVVV), NULL if single verse
    var unitType: String            // 'section', 'pericope', 'verse'
    var level: Int                  // Nesting level for sections (1=top)
    var parentId: String?           // Parent section/pericope ID
    var title: String?
    var suffix: String?             // For partial verses: 'a', 'b'
    var introductionJson: String?   // AnnotatedText JSON
    var translationJson: String?    // AnnotatedText JSON
    var commentaryJson: String?     // AnnotatedText JSON
    var footnotesJson: String?      // [{id, content: AnnotatedText}]
    var searchText: String          // Plain text for FTS (all fields combined)
    var orderIndex: Int             // Ordering within parent

    enum CodingKeys: String, CodingKey {
        case id, book, chapter, sv, ev, level, title, suffix
        case moduleId = "module_id"
        case unitType = "unit_type"
        case parentId = "parent_id"
        case introductionJson = "introduction_json"
        case translationJson = "translation_json"
        case commentaryJson = "commentary_json"
        case footnotesJson = "footnotes_json"
        case searchText = "search_text"
        case orderIndex = "order_index"
    }

    init(
        id: String? = nil,
        moduleId: String,
        book: Int,
        chapter: Int? = nil,
        sv: Int,
        ev: Int? = nil,
        unitType: CommentaryUnitType,
        level: Int = 1,
        parentId: String? = nil,
        title: String? = nil,
        suffix: String? = nil,
        introduction: AnnotatedText? = nil,
        translation: AnnotatedText? = nil,
        commentary: AnnotatedText? = nil,
        footnotes: [CommentaryFootnote]? = nil,
        orderIndex: Int = 0
    ) {
        let typeStr = unitType.rawValue
        self.id = id ?? "\(moduleId):\(book):\(typeStr):\(sv)"
        self.moduleId = moduleId
        self.book = book
        self.chapter = chapter
        self.sv = sv
        self.ev = ev
        self.unitType = typeStr
        self.level = level
        self.parentId = parentId
        self.title = title
        self.suffix = suffix
        self.introductionJson = introduction.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.translationJson = translation.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.commentaryJson = commentary.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.footnotesJson = footnotes.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.orderIndex = orderIndex

        // Build search text from all text fields
        var searchParts: [String] = []
        if let t = title { searchParts.append(t) }
        if let intro = introduction { searchParts.append(intro.text) }
        if let trans = translation { searchParts.append(trans.text) }
        if let comm = commentary { searchParts.append(comm.text) }
        if let notes = footnotes {
            for note in notes {
                searchParts.append(note.content.text)
            }
        }
        self.searchText = searchParts.joined(separator: " ")
    }

    // MARK: - Computed Properties

    var type: CommentaryUnitType {
        CommentaryUnitType(rawValue: unitType) ?? .verse
    }

    var introduction: AnnotatedText? {
        guard let json = introductionJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnnotatedText.self, from: data)
    }

    var translation: AnnotatedText? {
        guard let json = translationJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnnotatedText.self, from: data)
    }

    var commentary: AnnotatedText? {
        guard let json = commentaryJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnnotatedText.self, from: data)
    }

    var footnotes: [CommentaryFootnote]? {
        guard let json = footnotesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([CommentaryFootnote].self, from: data)
    }

    /// Verse for display (computed from sv)
    var verse: Int {
        sv % 1000
    }
}

// MARK: - Commentary Front Matter

struct CommentaryFrontMatter: Codable {
    var dedication: String?
    var editorPreface: AnnotatedText?
    var authorPreface: AnnotatedText?
    var introduction: AnnotatedText?
    var bibliography: [BibliographyEntry]?
}

// MARK: - Commentary Indices

struct CommentaryIndices: Codable {
    var subjects: [String: [String]]?       // Subject -> [references]
    var authors: [String: [String]]?        // Author -> [references]
    var scriptures: [String: [String]]?     // Scripture -> [references]
    var greekWords: [String: [String]]?     // Greek word -> [references]
    var hebrewWords: [String: [String]]?    // Hebrew word -> [references]
}

// MARK: - Commentary JSON File Structures (for import)

/// Metadata for commentary module file
struct CommentaryFileMeta: Codable {
    var schemaVersion: String
    var seriesFull: String      // Full series name (e.g., "New International Commentary")
    var seriesAbbrev: String    // Abbreviated series name (e.g., "NIC")
    var title: String
    var author: String?
    var editor: String?
    var publisher: String?
    var year: Int?
    var isbn: String?
}

/// Commentary for a verse or verse range (in JSON file)
struct VerseCommentaryFile: Codable {
    var sv: Int                     // Start verse in BBCCCVVV format
    var ev: Int?                    // End verse (optional, for verse ranges)
    var suffix: String?             // For partial verses like 'a', 'b'
    var translation: AnnotatedText?
    var commentary: AnnotatedText?
    var footnotes: [CommentaryFootnote]?
}

/// A pericope unit in JSON file
struct PericopeFile: Codable {
    var id: String                  // Pericope identifier like '1:1-17'
    var title: String?
    var sv: Int?                    // Start verse of pericope
    var ev: Int?                    // End verse of pericope
    var introduction: AnnotatedText?
    var translation: AnnotatedText?
    var verses: [VerseCommentaryFile]?
    var footnotes: [CommentaryFootnote]?
}

/// A section in JSON file (can be nested)
struct SectionFile: Codable {
    var id: String
    var title: String
    var level: Int?                 // Nesting level (1=top, 2=sub, etc.)
    var sv: Int?                    // Start verse of section
    var ev: Int?                    // End verse of section
    var introduction: AnnotatedText?
    var subsections: [SectionFile]?
    var pericopae: [PericopeFile]?
}

/// Commentary for a chapter in JSON file
struct ChapterCommentaryFile: Codable {
    var chapter: Int
    var introduction: AnnotatedText?
    var sections: [SectionFile]?
    var pericopae: [PericopeFile]?
    var verses: [VerseCommentaryFile]?
    var footnotes: [CommentaryFootnote]?
}

/// Bibliography entry in front matter
struct BibliographyEntry: Codable {
    var subsection: String?
    var content: AnnotatedText
}

/// Front matter in JSON file
struct FrontMatterFile: Codable {
    var dedication: String?
    var editorPreface: AnnotatedText?
    var authorPreface: AnnotatedText?
    var introduction: AnnotatedText?
    var bibliography: [BibliographyEntry]?
}

/// Indices in JSON file
struct IndicesFile: Codable {
    var subjects: [String: [String]]?
    var authors: [String: [String]]?
    var scriptures: [String: [String]]?
    var greekWords: [String: [String]]?
    var hebrewWords: [String: [String]]?
}

/// Complete commentary book file (per-book JSON format)
struct CommentaryBookFile: Codable {
    var meta: CommentaryFileMeta
    var book: String                // Bible book abbreviation (e.g., Matt, Gen)
    var bookNumber: Int
    var abbreviations: [CommentaryAbbreviation]?
    var frontMatter: FrontMatterFile?
    var chapters: [ChapterCommentaryFile]
    var indices: IndicesFile?
    var media: [MediaReference]?    // Embedded media files (v2.1)
}

// MARK: - Translation GRDB Models

/// Type of annotation within verse text
enum VerseAnnotationType: String, Codable {
    case strongs            // Strong's number link (H1234, G5678)
    case footnote           // Translation note marker
    case redLetter = "red-letter"   // Words of Christ
    case added              // Words added for clarity (KJV italics)
    case divineName = "divine-name" // YHWH/LORD
    case selah              // Psalm marker
    case variant            // Manuscript variant
}

/// Data associated with a verse annotation
struct VerseAnnotationData: Codable {
    var strongs: String?        // Strong's number (e.g., "G1080", "H1234")
    var morphology: String?     // Morphology code (e.g., "V-PAI-3S")
    var lemma: String?          // Original language lemma
    var gloss: String?          // The word's English in this verse (TAHOT, TAGNT)
    var subKey: String?         // Lettered numbers, comma-aligned with `strongs` (H1254A); case kept

    enum CodingKeys: String, CodingKey {
        case strongs, morphology, lemma, gloss, subKey
    }
}

extension VerseAnnotationData {
    /// The older fields as before; the newer `gloss` and `subKey` leniently,
    /// so one malformed tag doesn't lose the verse's every annotation.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        strongs = try container.decodeIfPresent(String.self, forKey: .strongs)
        morphology = try container.decodeIfPresent(String.self, forKey: .morphology)
        lemma = try container.decodeIfPresent(String.self, forKey: .lemma)
        gloss = (try? container.decodeIfPresent(String.self, forKey: .gloss)) ?? nil
        subKey = (try? container.decodeIfPresent(String.self, forKey: .subKey)) ?? nil
    }
}

/// Inline annotation within verse text. `start` and `end` count code points
/// (Unicode scalars), as core's collector writes them: place them through
/// `LampVerseOffsets`, never by Character.
struct VerseAnnotation: Codable {
    var type: VerseAnnotationType
    var start: Int              // Code-point offset where the words start in clean text
    var end: Int                // Code-point offset where they end
    var text: String?           // The annotated text itself
    var data: VerseAnnotationData?

    var readerAnnotation: LampVerseAnnotation {
        LampVerseAnnotation(
            kind: type.rawValue, startOffset: start, endOffset: end, text: text,
            strongs: data?.strongs, morphology: data?.morphology, lemma: data?.lemma,
            gloss: data?.gloss, subKey: data?.subKey
        )
    }
}

/// Footnote for a verse
struct VerseFootnote: Codable, Identifiable {
    var id: String
    var type: String?           // "translation", "manuscript", "alternate", "explanation"
    var content: FlexibleTextField

    /// Plain text content for searching
    var plainText: String {
        content.plainText
    }
}

/// Reference to a footnote with position in clean text
struct VerseFootnoteRef: Codable {
    var id: String              // Matches footnote.id
    var offset: Int             // Code-point offset in clean text
}

/// Poetry formatting for a verse. Decoded by name: a verse's `lines`, where
/// each of its lines begins, are read through core instead
/// (`TranslationVerse.poetryLines`).
struct VersePoetry: Codable {
    var indent: Int?            // Indent level (1, 2, etc.)
    var stanzaBreak: Bool?      // Stanza break before verse
}

/// Source texts used for translation
struct TranslationSourceTexts: Codable {
    var ot: [String]?           // OT source texts (e.g., ["Masoretic Text", "Dead Sea Scrolls"])
    var nt: [String]?           // NT source texts (e.g., ["Nestle-Aland 28", "Textus Receptus"])
}

/// Features available in a translation
struct TranslationFeatures: Codable {
    var strongs: Bool?
    var morphology: Bool?
    var redLetter: Bool?
    var footnotes: Bool?
    var sectionHeadings: Bool?
    var poetry: Bool?
    var paragraphs: Bool?
}

// MARK: - Translation Module (GRDB Record)

/// Translation metadata record for the translations table
struct TranslationModule: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "translations"

    var id: String                      // Unique identifier (e.g., "KJV", "ESV")
    var name: String                    // Full translation name
    var abbreviation: String            // Short abbreviation
    var translationDescription: String? // Brief description
    var language: String                // ISO 639-1 language code
    var languageName: String?           // Human-readable language name
    var textDirection: String           // "ltr" or "rtl"
    var translationPhilosophy: String?  // "formal", "dynamic", "paraphrase", etc.
    var year: Int?                      // Publication year
    var publisher: String?
    var copyright: String?
    var copyrightYear: Int?
    var license: String?
    var sourceTextsJson: String?        // JSON: TranslationSourceTexts
    var featuresJson: String?           // JSON: TranslationFeatures
    var versification: String           // "standard", "lxx", "vulgate", "orthodox"
    var filePath: String?               // For sync tracking
    var fileHash: String?               // For change detection
    var lastSynced: Int?                // Unix timestamp
    var isBundled: Bool                 // true for bundled, false for user-imported
    var createdAt: Int?
    var updatedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, abbreviation, language, year, publisher, copyright, license, versification
        case translationDescription = "description"
        case languageName = "language_name"
        case textDirection = "text_direction"
        case translationPhilosophy = "translation_philosophy"
        case copyrightYear = "copyright_year"
        case sourceTextsJson = "source_texts_json"
        case featuresJson = "features_json"
        case filePath = "file_path"
        case fileHash = "file_hash"
        case lastSynced = "last_synced"
        case isBundled = "is_bundled"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(
        id: String,
        name: String,
        abbreviation: String,
        translationDescription: String? = nil,
        language: String,
        languageName: String? = nil,
        textDirection: String = "ltr",
        translationPhilosophy: String? = nil,
        year: Int? = nil,
        publisher: String? = nil,
        copyright: String? = nil,
        copyrightYear: Int? = nil,
        license: String? = nil,
        sourceTexts: TranslationSourceTexts? = nil,
        features: TranslationFeatures? = nil,
        versification: String = "standard",
        filePath: String? = nil,
        fileHash: String? = nil,
        lastSynced: Int? = nil,
        isBundled: Bool = false,
        createdAt: Int? = nil,
        updatedAt: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.abbreviation = abbreviation
        self.translationDescription = translationDescription
        self.language = language
        self.languageName = languageName
        self.textDirection = textDirection
        self.translationPhilosophy = translationPhilosophy
        self.year = year
        self.publisher = publisher
        self.copyright = copyright
        self.copyrightYear = copyrightYear
        self.license = license
        self.sourceTextsJson = sourceTexts.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.featuresJson = features.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.versification = versification
        self.filePath = filePath
        self.fileHash = fileHash
        self.lastSynced = lastSynced
        self.isBundled = isBundled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    // MARK: - Computed Properties

    var sourceTexts: TranslationSourceTexts? {
        guard let json = sourceTextsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TranslationSourceTexts.self, from: data)
    }

    var features: TranslationFeatures? {
        guard let json = featuresJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TranslationFeatures.self, from: data)
    }

    var isRTL: Bool { textDirection == "rtl" }

    // MARK: - Database Encoding

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["name"] = name
        container["abbreviation"] = abbreviation
        container["description"] = translationDescription
        container["language"] = language
        container["language_name"] = languageName
        container["text_direction"] = textDirection
        container["translation_philosophy"] = translationPhilosophy
        container["year"] = year
        container["publisher"] = publisher
        container["copyright"] = copyright
        container["copyright_year"] = copyrightYear
        container["license"] = license
        container["source_texts_json"] = sourceTextsJson
        container["features_json"] = featuresJson
        container["versification"] = versification
        container["file_path"] = filePath
        container["file_hash"] = fileHash
        container["last_synced"] = lastSynced
        container["is_bundled"] = isBundled ? 1 : 0
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
    }

    init(row: Row) throws {
        id = try row.translationValue(column: "id")
        name = try row.translationValue(column: "name")
        abbreviation = try row.translationValue(column: "abbreviation")
        translationDescription = row.optionalTranslationValue(column: "description")
        language = try row.translationValue(column: "language")
        languageName = row.optionalTranslationValue(column: "language_name")
        textDirection = row.optionalTranslationValue(column: "text_direction") ?? "ltr"
        translationPhilosophy = row.optionalTranslationValue(column: "translation_philosophy")
        year = row.optionalTranslationValue(column: "year")
        publisher = row.optionalTranslationValue(column: "publisher")
        copyright = row.optionalTranslationValue(column: "copyright")
        copyrightYear = row.optionalTranslationValue(column: "copyright_year")
        license = row.optionalTranslationValue(column: "license")
        sourceTextsJson = row.optionalTranslationValue(column: "source_texts_json")
        featuresJson = row.optionalTranslationValue(column: "features_json")
        versification = row.optionalTranslationValue(column: "versification") ?? "standard"
        filePath = row.optionalTranslationValue(column: "file_path")
        fileHash = row.optionalTranslationValue(column: "file_hash")
        lastSynced = row.optionalTranslationValue(column: "last_synced")
        isBundled = try row.translationValue(Int.self, column: "is_bundled") == 1
        createdAt = row.optionalTranslationValue(column: "created_at")
        updatedAt = row.optionalTranslationValue(column: "updated_at")
    }
}

// MARK: - Translation Book (GRDB Record)

/// Book metadata within a translation
struct TranslationBook: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "translation_books"

    var id: String                      // "{translation_id}:{book_number}"
    var translationId: String
    var bookNumber: Int                 // 1-66
    var bookId: String                  // Abbreviation (e.g., "Gen", "Matt")
    var name: String                    // Full name (e.g., "Genesis", "Matthew")
    var testament: String               // "OT" or "NT"
    var chapterCount: Int               // Number of chapters in this book

    enum CodingKeys: String, CodingKey {
        case id, name, testament
        case translationId = "translation_id"
        case bookNumber = "book_number"
        case bookId = "book_id"
        case chapterCount = "chapter_count"
    }

    init(
        translationId: String,
        bookNumber: Int,
        bookId: String,
        name: String,
        testament: String,
        chapterCount: Int
    ) {
        self.id = "\(translationId):\(bookNumber)"
        self.translationId = translationId
        self.bookNumber = bookNumber
        self.bookId = bookId
        self.name = name
        self.testament = testament
        self.chapterCount = chapterCount
    }

    init(row: Row) throws {
        id = try row.translationValue(column: "id")
        translationId = try row.translationValue(column: "translation_id")
        bookNumber = try row.translationValue(column: "book_number")
        bookId = try row.translationValue(column: "book_id")
        name = try row.translationValue(column: "name")
        testament = try row.translationValue(column: "testament")
        chapterCount = try row.translationValue(column: "chapter_count")
    }
}

// MARK: - Verse Range Stats

/// Cheap summary of a verse range: enough to size a reading without paying for
/// the per-verse annotation/footnote/poetry JSON that a full row fetch drags in.
struct VerseRangeStats {
    let wordCount: Int
    /// Verse counts per chapter, ordered by chapter.
    let chapterVerseCounts: [Int]
    /// Book number of the first verse in the range, if any.
    let firstBook: Int?
    /// Whether these numbers came from a database that could actually be read.
    ///
    /// A range can legitimately hold no verses — the chosen translation may not
    /// cover it — and that is indistinguishable from a translation database
    /// that was not ready yet unless the two are kept apart. Callers that cache
    /// or display these numbers must not treat an unresolved zero as an answer.
    let isResolved: Bool

    /// No answer: the database could not be read. Distinct from a resolved
    /// range that holds no verses, which reports `isResolved == true`.
    static let unresolved = VerseRangeStats(
        wordCount: 0,
        chapterVerseCounts: [],
        firstBook: nil,
        isResolved: false
    )

    var verseCount: Int { chapterVerseCounts.reduce(0, +) }

    /// Reads only `book`, `chapter` and `text` for the range.
    static func fetch(_ db: Database, translationId: String, startRef: Int, endRef: Int) throws -> VerseRangeStats {
        var wordCount = 0
        var firstBook: Int?
        // Chapters arrive in `ref` order, so tally them in encounter order
        // rather than sorting a dictionary afterwards.
        var chapterVerseCounts: [Int] = []
        var currentChapter: Int?

        let cursor = try Row.fetchCursor(db, sql: """
            SELECT book, chapter, text
            FROM translation_verses
            WHERE translation_id = ? AND ref >= ? AND ref <= ?
            ORDER BY ref
            """, arguments: [translationId, startRef, endRef])

        while let row = try cursor.next() {
            let book: Int = try row.translationValue(column: "book")
            let chapter: Int = try row.translationValue(column: "chapter")
            let text: String = try row.translationValue(column: "text")

            if firstBook == nil { firstBook = book }

            if currentChapter != chapter {
                currentChapter = chapter
                chapterVerseCounts.append(1)
            } else {
                chapterVerseCounts[chapterVerseCounts.count - 1] += 1
            }

            wordCount += countWords(source: text)
        }

        return VerseRangeStats(
            wordCount: wordCount,
            chapterVerseCounts: chapterVerseCounts,
            firstBook: firstBook,
            isResolved: true
        )
    }
}

// MARK: - Translation Verse (GRDB Record)

/// A single verse in a translation
struct TranslationVerse: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "translation_verses"

    var id: Int64?                      // Auto-increment rowid for FTS
    var translationId: String
    var ref: Int                        // BBCCCVVV format (e.g., 40001001 = Matt 1:1)
    var book: Int                       // Book number 1-66
    var chapter: Int                    // Chapter number
    var verse: Int                      // Verse number
    var text: String                    // Clean searchable text
    var annotationsJson: String?        // JSON array of VerseAnnotation
    var footnotesJson: String?          // JSON array of VerseFootnote
    var footnoteRefsJson: String?       // JSON array of VerseFootnoteRef
    var paragraph: Bool                 // True if starts a new paragraph
    var poetryJson: String?             // JSON: VersePoetry
    /// The verse's cross-references as stored (`cross_references_json`, in
    /// core's `LampVerseCrossReferences` shape), for core's
    /// `LampVerseApparatus.decode`. Read only where stored as text
    /// (`storedCrossReferences`): nil for none, and for a row without the
    /// column, as the bundled database's are.
    var crossReferencesJson: String?

    enum CodingKeys: String, CodingKey {
        case id, ref, book, chapter, verse, text, paragraph
        case translationId = "translation_id"
        case annotationsJson = "annotations_json"
        case footnotesJson = "footnotes_json"
        case footnoteRefsJson = "footnote_refs_json"
        case poetryJson = "poetry_json"
        case crossReferencesJson = "cross_references_json"
    }

    init(
        id: Int64? = nil,
        translationId: String,
        ref: Int,
        book: Int,
        chapter: Int,
        verse: Int,
        text: String,
        annotations: [VerseAnnotation]? = nil,
        footnotes: [VerseFootnote]? = nil,
        footnoteRefs: [VerseFootnoteRef]? = nil,
        paragraph: Bool = false,
        poetry: VersePoetry? = nil,
        crossReferencesJson: String? = nil
    ) {
        self.id = id
        self.translationId = translationId
        self.ref = ref
        self.book = book
        self.chapter = chapter
        self.verse = verse
        self.text = text
        self.crossReferencesJson = crossReferencesJson
        self.annotationsJson = annotations.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.footnotesJson = footnotes.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.footnoteRefsJson = footnoteRefs.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.paragraph = paragraph
        self.poetryJson = poetry.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Computed Properties

    var annotations: [VerseAnnotation]? {
        guard let json = annotationsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([VerseAnnotation].self, from: data)
    }

    var footnotes: [VerseFootnote]? {
        guard let json = footnotesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([VerseFootnote].self, from: data)
    }

    var footnoteRefs: [VerseFootnoteRef]? {
        guard let json = footnoteRefsJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([VerseFootnoteRef].self, from: data)
    }

    var poetry: VersePoetry? {
        guard let json = poetryJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(VersePoetry.self, from: data)
    }

    /// Where the verse's poetry lines begin, read through core as every
    /// reader reads them (`LampVerseLines.lines(fromJSON:)`), and only where
    /// they can be drawn over the verse's text (`LampVerseLines.usable`); nil
    /// otherwise, when the verse is drawn by its `poetry.indent` alone, as
    /// before lines. `VersePoetry` passes over them.
    var poetryLines: [LampVerseLine]? {
        guard let json = poetryJson, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lines = LampVerseLines.lines(fromJSON: object["lines"]),
              LampVerseLines.usable(lines, in: text)
        else { return nil }
        return lines
    }

    /// The phone only breaks lines explicitly supplied by the translation.
    /// Give core the same lines for markers and paragraphs so it never counts
    /// a break inferred from a quotation that the phone does not draw.
    var readerLinePoetry: LampVersePoetry? {
        guard let lines = poetryLines else { return nil }
        let style = poetry
        return LampVersePoetry(indent: style?.indent ?? 0, stanzaBreak: style?.stanzaBreak ?? false, lines: lines)
    }

    /// Without a break inside the verse it keeps its own indent.
    var readerLineLayout: LampReaderVerseLayout? {
        guard let poetry = readerLinePoetry else { return nil }
        let layout = LampReaderVerseLayout(offsets: LampVerseOffsets(text), poetry: poetry)
        return layout.lines.isEmpty ? nil : layout
    }

    /// Check if verse has Strong's annotations
    var hasStrongsAnnotations: Bool {
        annotations?.contains { $0.type == .strongs } ?? false
    }

    /// Get all Strong's numbers in this verse
    var strongsNumbers: [String] {
        annotations?.compactMap { annotation -> String? in
            guard annotation.type == .strongs else { return nil }
            return annotation.data?.strongs
        } ?? []
    }

    // MARK: - Database Encoding

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["translation_id"] = translationId
        container["ref"] = ref
        container["book"] = book
        container["chapter"] = chapter
        container["verse"] = verse
        container["text"] = text
        container["annotations_json"] = annotationsJson
        container["footnotes_json"] = footnotesJson
        container["footnote_refs_json"] = footnoteRefsJson
        container["paragraph"] = paragraph ? 1 : 0
        container["poetry_json"] = poetryJson
        // NULL too, so a save clears ones the verse no longer has (found by
        // Codex): every table written here has the column (v47).
        container["cross_references_json"] = crossReferencesJson
    }

    init(row: Row) throws {
        id = row.optionalTranslationValue(column: "id")
        translationId = try row.translationValue(column: "translation_id")
        ref = try row.translationValue(column: "ref")
        book = try row.translationValue(column: "book")
        chapter = try row.translationValue(column: "chapter")
        verse = try row.translationValue(column: "verse")
        text = try row.translationValue(column: "text")
        annotationsJson = row.optionalTranslationValue(column: "annotations_json")
        footnotesJson = row.optionalTranslationValue(column: "footnotes_json")
        footnoteRefsJson = row.optionalTranslationValue(column: "footnote_refs_json")
        paragraph = row.optionalTranslationValue(Int.self, column: "paragraph") == 1
        poetryJson = row.optionalTranslationValue(column: "poetry_json")
        crossReferencesJson = Self.storedCrossReferences(row)
    }

    /// The row's cross-references only where stored as text, as core's
    /// library reads them and `TranslationHeading.storedKind` reads a kind:
    /// a typed `String?` read traps on an integer and decodes a BLOB. A row
    /// without the column has none.
    static func storedCrossReferences(_ row: Row) -> String? {
        guard let value = row["cross_references_json"] as DatabaseValue?,
              case .string(let text) = value.storage
        else { return nil }
        return text
    }
}

// MARK: - Translation Heading (GRDB Record)

/// Section heading within a translation chapter
struct TranslationHeading: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "translation_headings"

    var id: Int64?                      // Auto-increment
    var translationId: String
    var book: Int
    var chapter: Int
    var beforeVerse: Int                // Heading appears before this verse
    var level: Int                      // 1 = major, 2 = minor
    var text: String
    /// The kind as stored (`translation_headings.kind`), kept as written, a
    /// later Lamp's among them. Nil for a section, in a translation written
    /// before kinds, and in a bundled database whose rows have no kind.
    var rawKind: String?

    /// What the heading is: none, and a kind this build doesn't know, read
    /// as a section, as core reads them.
    var kind: LampHeadingKind { LampHeadingKind(stored: rawKind) }

    enum CodingKeys: String, CodingKey {
        case id, book, chapter, level, text
        case translationId = "translation_id"
        case beforeVerse = "before_verse"
        case rawKind = "kind"
    }

    init(
        id: Int64? = nil,
        translationId: String,
        book: Int,
        chapter: Int,
        beforeVerse: Int,
        level: Int = 1,
        text: String,
        rawKind: String? = nil
    ) {
        self.id = id
        self.translationId = translationId
        self.book = book
        self.chapter = chapter
        self.beforeVerse = beforeVerse
        self.level = level
        self.text = text
        self.rawKind = rawKind
    }

    init(row: Row) throws {
        id = row.optionalTranslationValue(column: "id")
        translationId = try row.translationValue(column: "translation_id")
        book = try row.translationValue(column: "book")
        chapter = try row.translationValue(column: "chapter")
        beforeVerse = try row.translationValue(column: "before_verse")
        level = try row.translationValue(column: "level")
        text = try row.translationValue(column: "text")
        rawKind = Self.storedKind(row)
    }

    /// The row's kind only where it is stored as text, as core's
    /// `LampLibrary.storedHeadingKind` reads it: a typed `String?` read
    /// traps on an integer and decodes a BLOB. A row without the column, as
    /// the bundled database's are until its bundler writes one, has none.
    static func storedKind(_ row: Row) -> String? {
        guard let value = row["kind"] as DatabaseValue?,
              case .string(let text) = value.storage
        else { return nil }
        return text
    }
}

// MARK: - Translation Search Result

/// Search result from translation FTS search or Strong's search
struct TranslationSearchResult: Identifiable {
    let id: String
    let translationId: String
    let translationName: String
    let translationAbbrev: String
    let ref: Int
    let book: Int
    let chapter: Int
    let verse: Int
    let snippet: String
    let rank: Double
    var rawText: String? = nil  // For Strong's search: annotations_json for highlighting

    /// Verse reference string (e.g., "Genesis 1:1")
    func verseReference(bookName: String) -> String {
        "\(bookName) \(chapter):\(verse)"
    }
}

// MARK: - Chapter Content (combined verses + headings)

/// Combined chapter content for rendering
struct ChapterContent {
    var verses: [TranslationVerse]
    var headings: [TranslationHeading]

    /// Get content items with headings interleaved before their verses
    func contentItems() -> [ChapterContentItem] {
        var items: [ChapterContentItem] = []
        var headingIndex = 0

        for verse in verses {
            // Add any headings that come before this verse
            while headingIndex < headings.count &&
                  headings[headingIndex].beforeVerse <= verse.verse {
                items.append(.heading(headings[headingIndex]))
                headingIndex += 1
            }
            items.append(.verse(verse))
        }

        return items
    }
}

/// Item in chapter content (either verse or heading)
enum ChapterContentItem {
    case verse(TranslationVerse)
    case heading(TranslationHeading)
}

// MARK: - Lexicon Mapping Models

/// Mapping between lexicon entries (e.g., Strong's to BDB)
struct LexiconMapping: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "lexicon_mappings"

    var sourceKey: String     // Source lexicon key (e.g., "H1234")
    var targetKeysJson: String  // JSON array of target keys (e.g., ["BDB123", "BDB456"])

    enum CodingKeys: String, CodingKey {
        case sourceKey = "source_key"
        case targetKeysJson = "target_keys_json"
    }

    /// Decoded target keys
    var targetKeys: [String] {
        guard let data = targetKeysJson.data(using: .utf8),
              let keys = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return keys
    }
}

/// Lexicon mapping metadata
struct LexiconMappingMeta: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "lexicon_mapping_meta"

    var id: String           // Mapping ID (e.g., "strongs_hebrew_to_bdb")
    var name: String?
    var description: String?
    var sourceKeyType: String   // e.g., "strongs-hebrew"
    var targetKeyType: String   // e.g., "bdb"

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case sourceKeyType = "source_key_type"
        case targetKeyType = "target_key_type"
    }
}

// MARK: - Plan Models (Bundled Reading Plans)

/// Reading plan metadata
struct Plan: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "plans"

    var id: String
    var name: String
    var planDescription: String?
    var author: String?
    var fullDescription: String?
    var duration: Int?           // Number of days (typically 366)
    var readingsPerDay: Int?     // Typical readings per day

    enum CodingKeys: String, CodingKey {
        case id, name
        case planDescription = "description"
        case author
        case fullDescription = "full_description"
        case duration
        case readingsPerDay = "readings_per_day"
    }

    var exactID: LampExactID { LampExactID(id) }

    /// Get the plan day number for a given date (handles leap year adjustment)
    func getPlanDay(date: Date) -> Int {
        let year = Calendar.iso8601.component(.year, from: date)
        var day = Calendar.iso8601.ordinality(of: .day, in: .year, for: date)!

        if !year.isALeapYear && day >= 60 {
            // Plans include 366 days (for leap years), but on non-leap-years,
            // we need to skip the extra day (day 60 = Feb 29)
            day = day + 1
        }

        return day
    }
}

/// A single day's readings in a plan
struct PlanDay: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "plan_days"

    var planId: String           // Foreign key to plans.id
    var day: Int                 // Day number (1-366)
    var readingsJson: String?    // JSON array of readings [{sv:..., ev:...}]

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id"
        case day
        case readingsJson = "readings_json"
    }

    /// Decoded readings array
    var readings: [PlanReading] {
        guard let json = readingsJson, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([PlanReading].self, from: data)) ?? []
    }

    /// Get a description of all readings for this day (e.g., "Genesis 1-2, Psalm 1")
    func getReadingsDescription() -> String {
        readings.map { $0.getDescription() }.joined(separator: ", ")
    }
}

/// A single reading assignment (scripture range)
struct PlanReading: Codable {
    var sv: Int    // Start verse ref (BBCCCVVV format)
    var ev: Int    // End verse ref (BBCCCVVV format)

    /// Get a human-readable description of this reading
    func getDescription() -> String {
        let (startVerse, startChapter, startBook) = splitVerseId(sv)
        let (endVerse, endChapter, endBook) = splitVerseId(ev)

        // Get full book names from cache
        let startBookName = BookOsisCache.shared.getName(for: startBook)
        let endBookName = BookOsisCache.shared.getName(for: endBook)

        // Same book
        if startBook == endBook {
            // Same chapter
            if startChapter == endChapter {
                // Full chapter (verse 1 to 999 or end)
                if startVerse == 1 && (endVerse == 999 || endVerse >= 150) {
                    return "\(startBookName) \(startChapter)"
                }
                // Verse range within chapter
                if startVerse == endVerse {
                    return "\(startBookName) \(startChapter):\(startVerse)"
                }
                return "\(startBookName) \(startChapter):\(startVerse)-\(endVerse)"
            }
            // Multiple chapters
            // Full chapters (start at verse 1, end at 999 or high verse)
            if startVerse == 1 && (endVerse == 999 || endVerse >= 150) {
                return "\(startBookName) \(startChapter)-\(endChapter)"
            }
            return "\(startBookName) \(startChapter):\(startVerse)-\(endChapter):\(endVerse)"
        }

        // Different books
        return "\(startBookName) \(startChapter):\(startVerse) - \(endBookName) \(endChapter):\(endVerse)"
    }
}

// MARK: - Quiz Module

struct QuizAgeGroup: Codable, Identifiable, Sendable {
    var id: String
    var label: String
    var ageRange: String
}

struct QuizModule: Codable, FetchableRecord, TableRecord, MutablePersistableRecord, Identifiable, Sendable {
    static let databaseTableName = "quiz_modules"

    var id: String
    var planId: String
    var name: String
    var description: String?
    /// `nil` where the module doesn't say, which a quiz module need not.
    var questionsPerReading: Int?
    var ageGroupsJson: String

    enum CodingKeys: String, CodingKey {
        case id
        case planId = "plan_id"
        case name
        case description
        case questionsPerReading = "questions_per_reading"
        case ageGroupsJson = "age_groups_json"
    }

    var ageGroups: [QuizAgeGroup] {
        guard let data = ageGroupsJson.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([QuizAgeGroup].self, from: data)) ?? []
    }
}

enum QuizTheme: String, Codable, Sendable {
    case narrative, character, doctrine, prophecy, typology
    case salvation, commandment, geography, history, wisdom
}

struct QuizQuestion: Codable, Equatable, FetchableRecord, TableRecord, MutablePersistableRecord, Identifiable, Sendable {
    static let databaseTableName = "quiz_questions"

    var id: Int64
    var quizModuleId: String
    var day: Int
    var sv: Int
    var ev: Int
    var ageGroup: String
    var questionIndex: Int
    var questionJson: String
    var answerJson: String
    var theme: String
    var christFocused: Bool
    var referencesJson: String?
    var crossReferencesJson: String?

    enum CodingKeys: String, CodingKey {
        case id
        case quizModuleId = "quiz_module_id"
        case day, sv, ev, ageGroup
        case questionIndex = "question_index"
        case questionJson = "question_json"
        case answerJson = "answer_json"
        case theme
        case christFocused = "christ_focused"
        case referencesJson = "references_json"
        case crossReferencesJson = "cross_references_json"
    }

    init(row: Row) throws {
        id = row["id"]
        quizModuleId = row["quiz_module_id"]
        day = row["day"]
        sv = row["sv"]
        ev = row["ev"]
        ageGroup = row["age_group"]
        questionIndex = row["question_index"]
        questionJson = row["question_json"]
        answerJson = row["answer_json"]
        theme = row["theme"]
        christFocused = (row["christ_focused"] as Int) == 1
        referencesJson = row["references_json"]
        crossReferencesJson = row["cross_references_json"]
    }

    var themeEnum: QuizTheme? { QuizTheme(rawValue: theme) }

    var references: [Int]? {
        guard let json = referencesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([Int].self, from: data)
    }

    var crossReferences: [Int]? {
        guard let json = crossReferencesJson, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([Int].self, from: data)
    }
}

//
//  DevotionalModels.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-15.
//

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// The writing collection: the module every writing made here lives in.
enum WritingCollection {
    /// `writing` since bundle format 4, as core names it; `devotionals`
    /// before (`ModuleDatabase.nameWritingCollectionAsFormatFourDoes`).
    static let id = LampSyncLocalDeletion.writingCollectionID
}

// MARK: - Devotional Annotation Types

enum DevotionalAnnotationType: String, Codable {
    case scripture
    case strongs
    case greek
    case hebrew
    case link
    case emphasis
    case quote
}

enum DevotionalEmphasisStyle: String, Codable {
    case bold
    case italic
    case underline
}

// MARK: - Devotional Annotation Data

struct DevotionalAnnotationData: Codable, Equatable {
    var sv: Int?                    // Start verse ref (BBCCCVVV) for scripture annotations
    var ev: Int?                    // End verse ref for ranges
    var refs: [DevotionalVerseRef]? // Array of discrete verse references
    var strongs: String?            // Strong's number (e.g., G1080, H1234)
    var url: String?                // External URL for link annotations
    var style: DevotionalEmphasisStyle? // Emphasis style
    var source: String?             // Attribution for quote annotations
    var translationId: String?      // Translation ID for scripture annotations (e.g., "NIV", "ESV")
}

struct DevotionalVerseRef: Codable, Equatable {
    var sv: Int                     // Start verse ref (BBCCCVVV)
    var ev: Int?                    // End verse ref for ranges
}

// MARK: - Devotional Annotation

struct DevotionalAnnotation: Codable, Equatable {
    var type: DevotionalAnnotationType
    var start: Int                  // Character offset start position
    var end: Int                    // Character offset end position
    var text: String?               // The annotated text itself
    var data: DevotionalAnnotationData?
}

// MARK: - Footnote Reference

struct DevotionalFootnoteRef: Codable, Equatable {
    var id: String                  // Footnote ID (matches footnotes[].id)
    var offset: Int                 // Character offset where footnote marker belongs
}

// MARK: - Annotated Text

struct DevotionalAnnotatedText: Codable, Equatable {
    var text: String                // Plain text content
    var annotations: [DevotionalAnnotation]?
    var footnoteRefs: [DevotionalFootnoteRef]?

    /// Alias for text property (for consistency with DevotionalTextField.plainText)
    var plainText: String { text }

    enum CodingKeys: String, CodingKey {
        case text, annotations
        case footnoteRefs = "footnote_refs"
    }

    init(text: String = "", annotations: [DevotionalAnnotation]? = nil, footnoteRefs: [DevotionalFootnoteRef]? = nil) {
        self.text = text
        self.annotations = annotations
        self.footnoteRefs = footnoteRefs
    }
}

// MARK: - Flexible Text Field (supports both plain string and annotated)

enum DevotionalTextField: Codable, Equatable {
    case plain(String)
    case annotated(DevotionalAnnotatedText)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .plain(text)
            return
        }
        if let annotated = try? container.decode(DevotionalAnnotatedText.self) {
            self = .annotated(annotated)
            return
        }
        throw DecodingError.typeMismatch(
            DevotionalTextField.self,
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected String or DevotionalAnnotatedText")
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .plain(let text):
            try container.encode(text)
        case .annotated(let annotated):
            try container.encode(annotated)
        }
    }

    var plainText: String {
        switch self {
        case .plain(let text): return text
        case .annotated(let at): return at.text
        }
    }

    var isEmpty: Bool {
        plainText.isEmpty
    }

    static func text(_ string: String) -> DevotionalTextField {
        .plain(string)
    }
}

// MARK: - Footnote

struct DevotionalFootnote: Codable, Identifiable, Equatable {
    var id: String
    var content: DevotionalTextField

    var plainText: String {
        content.plainText
    }
}

// MARK: - List Item

struct DevotionalListItem: Codable, Equatable {
    var content: DevotionalAnnotatedText
    var children: [DevotionalListItem]?
}

// MARK: - Content Block Types

enum DevotionalBlockType: String, Codable {
    case paragraph
    case list
    case blockquote
    case heading
    case image
    case audio
    case table
}

// MARK: - Table Data

struct DevotionalTableData: Codable, Equatable {
    var headers: [String]
    var rows: [[String]]
}

// MARK: - Media Types

typealias DevotionalMediaType = LampDevotionalMediaType

enum ImageAlignment: String, Codable {
    case left
    case center
    case right
    case full
}

/// Shared with Mac and the portable sync format.
typealias DevotionalMediaReference = LampDevotionalMediaReference

enum DevotionalListType: String, Codable {
    case bullet
    case numbered
}

// MARK: - Content Block

struct DevotionalContentBlock: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString  // For SwiftUI identification
    var type: DevotionalBlockType
    var content: DevotionalAnnotatedText?   // For paragraph, blockquote, heading
    var level: Int?                         // Heading level (1-6)
    var listType: DevotionalListType?       // For list blocks
    var items: [DevotionalListItem]?        // For list blocks

    // Media block properties
    var mediaId: String?                    // Reference to media in Devotional.media array
    var caption: DevotionalAnnotatedText?   // Caption for image/audio
    var alignment: ImageAlignment?          // Image alignment
    var showWaveform: Bool?                 // Audio: show waveform visualization
    var autoplay: Bool?                     // Audio: autoplay in present mode

    // Table block properties
    var tableData: DevotionalTableData?     // For table blocks

    enum CodingKeys: String, CodingKey {
        case type, content, level, listType, items
        case mediaId, caption, alignment, showWaveform, autoplay
        case tableData
    }

    init(
        type: DevotionalBlockType,
        content: DevotionalAnnotatedText? = nil,
        level: Int? = nil,
        listType: DevotionalListType? = nil,
        items: [DevotionalListItem]? = nil,
        mediaId: String? = nil,
        caption: DevotionalAnnotatedText? = nil,
        alignment: ImageAlignment? = nil,
        showWaveform: Bool? = nil,
        autoplay: Bool? = nil,
        tableData: DevotionalTableData? = nil
    ) {
        self.type = type
        self.content = content
        self.level = level
        self.listType = listType
        self.items = items
        self.mediaId = mediaId
        self.caption = caption
        self.alignment = alignment
        self.showWaveform = showWaveform
        self.autoplay = autoplay
        self.tableData = tableData
    }

    // Convenience initializers
    static func paragraph(_ text: String) -> DevotionalContentBlock {
        DevotionalContentBlock(type: .paragraph, content: DevotionalAnnotatedText(text: text))
    }

    static func heading(_ text: String, level: Int) -> DevotionalContentBlock {
        DevotionalContentBlock(type: .heading, content: DevotionalAnnotatedText(text: text), level: level)
    }

    static func blockquote(_ text: String) -> DevotionalContentBlock {
        DevotionalContentBlock(type: .blockquote, content: DevotionalAnnotatedText(text: text))
    }

    static func bulletList(_ items: [String]) -> DevotionalContentBlock {
        DevotionalContentBlock(
            type: .list,
            listType: .bullet,
            items: items.map { DevotionalListItem(content: DevotionalAnnotatedText(text: $0)) }
        )
    }

    static func numberedList(_ items: [String]) -> DevotionalContentBlock {
        DevotionalContentBlock(
            type: .list,
            listType: .numbered,
            items: items.map { DevotionalListItem(content: DevotionalAnnotatedText(text: $0)) }
        )
    }

    static func image(mediaId: String, caption: String? = nil, alignment: ImageAlignment = .center) -> DevotionalContentBlock {
        DevotionalContentBlock(
            type: .image,
            mediaId: mediaId,
            caption: caption.map { DevotionalAnnotatedText(text: $0) },
            alignment: alignment
        )
    }

    static func audio(mediaId: String, caption: String? = nil, showWaveform: Bool = true, autoplay: Bool = false) -> DevotionalContentBlock {
        DevotionalContentBlock(
            type: .audio,
            mediaId: mediaId,
            caption: caption.map { DevotionalAnnotatedText(text: $0) },
            showWaveform: showWaveform,
            autoplay: autoplay
        )
    }

    static func table(headers: [String], rows: [[String]]) -> DevotionalContentBlock {
        DevotionalContentBlock(
            type: .table,
            tableData: DevotionalTableData(headers: headers, rows: rows)
        )
    }
}

// MARK: - Section

struct DevotionalSection: Codable, Equatable, Identifiable {
    var id: String?
    var level: Int?
    var title: String
    var blocks: [DevotionalContentBlock]?
    var subsections: [DevotionalSection]?
}

// MARK: - Structured Content

struct DevotionalStructuredContent: Codable, Equatable {
    var introduction: [DevotionalContentBlock]?
    var sections: [DevotionalSection]?
    var conclusion: [DevotionalContentBlock]?
}

// MARK: - Content (either flat blocks or structured)

enum DevotionalContent: Codable, Equatable {
    case blocks([DevotionalContentBlock])
    case structured(DevotionalStructuredContent)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let blocks = try? container.decode([DevotionalContentBlock].self) {
            self = .blocks(blocks)
            return
        }
        if let structured = try? container.decode(DevotionalStructuredContent.self) {
            self = .structured(structured)
            return
        }
        throw DecodingError.typeMismatch(
            DevotionalContent.self,
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected [DevotionalContentBlock] or DevotionalStructuredContent")
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .blocks(let blocks):
            try container.encode(blocks)
        case .structured(let structured):
            try container.encode(structured)
        }
    }

    /// Get all blocks flattened (for search text extraction)
    var allBlocks: [DevotionalContentBlock] {
        switch self {
        case .blocks(let blocks):
            return blocks
        case .structured(let s):
            var result: [DevotionalContentBlock] = []
            if let intro = s.introduction {
                result.append(contentsOf: intro)
            }
            if let sections = s.sections {
                for section in sections {
                    result.append(contentsOf: collectBlocks(from: section))
                }
            }
            if let conclusion = s.conclusion {
                result.append(contentsOf: conclusion)
            }
            return result
        }
    }

    private func collectBlocks(from section: DevotionalSection) -> [DevotionalContentBlock] {
        var result: [DevotionalContentBlock] = []
        if let blocks = section.blocks {
            result.append(contentsOf: blocks)
        }
        if let subsections = section.subsections {
            for sub in subsections {
                result.append(contentsOf: collectBlocks(from: sub))
            }
        }
        return result
    }
}

// MARK: - Key Scripture Reference

struct DevotionalKeyScripture: Codable, Equatable {
    var sv: Int                     // Start verse ref (BBCCCVVV)
    var ev: Int?                    // End verse ref
    var label: String?              // Human-readable reference (e.g., 'John 3:16-17')
}

// MARK: - Series Info

struct DevotionalSeriesInfo: Codable, Equatable {
    var id: String?
    var name: String?
    var order: Int?
}

// MARK: - Devotional Metadata

struct DevotionalMeta: Codable, Equatable {
    var schemaVersion: String = "1.0"
    var id: String
    var type: String = "devotional"
    var title: String
    var subtitle: String?
    var author: String?
    var date: String?               // ISO 8601 format: YYYY-MM-DD
    var tags: [String]?
    /// The category as written, so a writing goes back up with what it came
    /// with until someone changes it.
    var categoryValue: String?
    var series: DevotionalSeriesInfo?
    var keyScriptures: [DevotionalKeyScripture]?
    var created: Int?               // Unix timestamp
    var lastModified: Int?          // Unix timestamp

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, type, title, subtitle, author, date, tags
        case categoryValue = "category"
        case series, keyScriptures, created, lastModified
    }

    /// The kind of writing, in whatever words its writer chose. Core keeps
    /// the vocabulary: blank is none, and a legacy `sermon` is `exhortation`.
    var category: String? {
        get { LampWritingCategory.canonical(categoryValue) }
        set { categoryValue = LampWritingCategory.canonical(newValue) }
    }

    /// The category as shown.
    var categoryName: String? {
        LampWritingCategory.displayName(categoryValue)
    }

    /// Takes an editor's category field, which starts as `categoryName`. Left
    /// that way the category stays as written, rather than taking on a
    /// capital it was only shown with.
    mutating func setCategory(fromField field: String) {
        categoryValue = LampWritingCategory.kindToStore(shown: field, held: categoryValue)
    }

    init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        author: String? = nil,
        date: String? = nil,
        tags: [String]? = nil,
        category: String? = nil,
        series: DevotionalSeriesInfo? = nil,
        keyScriptures: [DevotionalKeyScripture]? = nil,
        created: Int? = nil,
        lastModified: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.author = author
        self.date = date
        self.tags = tags
        self.categoryValue = LampWritingCategory.canonical(category)
        self.series = series
        self.keyScriptures = keyScriptures
        self.created = created ?? Int(Date().timeIntervalSince1970)
        self.lastModified = lastModified ?? Int(Date().timeIntervalSince1970)
    }
}

// MARK: - Devotional (Main Model)

struct Devotional: Codable, Identifiable, Equatable, Hashable {
    var meta: DevotionalMeta
    var summary: DevotionalTextField?
    var content: DevotionalContent
    var footnotes: [DevotionalFootnote]?
    var relatedDevotionals: [String]?
    var media: [DevotionalMediaReference]?  // Embedded media files
    var markdownContent: String?  // Direct markdown storage (preferred over content)

    // Identifiable conformance (not stored, derived from meta.id)
    var id: String { meta.id }

    // Isolate each destination (without its optional Markdown title) so
    // core can validate ownership and filenames independently for display.
    private static let portableLink = try! NSRegularExpression(
        pattern: #"(!?)\[[^\]]*\]\((lamp-media://[^)]*?)(?:\s+(?:"[^"]*"|'[^']*'))?\)"#
    )

    static func portableReferences(in text: String, owner: String) -> [LampPortableDevotionalMedia.Reference] {
        let range = NSRange(text.startIndex..., in: text)
        return portableLink.matches(in: text, range: range).compactMap { match in
            guard let destination = Range(match.range(at: 2), in: text) else { return nil }
            let prefix = match.range(at: 1).length == 1 ? "!" : ""
            let link = "\(prefix)[](\(text[destination]))"
            guard let ref = try? LampPortableDevotionalMedia.references(in: link, devotionalID: owner).first,
                  LampExactID.same(ref.devotionalID, owner) else { return nil }
            return ref
        }
    }

    /// A portable picture names its owner both in the body and in its
    /// media ID. When the files travel with a copy, change both together.
    mutating func giveCopyIdentity(_ newID: String) {
        let old = meta.id
        meta.id = newID
        guard let references = media else { return }
        var replacements: [LampExactID: String] = [:]
        for (index, ref) in references.enumerated() {
            guard LampExactID.same(ref.id, "lamp-media://\(old)/\(ref.filename)") else { continue }
            let link = "lamp-media://\(newID)/\(ref.filename)"
            replacements[LampExactID(ref.id)] = link
            var moved = DevotionalMediaReference(
                id: link, type: ref.type, filename: ref.filename, mimeType: ref.mimeType,
                size: ref.size, width: ref.width, height: ref.height, duration: ref.duration,
                waveform: ref.waveform, transcription: ref.transcription, alt: ref.alt
            )
            moved.created = ref.created
            media?[index] = moved
        }
        guard let text = markdownContent, !replacements.isEmpty else { return }
        let result = NSMutableString(string: text)
        for match in Self.portableLink.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let range = match.range(at: 2)
            if let link = replacements[LampExactID(result.substring(with: range))] {
                result.replaceCharacters(in: range, with: link)
            }
        }
        markdownContent = result as String
    }

    // Hashable conformance (use id for hashing)
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    // Exclude computed `id` from Codable
    enum CodingKeys: String, CodingKey {
        case meta, summary, content, footnotes, relatedDevotionals, media, markdownContent
    }

    init(
        meta: DevotionalMeta,
        summary: DevotionalTextField? = nil,
        content: DevotionalContent = .blocks([]),
        footnotes: [DevotionalFootnote]? = nil,
        relatedDevotionals: [String]? = nil,
        media: [DevotionalMediaReference]? = nil,
        markdownContent: String? = nil
    ) {
        self.meta = meta
        self.summary = summary
        self.content = content
        self.footnotes = footnotes
        self.relatedDevotionals = relatedDevotionals
        self.media = media
        self.markdownContent = markdownContent
    }

    /// Decode leniently where producers disagree about footnotes.
    ///
    /// This app keeps footnotes as `[{id, content}]`. The Mac keeps them as one
    /// block of Markdown definitions and sends it as an array holding that one
    /// string, which has nothing to do with the rest of the document — but a
    /// strict decode of that one key fails the whole writing, so a writing with
    /// footnotes shared from the Mac could not be opened at all. The definitions
    /// are the same `[^id]: text` the Markdown importer already reads, so parse
    /// them rather than storing the blob under a made-up id.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        meta = try container.decode(DevotionalMeta.self, forKey: .meta)
        summary = try container.decodeIfPresent(DevotionalTextField.self, forKey: .summary)
        content = try container.decode(DevotionalContent.self, forKey: .content)
        footnotes = try Devotional.decodeFootnotes(from: container)
        relatedDevotionals = try container.decodeIfPresent(
            [String].self, forKey: .relatedDevotionals
        )
        media = try container.decodeIfPresent(
            [DevotionalMediaReference].self, forKey: .media
        )
        markdownContent = try container.decodeIfPresent(String.self, forKey: .markdownContent)
    }

    /// The footnotes column as either app writes it: this app's `[{id,
    /// content}]`, or the Mac's, which core writes as one JSON string of
    /// `[^id]: text` definitions, and which arrives by sync and by import.
    static func footnotes(fromStoredJSON json: String) -> [DevotionalFootnote]? {
        guard let data = json.data(using: .utf8) else { return nil }
        if let footnotes = try? JSONDecoder().decode([DevotionalFootnote].self, from: data) {
            return footnotes
        }
        let blocks: [String]
        if let block = try? JSONDecoder().decode(String.self, from: data) {
            blocks = [block]
        } else if let decoded = try? JSONDecoder().decode([String].self, from: data) {
            blocks = decoded
        } else {
            return nil
        }
        let parsed = blocks.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .enumerated().flatMap { index, block in
                definitions(in: block)
                    ?? [DevotionalFootnote(id: "\(index + 1)", content: .plain(block))]
            }
        return parsed.isEmpty ? nil : parsed
    }

    /// `[^label]: text` definitions, each with its indented continuation
    /// lines, as core reads them, in the order they're written.
    private static func definitions(in block: String) -> [DevotionalFootnote]? {
        let definitions = LampPersonalMarkdownDocument.extractFootnoteDefinitions(in: "---\n" + block).definitions
        guard !definitions.isEmpty else { return nil }
        let order = block.components(separatedBy: "\n").compactMap { line -> String? in
            guard line.hasPrefix("[^"), let closing = line.range(of: "]:") else { return nil }
            return String(line[line.index(line.startIndex, offsetBy: 2)..<closing.lowerBound])
        }
        var seen: Set<String> = []
        return order.filter { definitions[$0] != nil && seen.insert($0).inserted }.map {
            DevotionalFootnote(id: $0, content: .plain(definitions[$0] ?? ""))
        }
    }

    private static func decodeFootnotes(
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> [DevotionalFootnote]? {
        if let footnotes = try? container.decodeIfPresent(
            [DevotionalFootnote].self, forKey: .footnotes
        ) {
            return footnotes
        }
        guard let blocks = try? container.decode([String].self, forKey: .footnotes) else {
            // Not a shape this version understands. A writing is worth more than
            // its footnotes, so it still opens — without them.
            return nil
        }
        let parsed = blocks.enumerated().flatMap { index, block in
            MarkdownDevotionalConverter.parseFootnotes(from: block)
                ?? [DevotionalFootnote(id: "\(index + 1)", content: .plain(block))]
        }
        return parsed.isEmpty ? nil : parsed
    }

    /// Create a new empty devotional
    static func newEmpty(title: String = "Untitled") -> Devotional {
        Devotional(
            meta: DevotionalMeta(title: title),
            content: .blocks([.paragraph("")])
        )
    }

    /// Extract plain text for search indexing
    var searchText: String {
        var parts: [String] = [meta.title]

        if let subtitle = meta.subtitle {
            parts.append(subtitle)
        }

        if let summary = summary {
            parts.append(summary.plainText)
        }

        for block in content.allBlocks {
            if let text = block.content?.text {
                parts.append(text)
            }
            if let items = block.items {
                parts.append(contentsOf: extractListText(items))
            }
        }

        if let footnotes = footnotes {
            for fn in footnotes {
                parts.append(fn.plainText)
            }
        }

        return parts.joined(separator: " ")
    }

    private func extractListText(_ items: [DevotionalListItem]) -> [String] {
        var result: [String] = []
        for item in items {
            result.append(item.content.text)
            if let children = item.children {
                result.append(contentsOf: extractListText(children))
            }
        }
        return result
    }
}

// MARK: - Devotional Module File (for sync)

struct DevotionalModuleFile: Codable {
    var id: String
    var name: String
    var description: String?
    var author: String?
    var version: String?
    var type: String
    var isEditable: Bool?
    var entries: [Devotional]

    init(
        id: String,
        name: String,
        description: String? = nil,
        author: String? = nil,
        version: String? = nil,
        type: String = "devotional",
        isEditable: Bool? = nil,
        entries: [Devotional]
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.author = author
        self.version = version
        self.type = type
        self.isEditable = isEditable
        self.entries = entries
    }
}

// MARK: - Database Entry (flattened for GRDB)

struct DevotionalEntry: Codable, FetchableRecord, PersistableRecord, Identifiable {
    static let databaseTableName = "devotional_entries"

    var id: String                  // UUID
    var moduleId: String
    var title: String
    var subtitle: String?
    var author: String?
    var date: String?               // ISO 8601 (YYYY-MM-DD)
    var tags: String?               // Comma-separated
    var category: String?
    var seriesId: String?
    var seriesName: String?
    var seriesOrder: Int?
    var keyScripturesJson: String?
    var summaryJson: String?
    var contentJson: String
    var footnotesJson: String?
    var mediaJson: String?          // JSON array of DevotionalMediaReference
    var relatedIds: String?         // Comma-separated UUIDs
    var created: Int
    var lastModified: Int?
    var searchText: String?
    var recordChangeTag: String?    // CloudKit record change tag for sync
    var subscriptionId: String?     // Subscription ID if from subscription (nil for local)
    var isReadOnly: Int?            // 1 if read-only (from subscription), 0 or nil for editable

    enum CodingKeys: String, CodingKey {
        case id
        case moduleId = "module_id"
        case title, subtitle, author, date, tags, category
        case seriesId = "series_id"
        case seriesName = "series_name"
        case seriesOrder = "series_order"
        case keyScripturesJson = "key_scriptures_json"
        case summaryJson = "summary_json"
        case contentJson = "content_json"
        case footnotesJson = "footnotes_json"
        case mediaJson = "media_json"
        case relatedIds = "related_ids"
        case created
        case lastModified = "last_modified"
        case searchText = "search_text"
        case recordChangeTag = "record_change_tag"
        case subscriptionId = "subscription_id"
        case isReadOnly = "is_read_only"
    }

    /// Whether this entry is read-only (from a subscription)
    var isFromSubscription: Bool {
        subscriptionId != nil && isReadOnly == 1
    }

    /// Convert from Devotional model
    init(from devotional: Devotional, moduleId: String) {
        self.id = devotional.meta.id
        self.moduleId = moduleId
        self.title = devotional.meta.title
        self.subtitle = devotional.meta.subtitle
        self.author = devotional.meta.author
        self.date = devotional.meta.date
        self.tags = devotional.meta.tags?.joined(separator: ",")
        self.category = devotional.meta.categoryValue
        self.seriesId = devotional.meta.series?.id
        self.seriesName = devotional.meta.series?.name
        self.seriesOrder = devotional.meta.series?.order
        // Sorted keys, so the same writing always exports the same bytes; see StoredJSON.
        self.keyScripturesJson = devotional.meta.keyScriptures.flatMap { StoredJSON.string($0) }
        self.summaryJson = devotional.summary.flatMap { StoredJSON.string($0) }
        // Store markdown directly if available, otherwise fall back to JSON-encoded blocks
        if let markdown = devotional.markdownContent, !markdown.isEmpty {
            self.contentJson = markdown
        } else {
            self.contentJson = StoredJSON.string(devotional.content) ?? "{}"
        }
        self.footnotesJson = devotional.footnotes.flatMap { StoredJSON.string($0) }
        self.mediaJson = devotional.media.flatMap { StoredJSON.string($0) }
        self.relatedIds = devotional.relatedDevotionals?.joined(separator: ",")
        self.created = devotional.meta.created ?? Int(Date().timeIntervalSince1970)
        self.lastModified = devotional.meta.lastModified ?? Int(Date().timeIntervalSince1970)
        self.searchText = devotional.searchText
    }

    /// Simple init for backward compatibility (plain text content)
    init(
        id: String = UUID().uuidString,
        moduleId: String,
        monthDay: String? = nil,
        tags: [String]? = nil,
        title: String,
        content: String,
        verseRefs: [Int]? = nil,
        lastModified: Int? = nil
    ) {
        self.id = id
        self.moduleId = moduleId
        self.title = title
        self.subtitle = nil
        self.author = nil
        self.date = monthDay
        self.tags = tags?.joined(separator: ",")
        self.category = nil
        self.seriesId = nil
        self.seriesName = nil
        self.seriesOrder = nil
        self.keyScripturesJson = verseRefs.flatMap { refs in
            StoredJSON.string(refs.map { DevotionalKeyScripture(sv: $0, ev: nil, label: nil) })
        }
        self.summaryJson = nil
        // Store plain text as a single paragraph block
        let block = DevotionalContentBlock(type: .paragraph, content: DevotionalAnnotatedText(text: content))
        self.contentJson = StoredJSON.string(DevotionalContent.blocks([block])) ?? "{}"
        self.footnotesJson = nil
        self.mediaJson = nil
        self.relatedIds = nil
        self.created = lastModified ?? Int(Date().timeIntervalSince1970)
        self.lastModified = lastModified ?? Int(Date().timeIntervalSince1970)
        self.searchText = content
    }

    /// Convert to Devotional model
    func toDevotional() -> Devotional? {
        let content: DevotionalContent
        var markdownContent: String? = nil
        let contentData = Data(contentJson.utf8)
        let jsonValue = try? JSONSerialization.jsonObject(with: contentData)
        let hasBlockSchema = jsonValue is [[String: Any]]
            || (jsonValue as? [String: Any]).map { object in
                object["introduction"] != nil || object["sections"] != nil
                    || object["conclusion"] != nil
            } == true

        if hasBlockSchema, let decoded = try? JSONDecoder().decode(
            DevotionalContent.self, from: contentData
        ) {
            content = decoded
        } else {
            // Markdown can begin with a link or a JSON example. Decode the
            // actual block schema before choosing its storage representation.
            markdownContent = contentJson
            content = .blocks([])
        }

        let keyScriptures: [DevotionalKeyScripture]? = keyScripturesJson.flatMap { json in
            guard let data = json.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode([DevotionalKeyScripture].self, from: data)
        }

        let summary: DevotionalTextField? = summaryJson.flatMap { json in
            guard let data = json.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(DevotionalTextField.self, from: data)
        }

        let footnotes = footnotesJson.flatMap(Devotional.footnotes(fromStoredJSON:))

        var media: [DevotionalMediaReference]? = mediaJson.flatMap { json in
            try? JSONDecoder().decode([DevotionalMediaReference].self, from: Data(json.utf8))
        }

        // A Mac writing can name a picture only in Markdown. Use the
        // authored link as its ID, as the portable exporter does, without
        // discarding richer metadata or changing the stored row.
        if let markdownContent, markdownContent.contains("lamp-media://") {
            var listed = Set((media ?? []).map { LampExactID($0.id) })
            for link in Devotional.portableReferences(in: markdownContent, owner: id)
            where listed.insert(LampExactID(link.id)).inserted {
                var ref = DevotionalMediaReference(id: link.id, type: link.kind == .image ? .image : .audio,
                                                   filename: link.filename, mimeType: link.mimeType)
                ref.created = nil
                if media == nil { media = [] }
                media?.append(ref)
            }
        }

        let series: DevotionalSeriesInfo? = {
            guard seriesId != nil || seriesName != nil || seriesOrder != nil else { return nil }
            return DevotionalSeriesInfo(id: seriesId, name: seriesName, order: seriesOrder)
        }()

        var meta = DevotionalMeta(
            id: id,
            title: title,
            subtitle: subtitle,
            author: author,
            date: date,
            tags: tags?.split(separator: ",").map { String($0) },
            series: series,
            keyScriptures: keyScriptures,
            created: created,
            lastModified: lastModified
        )
        meta.categoryValue = category

        return Devotional(
            meta: meta,
            summary: summary,
            content: content,
            footnotes: footnotes,
            relatedDevotionals: relatedIds?.split(separator: ",").map { String($0) },
            media: media,
            markdownContent: markdownContent
        )
    }

    /// The writing as a list draws it, without parsing its body.
    ///
    /// `toDevotional()` costs two full passes over the body — a
    /// `JSONSerialization` parse purely to decide whether it is the block
    /// schema or Markdown, then a `JSONDecoder` parse of the same bytes —
    /// plus four more `JSONDecoder` instantiations for key scriptures, the
    /// summary, footnotes and media. A list of titles paid all of that for
    /// every writing in the library, and drew none of it
    /// (`lamp-bible-core/Documentation/ScalabilityPlan.md`, 3b).
    ///
    /// What a row actually draws is the meta and an excerpt of the opening
    /// prose. So: the four unused decoders are skipped, and the body is only
    /// parsed where it has to be. A JSON document begins with `{` or `[`, so
    /// anything else is Markdown with certainty and is handed over as the
    /// string it already is. A body that *does* begin that way may still be
    /// Markdown — one starting with a link, or quoting a JSON example — and
    /// those few are sniffed and decoded exactly as before, because a block
    /// schema has to be converted before a row can quote it.
    ///
    /// The writing this returns is **not** the whole writing: it has no
    /// footnotes, media, summary or key scriptures. A reader opening one
    /// fetches it by id.
    func toListDevotional() -> Devotional? {
        let content: DevotionalContent
        var markdownContent: String? = nil
        let firstCharacter = contentJson.first { !$0.isWhitespace }
        if firstCharacter == "{" || firstCharacter == "[" {
            guard let full = toDevotional() else { return nil }
            // Keep what that decided about the body, and drop the rest.
            content = full.content
            markdownContent = full.markdownContent
        } else {
            markdownContent = contentJson
            content = .blocks([])
        }

        let series: DevotionalSeriesInfo? = {
            guard seriesId != nil || seriesName != nil || seriesOrder != nil else { return nil }
            return DevotionalSeriesInfo(id: seriesId, name: seriesName, order: seriesOrder)
        }()
        var meta = DevotionalMeta(
            id: id,
            title: title,
            subtitle: subtitle,
            author: author,
            date: date,
            tags: tags?.split(separator: ",").map { String($0) },
            series: series,
            keyScriptures: nil,
            created: created,
            lastModified: lastModified
        )
        meta.categoryValue = category
        return Devotional(
            meta: meta,
            summary: nil,
            content: content,
            footnotes: nil,
            relatedDevotionals: relatedIds?.split(separator: ",").map { String($0) },
            media: nil,
            markdownContent: markdownContent
        )
    }

    /// Get tags as array
    var tagsArray: [String] {
        tags?.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } ?? []
    }

    /// Backward-compatible alias for tagsArray
    var tagList: [String] { tagsArray }

    /// Backward-compatible alias for date (legacy monthDay format)
    var monthDay: String? { date }

    /// Get plain text content for display (backward compatibility)
    var content: String {
        searchText ?? extractPlainText()
    }

    /// Extract plain text from contentJson for display
    private func extractPlainText() -> String {
        guard let data = contentJson.data(using: .utf8),
              let content = try? JSONDecoder().decode(DevotionalContent.self, from: data) else {
            return ""
        }

        var texts: [String] = []
        switch content {
        case .blocks(let blocks):
            for block in blocks {
                if let text = block.content?.plainText {
                    texts.append(text)
                }
            }
        case .structured(let structured):
            if let intro = structured.introduction {
                for block in intro {
                    if let text = block.content?.plainText {
                        texts.append(text)
                    }
                }
            }
            if let sections = structured.sections {
                for section in sections {
                    texts.append(contentsOf: extractTextFromSection(section))
                }
            }
            if let conclusion = structured.conclusion {
                for block in conclusion {
                    if let text = block.content?.plainText {
                        texts.append(text)
                    }
                }
            }
        }
        return texts.joined(separator: "\n\n")
    }

    private func extractTextFromSection(_ section: DevotionalSection) -> [String] {
        var texts: [String] = []
        texts.append(section.title)
        if let blocks = section.blocks {
            for block in blocks {
                if let text = block.content?.plainText {
                    texts.append(text)
                }
            }
        }
        if let subsections = section.subsections {
            for subsection in subsections {
                texts.append(contentsOf: extractTextFromSection(subsection))
            }
        }
        return texts
    }

    /// Get parsed date
    var parsedDate: Date? {
        guard let dateStr = date else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone.current  // Use local timezone to avoid date shifting
        return formatter.date(from: dateStr)
    }
}

// MARK: - Conflict Model

struct DevotionalConflict: Codable, Identifiable {
    let id: String
    let localEntry: Devotional
    let cloudEntry: Devotional
    var libraryID: String?
    var libraryCopies: LampSyncConflictCopies?
    var refusal: String?

    // The old sheet uses the entry ID. A library list can include two
    // byte-distinct IDs that Swift would treat as the same row.
    var listID: AnyHashable {
        if let libraryID { return LampExactID(libraryID) }
        return id
    }

    private enum CodingKeys: String, CodingKey {
        case id, localEntry, cloudEntry
    }

    var localDate: Date? {
        guard let ts = localEntry.meta.lastModified else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(ts))
    }

    var cloudDate: Date? {
        guard let ts = cloudEntry.meta.lastModified else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(ts))
    }

    var title: String {
        localEntry.meta.title
    }
}

// MARK: - Sync Merge Result

struct DevotionalSyncMergeResult {
    var entriesToSave: [Devotional]
    var conflicts: [DevotionalConflict]
    var cloudMergeCount: Int
    var localKeptCount: Int
}

// MARK: - Conflict Resolution

enum DevotionalConflictResolution {
    case dismiss
    case keepLocal
    case keepCloud
    case keepBoth
}

// MARK: - Sort Options

enum DevotionalSortOption: String, CaseIterable {
    case dateNewest = "Date (Newest)"
    case dateOldest = "Date (Oldest)"
    case titleAZ = "Title (A-Z)"
    case titleZA = "Title (Z-A)"
    case lastModified = "Last Modified"
}

// MARK: - Filter Options

struct DevotionalFilterOptions {
    var tags: Set<String> = []
    var categories: Set<String> = []
    var dateRange: ClosedRange<Date>?
    var searchQuery: String = ""

    var isEmpty: Bool {
        tags.isEmpty && categories.isEmpty && dateRange == nil && searchQuery.isEmpty
    }

    /// Whether a writing is of a kind asked for, however each was written.
    func matchesCategory(of meta: DevotionalMeta) -> Bool {
        guard let kind = LampWritingCategory.foldedKey(meta.categoryValue) else { return false }
        return categories.contains { LampWritingCategory.foldedKey($0) == kind }
    }
}

// MARK: - Publication Models

/// Filter type for determining which devotionals to publish
enum PublicationFilterType: String, Codable, CaseIterable {
    case tag
    case category
    case all  // No filter - publish everything

    var displayName: String {
        switch self {
        case .tag: return "By Tag"
        case .category: return "By Category"
        case .all: return "All Writing"
        }
    }
}

/// Represents a published feed of devotionals that others can subscribe to
struct DevotionalPublication: Codable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "devotional_publications"

    let id: String                      // UUID
    var name: String                    // Display name for the publication
    var description: String?
    var filterType: PublicationFilterType
    var filterValues: [String]          // Tag names or category values
    var moduleId: String                // Source module to publish from
    var lastPublished: Date?
    var subscriberCount: Int?           // Optional analytics

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case filterType = "filter_type"
        case filterValues = "filter_values"
        case moduleId = "module_id"
        case lastPublished = "last_published"
        case subscriberCount = "subscriber_count"
    }

    // Custom encoding/decoding for filterValues (array to comma-separated string)
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        filterType = try container.decode(PublicationFilterType.self, forKey: .filterType)
        moduleId = try container.decode(String.self, forKey: .moduleId)
        subscriberCount = try container.decodeIfPresent(Int.self, forKey: .subscriberCount)

        // Handle filter_values as comma-separated string from database
        if let valuesString = try container.decodeIfPresent(String.self, forKey: .filterValues) {
            filterValues = valuesString.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        } else {
            filterValues = []
        }

        // Handle last_published as Unix timestamp from database
        if let timestamp = try container.decodeIfPresent(Int.self, forKey: .lastPublished) {
            lastPublished = Date(timeIntervalSince1970: TimeInterval(timestamp))
        } else {
            lastPublished = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(filterType, forKey: .filterType)
        try container.encode(moduleId, forKey: .moduleId)
        try container.encodeIfPresent(subscriberCount, forKey: .subscriberCount)

        // Encode filter_values as comma-separated string
        try container.encode(filterValues.joined(separator: ","), forKey: .filterValues)

        // Encode last_published as Unix timestamp
        if let date = lastPublished {
            try container.encode(Int(date.timeIntervalSince1970), forKey: .lastPublished)
        }
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        description: String? = nil,
        filterType: PublicationFilterType = .all,
        filterValues: [String] = [],
        moduleId: String = WritingCollection.id,
        lastPublished: Date? = nil,
        subscriberCount: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.filterType = filterType
        self.filterValues = filterValues
        self.moduleId = moduleId
        self.lastPublished = lastPublished
        self.subscriberCount = subscriberCount
    }
}

/// Manifest file stored at publication URL - lightweight metadata for subscribers
struct PublicationManifest: Codable {
    let publicationId: String
    let name: String
    let description: String?
    let lastUpdated: Date
    let entryCount: Int
    let version: Int                    // Increments on each publish

    init(
        publicationId: String,
        name: String,
        description: String? = nil,
        lastUpdated: Date = Date(),
        entryCount: Int = 0,
        version: Int = 1
    ) {
        self.publicationId = publicationId
        self.name = name
        self.description = description
        self.lastUpdated = lastUpdated
        self.entryCount = entryCount
        self.version = version
    }
}

/// Storage type for subscriptions
enum SubscriptionStorageType: String, Codable, CaseIterable {
    case icloud
    case webdav

    var displayName: String {
        switch self {
        case .icloud: return "iCloud"
        case .webdav: return "WebDAV"
        }
    }
}

/// Subscription to someone else's publication
struct DevotionalSubscription: Codable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "devotional_subscriptions"

    let id: String                      // UUID
    var publicationId: String           // ID from manifest
    var name: String                    // From manifest, user can override
    var url: String                     // Full URL to manifest
    var storageType: SubscriptionStorageType
    var lastSynced: Date?
    var lastRemoteVersion: Int?         // Track version for change detection
    var isEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, url
        case publicationId = "publication_id"
        case storageType = "storage_type"
        case lastSynced = "last_synced"
        case lastRemoteVersion = "last_remote_version"
        case isEnabled = "is_enabled"
    }

    // Custom decoding for database types
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        publicationId = try container.decode(String.self, forKey: .publicationId)
        name = try container.decode(String.self, forKey: .name)
        url = try container.decode(String.self, forKey: .url)
        storageType = try container.decode(SubscriptionStorageType.self, forKey: .storageType)
        lastRemoteVersion = try container.decodeIfPresent(Int.self, forKey: .lastRemoteVersion)

        // Handle last_synced as Unix timestamp
        if let timestamp = try container.decodeIfPresent(Int.self, forKey: .lastSynced) {
            lastSynced = Date(timeIntervalSince1970: TimeInterval(timestamp))
        } else {
            lastSynced = nil
        }

        // Handle is_enabled as Int (SQLite boolean)
        let enabledInt = try container.decodeIfPresent(Int.self, forKey: .isEnabled) ?? 1
        isEnabled = enabledInt != 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(publicationId, forKey: .publicationId)
        try container.encode(name, forKey: .name)
        try container.encode(url, forKey: .url)
        try container.encode(storageType, forKey: .storageType)
        try container.encodeIfPresent(lastRemoteVersion, forKey: .lastRemoteVersion)

        // Encode last_synced as Unix timestamp
        if let date = lastSynced {
            try container.encode(Int(date.timeIntervalSince1970), forKey: .lastSynced)
        }

        // Encode is_enabled as Int
        try container.encode(isEnabled ? 1 : 0, forKey: .isEnabled)
    }

    init(
        id: String = UUID().uuidString,
        publicationId: String,
        name: String,
        url: String,
        storageType: SubscriptionStorageType,
        lastSynced: Date? = nil,
        lastRemoteVersion: Int? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.publicationId = publicationId
        self.name = name
        self.url = url
        self.storageType = storageType
        self.lastSynced = lastSynced
        self.lastRemoteVersion = lastRemoteVersion
        self.isEnabled = isEnabled
    }
}

/// Result of syncing a subscription
struct SubscriptionSyncResult {
    let subscriptionId: String
    let added: Int
    let updated: Int
    let removed: Int
    let error: Error?

    var isSuccess: Bool { error == nil }

    var summary: String {
        if let error = error {
            return "Error: \(error.localizedDescription)"
        }
        var parts: [String] = []
        if added > 0 { parts.append("\(added) added") }
        if updated > 0 { parts.append("\(updated) updated") }
        if removed > 0 { parts.append("\(removed) removed") }
        return parts.isEmpty ? "No changes" : parts.joined(separator: ", ")
    }
}

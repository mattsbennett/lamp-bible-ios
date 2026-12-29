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
    /// The footnotes field as the Mac writes it, one text, where it holds
    /// what the body doesn't. `footnotes` is then this read as a list, and
    /// this is what's saved: a list would lose its labels and paragraphs.
    var footnotesText: String?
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

    /// The list entry reading a writing adds for a link its list lacks.
    static func entry(for link: LampPortableDevotionalMedia.Reference) -> DevotionalMediaReference {
        var ref = DevotionalMediaReference(id: link.id, type: link.kind == .image ? .image : .audio,
                                           filename: link.filename, mimeType: link.mimeType)
        ref.created = nil
        return ref
    }

    /// Whether an entry is only what reading added for a link: one still in
    /// the text, which adds it again, or one since taken out. An entry that
    /// says anything more, or that the text names some other way, isn't.
    func isAddedForLink(_ ref: DevotionalMediaReference) -> Bool {
        guard ref.id.hasPrefix("lamp-media://"), let markdownContent else { return false }
        if let link = Self.portableReferences(in: markdownContent, owner: id).first(where: { LampExactID.same($0.id, ref.id) }) {
            return ref == Self.entry(for: link)
        }
        guard !markdownContent.contains(ref.id) else { return false }
        return ["!", ""].contains { mark in
            Self.portableReferences(in: "\(mark)[](\(ref.id))", owner: id).first.map(Self.entry) == ref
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
        footnotesText: String? = nil,
        relatedDevotionals: [String]? = nil,
        media: [DevotionalMediaReference]? = nil,
        markdownContent: String? = nil
    ) {
        self.meta = meta
        self.summary = summary
        self.content = content
        self.footnotes = footnotes
        self.footnotesText = footnotesText
        self.relatedDevotionals = relatedDevotionals
        self.media = media
        self.markdownContent = markdownContent
    }

    /// Decode leniently where producers disagree about footnotes.
    ///
    /// This app keeps footnotes as `[{id, content}]`. The Mac keeps them as one
    /// block of Markdown definitions and sends it as an array holding that one
    /// string. A strict decode of that key would fail the whole writing. The
    /// text is kept as it came, and sent on the same way (`encode(to:)`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        meta = try container.decode(DevotionalMeta.self, forKey: .meta)
        summary = try container.decodeIfPresent(DevotionalTextField.self, forKey: .summary)
        content = try container.decode(DevotionalContent.self, forKey: .content)
        relatedDevotionals = try container.decodeIfPresent(
            [String].self, forKey: .relatedDevotionals
        )
        media = try container.decodeIfPresent(
            [DevotionalMediaReference].self, forKey: .media
        )
        markdownContent = try container.decodeIfPresent(String.self, forKey: .markdownContent)
        if let list = try? container.decodeIfPresent([DevotionalFootnote].self, forKey: .footnotes) {
            footnotes = Devotional.reading(list: list, body: authoredMarkdown)
        } else if let texts = try? container.decode([String].self, forKey: .footnotes),
                  let text = Devotional.footnotesText(texts) {
            (footnotes, footnotesText) = Devotional.reading(footnotesText: text, body: authoredMarkdown)
        }
        // Any other shape isn't one this version understands. A writing is
        // worth more than its footnotes, so it still opens, without them.
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(meta, forKey: .meta)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encode(content, forKey: .content)
        if let footnotesText {
            try container.encode([footnotesText], forKey: .footnotes)
        } else {
            try container.encodeIfPresent(footnotes, forKey: .footnotes)
        }
        try container.encodeIfPresent(relatedDevotionals, forKey: .relatedDevotionals)
        try container.encodeIfPresent(media, forKey: .media)
        try container.encodeIfPresent(markdownContent, forKey: .markdownContent)
    }

    /// The footnotes column where it holds the Mac's text, which core writes
    /// as one JSON string and which arrives so by sync and by import. This
    /// app's own `[{id, content}]` has none.
    static func footnotesText(fromStoredJSON json: String) -> String? {
        let data = Data(json.utf8)
        if let text = try? JSONDecoder().decode(String.self, from: data) { return footnotesText([text]) }
        return (try? JSONDecoder().decode([String].self, from: data)).flatMap(footnotesText)
    }

    /// Several texts are read as core reads them, as one.
    private static func footnotesText(_ texts: [String]) -> String? {
        let texts = texts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }

    /// The field's text as a list: its `[^label]: text` definitions in the
    /// order they're written, after any words above them.
    static func footnotes(in text: String) -> [DevotionalFootnote]? {
        FootnoteDefinitions(text).list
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

// MARK: - Footnotes

/// A writing defines its footnotes in its body, as this app's editor writes
/// them, or in a field of their own, as the Mac's Footnotes field does. The
/// editor shows a Markdown body alone, so what the field holds is kept as it
/// was loaded; with a writing kept as blocks the field is shown beneath them.
///
/// Words in the field go only when the person deleted those words.
extension Devotional {
    /// A writing as the editor was given it. Every save of the editor's text
    /// is an edit of this, never of what the save before it made: only this
    /// says what the page showed, and so what the person deleted from it.
    struct Opened: Codable, Equatable {
        /// The Markdown the writing is kept as, or nil where it's blocks.
        fileprivate let body: String?
        fileprivate let content: DevotionalContent
        fileprivate let field: String?
        /// The footnotes the body doesn't define, from the field or from this
        /// app's own list, where one can hold more than words.
        fileprivate let own: [DevotionalFootnote]?

        init(_ writing: Devotional) {
            body = writing.authoredMarkdown
            content = writing.content
            field = writing.footnotesText
            own = writing.ownFootnotes
        }

        /// What the editor is given.
        var text: String {
            body ?? [MarkdownDevotionalConverter.portableMarkdown(content), notes]
                .compactMap { $0 }.joined(separator: "\n\n")
        }

        /// The footnotes beneath blocks: the first of each label, as a field is
        /// read. The page would show the others under the same number.
        fileprivate var notes: String? {
            var seen: Set<String> = []
            return MarkdownDevotionalConverter.footnotesToMarkdown(own?.filter { seen.insert($0.id).inserted })
        }

        /// The same page once the writing has another ID, and its links with it.
        func updatingLinks(_ update: (String) -> String) -> Opened {
            func updated(_ value: Any) -> Any {
                if let text = value as? String { return update(text) }
                if let array = value as? [Any] { return array.map(updated) }
                return (value as? [String: Any])?.mapValues(updated) ?? value
            }
            guard let json = StoredJSON.string(self),
                  let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
                  let data = try? JSONSerialization.data(withJSONObject: updated(object)) else { return self }
            return (try? JSONDecoder().decode(Opened.self, from: data)) ?? self
        }
    }

    /// Takes in the editor's text, and settles what a save of it does with
    /// the footnotes: every way to save an edit goes through here. Nothing is
    /// read from the writing itself, so one text always gives one result.
    mutating func take(_ text: String, from opened: Opened) throws {
        guard let body = opened.body else { return try takeBlocks(text, from: opened) }
        // The field wasn't on the page, so what it says stays unless it only
        // repeated what was deleted from the body.
        let still = Set(LampDevotionalFootnotes.numbered(content: text, footnotes: nil).footnotes.map(\.label))
        let deleted = FootnoteDefinitions.inMarkdown(body).filter { !still.contains($0.label) }
        footnotesText = opened.field.flatMap { FootnoteDefinitions($0).leavingOut(deleted) }
        let own = opened.field == nil ? opened.own : footnotesText.flatMap(Self.footnotes(in:))
        let all = Self.footnotes(definedIn: text) + (own ?? [])
        footnotes = all.isEmpty ? nil : all
        content = .blocks(MarkdownDevotionalConverter.markdownToBlocks(text))
        markdownContent = text
    }

    /// Drops the pictures and recordings that `text`, the writing as its page
    /// has it, doesn't link to. The list keeps one whose link was taken out,
    /// and whoever is sent the writing would have it still.
    mutating func leaveOutMedia(notLinkedIn text: String) {
        let names = (media ?? []).map { ref in
            [ref.id, ref.filename].flatMap { name in
                [name, name.removingPercentEncoding, name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)]
                    .compactMap { $0?.precomposedStringWithCanonicalMapping }
            }
        }
        let texts = [text, footnotesText, meta.title, meta.subtitle].compactMap { $0 }
            .joined(separator: "\n").precomposedStringWithCanonicalMapping
        var linked = Set<Int>()
        for link in texts.ranges(of: "](") {
            var address = texts[link.upperBound...].drop(while: \.isWhitespace)
            if address.first == "<" { address.removeFirst() }
            let isInFolder = address.hasPrefix("media/")
            if isInFolder { address.removeFirst("media/".count) }
            // A name can start with the whole of another, and each link is
            // to one file, so the longest that fits is the one meant.
            var longest = 0, meant: [Int] = []
            for (index, spellings) in names.enumerated() {
                for name in spellings where name.count >= longest && (isInFolder || name.hasPrefix("lamp-media://"))
                    && address.hasPrefix(name) && Self.endsAddress(address.dropFirst(name.count)) {
                    if name.count > longest { (longest, meant) = (name.count, []) }
                    meant.append(index)
                }
            }
            linked.formUnion(meant)
        }
        let kept = media?.enumerated().filter { linked.contains($0.offset) }.map(\.element)
        media = kept?.isEmpty == true ? nil : kept
    }

    /// Whether a link's address can end before `rest`: at the link's end, or
    /// at its title.
    private static func endsAddress(_ rest: Substring) -> Bool {
        let rest = rest.first == ">" ? rest.dropFirst() : rest
        guard let next = rest.first(where: { !$0.isWhitespace }) else { return false }
        return next == ")" || (rest.first?.isWhitespace == true && "\"'(".contains(next))
    }

    /// The text of a writing kept as blocks. Blocks hold no definitions, so
    /// all there are go back to the field.
    private mutating func takeBlocks(_ text: String, from opened: Opened) throws {
        let shown = FootnoteDefinitions.apart(from: opened.notes ?? "").notes
        let (body, notes) = FootnoteDefinitions.apart(from: text.replacingOccurrences(of: "\r\n", with: "\n"))
        content = try MarkdownDevotionalConverter.revisingContent(opened.content, with: body)
        markdownContent = nil
        (footnotes, footnotesText) = (opened.own, opened.field)
        let (changes, added) = FootnoteDefinitions.changes(from: shown, to: notes)
        guard !added.isEmpty || changes.contains(where: { !$0.isKept }) else { return }
        guard opened.field == nil, let list = opened.own else {
            footnotesText = FootnoteDefinitions(opened.field ?? "").taking(changes, of: shown, adding: added)
            footnotes = footnotesText.flatMap(Self.footnotes(in:))
            return
        }
        // This app's own list, where a footnote can hold more than words.
        var following = Array(zip(shown, changes))[...]
        let held = list.compactMap { footnote -> DevotionalFootnote? in
            guard let next = following.first, next.0.label == footnote.id else { return footnote }
            following = following.dropFirst()
            switch next.1 {
            case .kept: return footnote
            case .changed(let now): return DevotionalFootnote(id: footnote.id, content: .plain(now.content))
            case .deleted: return nil
            }
        }
        let all = held + added.map { DevotionalFootnote(id: $0.label, content: .plain($0.content)) }
        footnotes = all.isEmpty ? nil : all
    }

    /// The Markdown it's kept as. A body of one plain paragraph is that,
    /// wrapped. Nil where it's kept as blocks.
    var authoredMarkdown: String? {
        markdownContent ?? StoredJSON.string(content).flatMap(LampPortableDevotionalMedia.plainMarkdown(from:))
    }

    /// The footnotes the body doesn't define, which the field is for.
    var ownFootnotes: [DevotionalFootnote]? {
        guard footnotesText == nil, let footnotes else { return footnotesText.flatMap(Self.footnotes(in:)) }
        let own = authoredMarkdown.map { Self.footnotes(footnotes, beyond: $0) } ?? footnotes
        return own.isEmpty ? nil : own
    }

    /// The numbers a new footnote can't have: every label and marker of the
    /// text and the field, and as many as there are footnotes to number.
    func takenFootnoteNumbers(in text: String) -> Set<Int> {
        let read = LampDevotionalFootnotes.numbered(
            content: text, footnotes: footnotesText ?? MarkdownDevotionalConverter.footnotesToMarkdown(ownFootnotes)
        )
        let markers = text.matches(of: /\[\^(\d+)\]/).compactMap { Int($0.output.1) }
        return Set(0...read.footnotes.count).union(markers).union(read.footnotes.compactMap { Int($0.label) })
    }

    /// The footnotes a body defines, in the order they're written.
    static func footnotes(definedIn body: String) -> [DevotionalFootnote] {
        FootnoteDefinitions.inMarkdown(body).map { DevotionalFootnote(id: $0.label, content: .plain($0.content)) }
    }

    /// The list without those the body defines in the same words. Any others
    /// stay, and so does one with annotations or references on its words,
    /// which say more than the words do.
    private static func footnotes(_ list: [DevotionalFootnote], beyond body: String) -> [DevotionalFootnote] {
        let defined = FootnoteDefinitions.inMarkdown(body)
        return list.filter { footnote in
            if case .annotated(let text) = footnote.content,
               text.annotations?.isEmpty == false || text.footnoteRefs?.isEmpty == false { return true }
            let words = FootnoteDefinitions.words(footnote.plainText)
            return !defined.contains { $0.label == footnote.id && LampExactID.same($0.words, words) }
        }
    }

    /// This app's own list as it's stored or received, with the body's. An
    /// earlier version listed what it read in the body and nothing else, so
    /// a list that's all of that says nothing of its own.
    static func reading(list: [DevotionalFootnote]?, body: String?) -> [DevotionalFootnote]? {
        guard let body else { return list }
        let own = list == MarkdownDevotionalConverter.parseFootnotes(from: body) ? [] : footnotes(list ?? [], beyond: body)
        let all = footnotes(definedIn: body) + own
        return all.isEmpty ? nil : all
    }

    /// The field's text as a list, and the text itself where the body
    /// doesn't hold the same footnotes already.
    static func reading(
        footnotesText text: String, body: String?
    ) -> (footnotes: [DevotionalFootnote]?, text: String?) {
        guard let body else { return (footnotes(in: text), text) }
        let defined = FootnoteDefinitions.inMarkdown(body)
        // Earlier versions of this app listed each definition's first line,
        // and the library keeps a list as its words alone. Two of one label
        // leave it unsure whose words they are.
        let lines = defined.map { $0.words.prefix { $0 != "\n" } }.joined(separator: "\n\n")
        let isCopy = !defined.isEmpty && Set(defined.map(\.label)).count == defined.count
            && LampExactID.same(lines, text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard isCopy || LampDevotionalFootnotes.fieldRepeatsBody(footnotes: text, content: body, contentJSON: nil)
        else { return (footnotes(in: text), text) }
        return (defined.isEmpty ? footnotes(in: text) : footnotes(definedIn: body), nil)
    }
}

/// The `[^label]: text` definitions of a footnotes field, each as it's
/// written. Core says what a text's footnotes are, but not how they were
/// written or which a repeated label hides, and an edit has to put back both.
struct FootnoteDefinitions {
    struct Definition {
        let label: String
        var raw: String
        /// Written inside code, where it's an example.
        var isCode = false
        /// Words above a field's definitions, which have no label but this one.
        var isPlain = false

        /// What it says, without its label or its later lines' indents.
        var content: String {
            guard !isPlain else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
            let lines = FootnoteDefinitions.lines(raw)
            let first = lines[0].replacing(FootnoteDefinitions.anyOpening, with: "", maxReplacements: 1)
            return ([first] + lines.dropFirst().map { line in
                if line.hasPrefix("    ") { return String(line.dropFirst(4)) }
                return line.hasPrefix("\t") ? String(line.dropFirst()) : line
            }).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// What it says, paragraph by paragraph, however its lines are set.
        var words: String { FootnoteDefinitions.words(content) }
    }

    /// What became of a definition the editor showed.
    enum Change {
        case kept, changed(Definition), deleted

        var isKept: Bool { if case .kept = self { true } else { false } }
    }

    private let field: String
    private var definitions: [Definition] = []

    /// Core's rule for a line that opens a definition.
    private static var opening: Regex<(Substring, Substring)> { /^\s{0,3}\[\^([^\]\s]+)\]:[ \t]*/ }
    /// Every line core's block reader takes for one, and leaves out.
    private static var anyOpening: Regex<(Substring, Substring)> { /^\s*\[\^([^\]]+)\]:[ \t]*/ }

    /// A field's text: any line that opens no definition carries on the last.
    /// Words above them all are a note of their own, by a number none has.
    init(_ field: String) {
        self.field = field
        var above: [String] = []
        for line in Self.lines(field) {
            if let match = line.prefixMatch(of: Self.opening) {
                definitions.append(Definition(label: String(match.output.1), raw: line))
            } else if definitions.isEmpty {
                above.append(line)
            } else {
                definitions[definitions.count - 1].raw += "\n" + line
            }
        }
        guard !above.allSatisfy(Self.isBlank) else { return }
        definitions.insert(Definition(
            label: Self.numberAbove(definitions), raw: above.joined(separator: "\n"), isPlain: true
        ), at: 0)
    }

    private static func numberAbove(_ definitions: [Definition]) -> String {
        let labels = Set(definitions.map(\.label))
        return String((1...definitions.count + 1).first { !labels.contains(String($0)) } ?? 1)
    }

    // MARK: Reading a body

    /// The definitions a Markdown body holds, by core's rules, without the
    /// examples in its code.
    static func inMarkdown(_ body: String) -> [Definition] {
        read(body, opening: opening).definitions.filter { !$0.isCode }
    }

    /// The text of a writing kept as blocks, as its prose and its notes.
    /// Blocks have no code, so an example is taken for a note too, after them.
    static func apart(from text: String) -> (body: String, notes: [Definition]) {
        var (body, notes) = read(text, opening: anyOpening)
        while body.last.map(isBlank) == true { body.removeLast() }
        return (body.joined(separator: "\n"), notes.filter { !$0.isCode } + notes.filter(\.isCode))
    }

    /// As core and the editor's page read a body: a definition runs on
    /// through indented lines, and through blank ones only to an indented one.
    private static func read(
        _ text: String, opening: Regex<(Substring, Substring)>
    ) -> (body: [String], definitions: [Definition]) {
        guard text.contains("[^") else { return (lines(text), []) }
        // Core's reading of Markdown says what's code.
        lazy var code = ["```", "~~~", "    ", "\t"].contains(where: text.contains)
            ? LampMarkdownModel(parsing: text).blocks.filter { $0.kind == .codeBlock }.map(\.range) : []
        var body: [String] = [], blanks: [String] = [], definitions: [Definition] = []
        var isOpen = false, start = 0
        for line in lines(text) {
            defer { start += line.utf16.count + 1 }
            if isBlank(line) {
                blanks.append(line)
                continue
            }
            let runsOn = isOpen && (line.hasPrefix("    ") || line.hasPrefix("\t"))
            let match = runsOn && line.hasPrefix("    ") ? nil : line.prefixMatch(of: opening)
            let place = start + line.prefix(while: \.isWhitespace).utf16.count
            let isCode = match != nil && code.contains { NSLocationInRange(place, $0) }
            if let match, !(runsOn && isCode) {
                body += blanks
                definitions.append(Definition(
                    label: String(match.output.1), raw: String(line.drop(while: \.isWhitespace)), isCode: isCode
                ))
                isOpen = true
            } else if runsOn {
                definitions[definitions.count - 1].raw += ([""] + blanks + [line]).joined(separator: "\n")
            } else {
                body += blanks
                body.append(line)
                isOpen = false
            }
            blanks = []
        }
        return (body + blanks, definitions)
    }

    // MARK: Taking in an edit

    /// What became of each of `before`, and those of `after` that are new.
    static func changes(from before: [Definition], to after: [Definition]) -> (changes: [Change], added: [Definition]) {
        var left = after
        func take(_ isIt: (Definition) -> Bool) -> Definition? { left.firstIndex(where: isIt).map { left.remove(at: $0) } }
        let kept = before.map { old in take { $0.label == old.label && LampExactID.same($0.words, old.words) } != nil }
        let changes = zip(before, kept).map { old, kept -> Change in
            if kept { return .kept }
            return take { $0.label == old.label }.map(Change.changed) ?? .deleted
        }
        return (changes, left)
    }

    /// The text with the changes made to what the editor showed of it, as in
    /// `list`, and the rest as it was written.
    func taking(_ changes: [Change], of shown: [Definition], adding added: [Definition]) -> String? {
        var result = self
        let places = shown.map { shown in definitions.firstIndex { $0.label == shown.label } }
        for case (let place?, let change) in zip(places, changes).reversed() {
            switch change {
            case .kept: break
            case .deleted: result.definitions.remove(at: place)
            case .changed(let now):
                let old = definitions[place], new = old.isPlain ? now.content : now.raw
                result.definitions[place].raw = Self.trimmingEnd(new) + old.raw.dropFirst(Self.trimmingEnd(old.raw).count)
            }
        }
        result.keepNumberAbove(beside: added)
        let pieces = [result.text.map(Self.trimmingEnd)] + added.map { Self.trimmingEnd($0.raw) }
        let text = pieces.compactMap { $0 }.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }

    /// The text without one definition for each of `deleted` that says the
    /// same, or nil with nothing left. The rest is as it was written.
    func leavingOut(_ deleted: [Definition]) -> String? {
        var left = self
        for gone in deleted {
            guard let place = left.definitions.firstIndex(where: {
                $0.label == gone.label && LampExactID.same($0.words, gone.words)
            }) else { continue }
            left.definitions.remove(at: place)
        }
        left.keepNumberAbove()
        return left.definitions.count == definitions.count ? field : left.text.map(Self.trimmingEnd)
    }

    /// Words above that would now be read under another number are written
    /// as the definition of theirs, so a marker still finds them.
    private mutating func keepNumberAbove(beside added: [Definition] = []) {
        guard let first = definitions.first, first.isPlain,
              Self.numberAbove(definitions.dropFirst() + added) != first.label else { return }
        definitions[0].raw = LampPersonalMarkdownWriter.footnoteDefinitions([(id: first.label, content: first.content)])
    }

    /// The field as this app's list: the first of each label.
    var list: [DevotionalFootnote]? {
        var seen: Set<String> = []
        let list = definitions.filter { seen.insert($0.label).inserted }
            .map { DevotionalFootnote(id: $0.label, content: .plain($0.content)) }
        return list.isEmpty ? nil : list
    }

    private var text: String? {
        definitions.isEmpty ? nil : definitions.map(\.raw).joined(separator: "\n")
    }

    // MARK: Lines

    /// By scalar: a carriage return and its newline are one character.
    private static func lines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    }

    private static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    private static func trimmingEnd(_ text: String) -> String {
        String(text.reversed().drop(while: \.isWhitespace).reversed())
    }

    static func words(_ content: String) -> String {
        var words: [String] = []
        for line in lines(content.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty || words.last != "" { words.append(line) }
        }
        return words.joined(separator: "\n")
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
        self.footnotesJson = devotional.footnotesText.flatMap { StoredJSON.string($0) }
            ?? devotional.ownFootnotes.flatMap { StoredJSON.string($0) }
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

        let body = markdownContent ?? LampPortableDevotionalMedia.plainMarkdown(from: contentJson)
        let list = footnotesJson.flatMap { try? JSONDecoder().decode([DevotionalFootnote].self, from: Data($0.utf8)) }
        let (footnotes, footnotesText) = footnotesJson.flatMap(Devotional.footnotesText(fromStoredJSON:))
            .map { Devotional.reading(footnotesText: $0, body: body) } ?? (Devotional.reading(list: list, body: body), nil)

        // An entry this version can't read costs its own picture and no
        // others on the page. The next save here writes the list without it,
        // for every device. A list with nothing it can read is none at all.
        var media: [DevotionalMediaReference]? = mediaJson.flatMap { json in
            let read = DevotionalMediaReference.list(fromJSON: json)
            guard read.isEmpty else { return read }
            return try? JSONDecoder().decode([DevotionalMediaReference].self, from: Data(json.utf8))
        }

        // A Mac writing can name a picture only in Markdown. Use the
        // authored link as its ID, as the portable exporter does, without
        // discarding richer metadata or changing the stored row.
        if let markdownContent, markdownContent.contains("lamp-media://") {
            var listed = Set((media ?? []).map { LampExactID($0.id) })
            for link in Devotional.portableReferences(in: markdownContent, owner: id)
            where listed.insert(LampExactID(link.id)).inserted {
                if media == nil { media = [] }
                media?.append(Devotional.entry(for: link))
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
            footnotesText: footnotesText,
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

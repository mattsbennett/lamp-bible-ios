import SwiftUI
import LampCore
import LampModuleKit

/// Sets a book's text as the phone shows it, from what core says each stretch
/// is (`LampBookTextResolver`): links in the forms this reader opens, footnote
/// markers small and raised, page markers small and grey, original-language
/// words in their colour.
///
/// Small capitals are not set here: they take the face, scale and weight of
/// wherever the text is drawn, which only the view knows
/// (`settingSmallCaps(in:font:)`, drawn by `BookInlineText`).
struct BookTextStyler: Sendable {
    let footnoteNumbers: [String: Int]
    let fontSize: Double
    /// The book the text is in: what a link's target that names no module
    /// means.
    let moduleID: String
    /// The kind of module the text is in, including `dictionary`: what a
    /// link's target that names no kind means (`LampLinkTarget.destination(in:)`).
    /// A bare passage is a note in a commentary and nowhere in a book; a bare
    /// section is a place in a book and nowhere in a commentary.
    let containingKind: String
    /// The translation whose numbering a passage is written in, where the
    /// text is a translation's own (a footnote): its passages then open in
    /// it, unmapped, by a translation-named verse link
    /// (`verseURL(_:translationID:)`). Nil for a book's or a commentary's,
    /// whose passages name none.
    let scriptureTranslationID: String?

    init(
        footnoteNumbers: [String: Int], fontSize: Double, moduleID: String, containingKind: String = "book",
        scriptureTranslationID: String? = nil
    ) {
        self.footnoteNumbers = footnoteNumbers
        self.fontSize = fontSize
        self.moduleID = moduleID
        self.containingKind = containingKind
        self.scriptureTranslationID = scriptureTranslationID
    }

    /// `lampbible://verse/<start>[/<end>]?translation=<id>`: a passage named
    /// by its translation, which `ModuleTextLink` reads as
    /// `.passage(…, translationID:)`, so the preview shows it unmapped.
    static func verseURL(_ passage: LampBookPassage, translationID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "lampbible"
        components.host = "verse"
        components.path = "/\(passage.start)" + (passage.end.map { "/\($0)" } ?? "")
        components.queryItems = [URLQueryItem(name: "translation", value: translationID)]
        return components.url
    }

    /// A marker's link to its note: the id as one path component, with
    /// every character but letters, digits and `-._~` escaped, so a `/` or a
    /// `%` in it reads back as itself (`footnoteID(in:)`).
    static func footnoteURL(_ id: String) -> URL? {
        id.addingPercentEncoding(withAllowedCharacters: footnoteIDAllowed)
            .flatMap { URL(string: "lampbible://book-footnote/\($0)") }
    }

    private static let footnoteIDAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
    )

    /// The footnote a marker's link (`footnoteURL(_:)`) names, exactly, or
    /// nil for any other link: what a view drawing the text looks up on a
    /// tap. Its path decoded once: `lastPathComponent` cut an id at a `/`
    /// and, decoded again, read an escape in one as the character. Found by
    /// Codex.
    static func footnoteID(in url: URL) -> String? {
        guard url.host == "book-footnote",
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              path.hasPrefix("/"), path.count > 1
        else { return nil }
        return String(path.dropFirst()).removingPercentEncoding
    }

    func text(_ content: BookAnnotatedText) -> AttributedString {
        styled(LampBookTextResolver.resolve(
            content, footnoteNumbers: footnoteNumbers, containingKind: containingKind
        ))
    }

    /// A text core has already resolved (`LampBookTextResolver.resolve`,
    /// or `LampVerseFootnote.resolvedContent`), set as `text(_:)` sets one.
    func styled(_ resolved: AttributedString) -> AttributedString {
        var value = resolved

        // A link to a place in a book, or to a commentary's note or front
        // matter, opens it here, in place of its address (`placeURL(for:)`).
        // A target naming no single place, or none, leaves the address. A
        // scripture annotation's note (`bookScriptureTarget`) takes its
        // passage's place below.
        // Adjacent links to the same entry can have different web addresses.
        let places = value.runs[LampBookTextAttributes.LinkTarget.self, AttributeScopes.FoundationAttributes.LinkAttribute.self]
            .compactMap { target, address, range -> (URL, Range<AttributedString.Index>)? in
                guard let target, let url = placeURL(for: target) else { return nil }
                if url.host == "dictionary", let address, Self.isWebAddress(address) {
                    return (url.appending(queryItems: [URLQueryItem(name: "otherwise", value: address.absoluteString)]), range)
                }
                return (url, range)
            }

        // Before the book's own links are added: only a link to the web
        // leaves the app, so only it is underlined; not one of Lamp's own
        // written as its address, a place in a book or a commentary's note,
        // which opens here as a target does (`ModuleTextLink`).
        let webLinks = value.runs[AttributeScopes.FoundationAttributes.LinkAttribute.self]
            .compactMap { run in run.0.flatMap { LampApplicationLink.isLampLink($0) ? nil : run.1 } }
        for range in webLinks { value[range].underlineStyle = .single }
        for (url, range) in places {
            value[range].link = url
            value[range].underlineStyle = nil
        }

        // A passage with a note ("see note on…") opens the note, by the
        // note's address; one without, its verses. Core sets the two as one
        // pair, so a run's note is its own passage's.
        let passages = value.runs[LampBookTextAttributes.Scripture.self, LampBookTextAttributes.ScriptureTarget.self]
            .compactMap { passage, note, range in passage.map { ($0, note, range) } }
        for (passage, note, range) in passages {
            value[range].link = note.flatMap(placeURL(for:))
                ?? scriptureTranslationID.flatMap { Self.verseURL(passage, translationID: $0) }
                ?? passage.verseURL
        }

        let marks = value.runs[LampBookTextAttributes.Footnote.self]
            .compactMap { run in run.0.map { ($0, run.1) } }
        for (mark, range) in marks {
            value[range].link = Self.footnoteURL(mark.id)
            if mark.isMarker {
                value[range].font = Font.system(size: fontSize * 0.68, weight: .medium)
                value[range].baselineOffset = fontSize * 0.3
            }
        }

        let words = value.runs[LampBookTextAttributes.OriginalLanguage.self]
            .compactMap { run in run.0.map { ($0, run.1) } }
        for (word, range) in words {
            value[range].foregroundColor = Color.lampOriginalLanguage
            value[range].underlineStyle = .single
            if let key = word.strongs,
               let encodedKey = key.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                value[range].link = URL(string: "lampbible://strongs/\(encodedKey)")
            }
        }

        let underlined = value.runs[LampBookTextAttributes.Underline.self]
            .compactMap { run in run.0 == true ? run.1 : nil }
        for range in underlined { value[range].underlineStyle = .single }

        let pages = value.runs[LampBookTextAttributes.Page.self]
            .compactMap { run in run.0 == nil ? nil : run.1 }
        for range in pages {
            value[range].font = Font.system(size: fontSize * 0.7)
            value[range].foregroundColor = Color.secondary
        }
        return value
    }

    private static func isWebAddress(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        return scheme == "https" || scheme == "http"
    }

    /// Only a web address can be opened in place of a missing dictionary entry.
    static func dictionaryFallback(in url: URL) -> URL? {
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "otherwise" })?.value,
              let address = URL(string: value), isWebAddress(address) else { return nil }
        return address
    }

    /// The link a target opens: `lampbible://book?…` for a section of a
    /// book, `lampbible://commentary?…` for a commentary's note or a section
    /// of its front matter, as core writes them
    /// (`LampApplicationLink.placeURL`). Nil for a target naming no single
    /// place. Read in a module of `containingKind`, so in a commentary a
    /// target must name its book, and a bare passage is one of its own
    /// notes.
    func placeURL(for target: LampLinkTarget) -> URL? {
        LampApplicationLink(target: target, containingKind: containingKind, containingModuleID: moduleID)?.placeURL
    }

    /// The text with each small-capital run (`bookSmallCaps`) set in small
    /// capitals of `font`, the face the text is drawn in, and every other run
    /// left as it was. Books mark the capitals as written ("ORD" in "LORD"),
    /// so capitals become small ones; lowercase letters do too, should a book
    /// mark them. A face with no small capitals draws the letters as written:
    /// the system's sans italic has none, so a quotation's "LORD" stays in
    /// full capitals in the sans typeface.
    static func settingSmallCaps(in text: AttributedString, font: Font) -> AttributedString {
        let ranges = text.runs[LampBookTextAttributes.SmallCaps.self]
            .compactMap { run in run.0 == true ? run.1 : nil }
        guard !ranges.isEmpty else { return text }
        var text = text
        for range in ranges { text[range].font = font.smallCaps() }
        return text
    }

    static func settingSuperscripts(
        in text: AttributedString, pointSize: Double, raisedFont: @autoclosure () -> Font
    ) -> AttributedString {
        let runs = text.runs[LampBookTextAttributes.Superscript.self, LampBookTextAttributes.SmallCaps.self]
            .compactMap { raised, caps, range in raised == true ? (range, caps == true) : nil }
        guard !runs.isEmpty else { return text }
        var text = text
        let font = raisedFont()
        for (range, caps) in runs {
            text[range].font = caps ? font.smallCaps() : font
            text[range].baselineOffset = pointSize * 0.3
        }
        return text
    }
}

/// Keep the face and weight at both sizes, including on iOS 18 where a
/// SwiftUI font cannot be resized.
struct BookInlineText: View {
    let text: AttributedString
    let font: Font
    let pointSize: Double
    let weight: Font.Weight
    let design: Font.Design

    init(text: AttributedString, style: BookTextStyle, scale: Double = 1, weight: Font.Weight = .regular) {
        self.text = text
        font = style.font(scale, weight: weight)
        pointSize = style.fontSize * scale
        self.weight = weight
        design = style.typeface.design
    }

    init(text: AttributedString, bodySize: Double) {
        self.text = text
        font = .body
        pointSize = bodySize
        weight = .regular
        design = .default
    }

    var drawnText: AttributedString {
        BookTextStyler.settingSuperscripts(
            in: BookTextStyler.settingSmallCaps(in: text, font: font), pointSize: pointSize,
            raisedFont: .system(size: pointSize * 0.68, weight: weight, design: design)
        )
    }

    var body: some View {
        Text(drawnText).font(font)
    }
}

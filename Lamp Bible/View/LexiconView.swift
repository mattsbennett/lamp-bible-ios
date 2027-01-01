//
//  LexiconView.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-29.
//

import SwiftUI
import Combine
import GRDB
import LampCore
import os
import struct LampModuleKit.LampExactID
import enum LampModuleKit.LampDictionaryKeyType

// MARK: - First Match Scroll Offset

/// Preference key to collect first match offset from text views for scroll-to-match
private struct FirstMatchOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        // Take the first non-nil value (we only want the first match)
        if value == nil {
            value = nextValue()
        }
    }
}

/// Helper to find UIScrollView in the view hierarchy and scroll to offset
private struct ScrollToOffsetHelper {
    static func scrollToOffset(_ offset: CGFloat, in view: UIView?, animated: Bool = true) {
        guard let scrollView = findScrollView(in: view) else { return }
        // Clamp to max scroll offset to avoid scrolling past content
        let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let targetY = min(max(0, offset - 120), maxScrollY)
        scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
    }

    private static func findScrollView(in view: UIView?) -> UIScrollView? {
        guard let view = view else { return nil }
        if let scrollView = view as? UIScrollView {
            return scrollView
        }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) {
                return found
            }
        }
        return nil
    }
}

/// UIViewRepresentable to capture the hosting view for scroll access
private struct ScrollViewFinder: UIViewRepresentable {
    var onScrollViewFound: (UIScrollView?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            var current: UIView? = uiView
            while let view = current {
                if let scrollView = view as? UIScrollView {
                    onScrollViewFound(scrollView)
                    return
                }
                current = view.superview
            }
            onScrollViewFound(nil)
        }
    }
}

// MARK: - Strong's Reference Linked Text

extension String: @retroactive Identifiable {
    public var id: String { self }
}

// MARK: - Lexicon Text Renderer (URL-based links like CommentaryRenderer)

/// Renders lexicon definition text to NSAttributedString with tappable URL links
/// Uses lampbible:// URL scheme for consistent handling across the app
struct LexiconTextRenderer {

    struct Style {
        var fontSize: CGFloat = 17
        /// Verse references.
        var linkColor: UIColor = .lampLink
        /// Strong's and BDB references, which open the lexicon.
        var originalLanguageColor: UIColor = .lampOriginalLanguageInText
        var textColor: UIColor = .label
        var lineSpacing: CGFloat = 6
        var paragraphSpacing: CGFloat = 8
        var searchTerms: [String] = []

        /// In the tool panel's typeface, as every dictionary sheet is.
        var toolText = LampToolText.current
        var font: UIFont { toolText.uiFont(size: fontSize) }
    }

    struct RenderResult {
        let attributedString: NSAttributedString
        let tappableItems: [LexiconTappableItem]
    }

    /// What the text's links open, as `render` numbers them.
    static func items(_ text: String, references: [VerseRef]?, baseOffset: Int) -> [LexiconTappableItem] {
        render(text, references: references, baseOffset: baseOffset).tappableItems
    }

    /// Render plain text with embedded references to NSAttributedString
    /// Parses Strong's (H1234, G5678), verse refs, and BDB refs into tappable links
    /// URLs include indices for prev/next navigation: lampbible://type/index/value
    static func render(_ text: String, references: [VerseRef]? = nil, style: Style = Style(), baseOffset: Int = 0) -> RenderResult {
        #if DEBUG
        LexiconDefinition.noteBuilt(text)
        #endif
        let segments = references != nil
            ? parseLinkedTextWithReferences(text, references: references)
            : parseLinkedTextSegments(text)

        let result = NSMutableAttributedString()
        var tappableItems: [LexiconTappableItem] = []
        var itemIndex = baseOffset
        let font = style.font

        // Paragraph style
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = style.lineSpacing
        paragraphStyle.paragraphSpacing = style.paragraphSpacing
        paragraphStyle.baseWritingDirection = .leftToRight

        for segment in segments {
            switch segment {
            case .text(let str):
                result.append(NSAttributedString(string: str, attributes: [
                    .font: font,
                    .foregroundColor: style.textColor,
                    .paragraphStyle: paragraphStyle
                ]))

            case .strongs(let ref):
                // URL: lampbible://strongs/index/ref
                if let url = URL(string: "lampbible://strongs/\(itemIndex)/\(ref)") {
                    result.append(NSAttributedString(string: ref, attributes: [
                        .font: font,
                        .foregroundColor: style.originalLanguageColor,
                        .paragraphStyle: paragraphStyle,
                        .link: url
                    ]))
                } else {
                    result.append(NSAttributedString(string: ref, attributes: [
                        .font: font,
                        .foregroundColor: style.originalLanguageColor,
                        .paragraphStyle: paragraphStyle
                    ]))
                }
                tappableItems.append(LexiconTappableItem(index: itemIndex, type: .strongs(ref)))
                itemIndex += 1

            case .verseRef(let display, let verseId, let endVerseId, let fullRef):
                // URL: lampbible://verse/index/verseId or lampbible://verse/index/verseId/endVerseId
                let urlString = endVerseId != nil
                    ? "lampbible://verse/\(itemIndex)/\(verseId)/\(endVerseId!)"
                    : "lampbible://verse/\(itemIndex)/\(verseId)"
                if let url = URL(string: urlString) {
                    result.append(NSAttributedString(string: display, attributes: [
                        .font: font,
                        .foregroundColor: style.linkColor,
                        .paragraphStyle: paragraphStyle,
                        .link: url
                    ]))
                } else {
                    result.append(NSAttributedString(string: display, attributes: [
                        .font: font,
                        .foregroundColor: style.linkColor,
                        .paragraphStyle: paragraphStyle
                    ]))
                }
                tappableItems.append(LexiconTappableItem(index: itemIndex, type: .verseRef(display: display, verseId: verseId, endVerseId: endVerseId, fullRef: fullRef)))
                itemIndex += 1

            case .bdbRef(let bdbId):
                // URL: lampbible://lexicon/index/bdbId
                if let url = URL(string: "lampbible://lexicon/\(itemIndex)/\(bdbId)") {
                    result.append(NSAttributedString(string: bdbId, attributes: [
                        .font: font,
                        .foregroundColor: style.originalLanguageColor,
                        .paragraphStyle: paragraphStyle,
                        .link: url
                    ]))
                } else {
                    result.append(NSAttributedString(string: bdbId, attributes: [
                        .font: font,
                        .foregroundColor: style.originalLanguageColor,
                        .paragraphStyle: paragraphStyle
                    ]))
                }
                tappableItems.append(LexiconTappableItem(index: itemIndex, type: .bdbRef(bdbId)))
                itemIndex += 1
            }
        }

        // What the search matched, by core's rule, as its hit's snippet marked it.
        for range in LexiconSearchMarks.ranges(style.searchTerms, in: result) {
            result.markFindMatch(in: range)
        }

        return RenderResult(attributedString: result, tappableItems: tappableItems)
    }
}

// MARK: - Lexicon Text View (Efficient UITextView-based rendering)

/// Efficient text view for lexicon definitions using URL-based link handling
/// Much lighter than creating separate views for each tappable item
struct LexiconTextView: UIViewRepresentable {
    let text: String
    let references: [VerseRef]?
    let style: LexiconTextRenderer.Style
    let baseOffset: Int
    let onLinkTap: (Int) -> Void
    let onItemsParsed: (([LexiconTappableItem]) -> Void)?
    var shouldReportMatchOffset: Bool = false
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        // Apple's Writing Tools only with the AI features on.
        AIFeatures.shared.govern(textView)
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.linkTextAttributes = [:]  // Use attributes from attributed text
        textView.dataDetectorTypes = []
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        textView.layer.drawsAsynchronously = true
        textView.delegate = context.coordinator
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.onLinkTap = onLinkTap

        // Only rebuild if text changed
        if context.coordinator.lastText != text {
            context.coordinator.lastText = text
            context.coordinator.cachedSize = nil
            let renderResult = LexiconTextRenderer.render(text, references: references, style: style, baseOffset: baseOffset)
            textView.attributedText = renderResult.attributedString
            textView.invalidateIntrinsicContentSize()

            // Report parsed items
            DispatchQueue.main.async { [items = renderResult.tappableItems] in
                self.onItemsParsed?(items)
            }
        }

        // Report first match offset if requested
        if shouldReportMatchOffset, let callback = onFirstMatchOffset, !style.searchTerms.isEmpty {
            DispatchQueue.main.async {
                textView.layoutIfNeeded()
                if let matchRange = self.findFirstMatchRange(in: self.text) {
                    // Calculate rect for the match
                    if let start = textView.position(from: textView.beginningOfDocument, offset: matchRange.location),
                       let end = textView.position(from: start, offset: matchRange.length),
                       let textRange = textView.textRange(from: start, to: end) {
                        let rect = textView.firstRect(for: textRange)
                        if !rect.isNull && !rect.isInfinite {
                            callback(rect.origin.y)
                        }
                    }
                }
            }
        }
    }

    /// Find the first match range in the text
    private func findFirstMatchRange(in content: String) -> NSRange? {
        LexiconSearchMarks.ranges(style.searchTerms, in: content).min { $0.location < $1.location }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width

        if let cached = context.coordinator.cachedSize, abs(cached.width - width) < 1 {
            return cached
        }

        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let result = CGSize(width: width, height: size.height)
        context.coordinator.cachedSize = result
        return result
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTap: onLinkTap)
    }

    class Coordinator: NSObject, UITextViewDelegate {
        var onLinkTap: (Int) -> Void
        var lastText: String = ""
        var cachedSize: CGSize?

        init(onLinkTap: @escaping (Int) -> Void) {
            self.onLinkTap = onLinkTap
        }

        func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
            handleURL(URL)
            return false
        }

        private func handleURL(_ url: URL) {
            guard url.scheme == "lampbible" else { return }

            let pathComponents = url.pathComponents
            // URL format: lampbible://type/index/value[/optional]
            // pathComponents[0] is "/", pathComponents[1] is index
            guard pathComponents.count >= 2,
                  let index = Int(pathComponents[1]) else { return }

            onLinkTap(index)
        }
    }
}

// MARK: - Linked Text Segment Parsing

/// A segment of parsed text - either plain text, a Strong's reference, a verse reference, or a BDB cross-reference
enum LinkedTextSegment: Identifiable, Equatable {
    case text(String)
    case strongs(String)  // e.g., "H1234", "G5678"
    case verseRef(display: String, verseId: Int, endVerseId: Int? = nil, fullRef: String? = nil)  // parsed verse reference
    case bdbRef(String)  // e.g., "BDB871" - cross-reference to another BDB entry

    var id: String {
        switch self {
        case .text(let s): return "t_\(s.hashValue)"
        case .strongs(let s): return "s_\(s)"
        case .verseRef(let d, let v, _, _): return "v_\(d)_\(v)"
        case .bdbRef(let b): return "b_\(b)"
        }
    }
}


/// Parses text into segments, identifying Strong's numbers and verse references
private func parseLinkedTextSegments(_ text: String) -> [LinkedTextSegment] {
    var segments: [LinkedTextSegment] = []

    // Combined pattern for Strong's numbers and verse references
    // Strong's: H1234, G5678 (with optional angle brackets ⟨H1234⟩)
    // Verse refs: Book chapter:verse (handles parentheses, various book name formats)
    let strongsPattern = #"⟨[GH]\d+⟩|[GH]\d+"#
    let verseRefPattern = #"\(?\b([1-3]?\s*[A-Z][a-z]+\.?)\s+(\d+):(\d+)\)?"#

    let combinedPattern = "(\(strongsPattern))|(\(verseRefPattern))"

    guard let regex = try? NSRegularExpression(pattern: combinedPattern, options: []) else {
        return [.text(text)]
    }

    let nsRange = NSRange(text.startIndex..., in: text)
    var lastEnd = text.startIndex

    for match in regex.matches(in: text, range: nsRange) {
        guard let matchRange = Range(match.range, in: text) else { continue }

        // Add any text before this match
        if lastEnd < matchRange.lowerBound {
            let plainText = String(text[lastEnd..<matchRange.lowerBound])
            if !plainText.isEmpty {
                segments.append(.text(plainText))
            }
        }

        let matchedText = String(text[matchRange])

        // Check if it's a bracketed Strong's number ⟨H1234⟩
        if matchedText.hasPrefix("⟨") && matchedText.hasSuffix("⟩") {
            let strongsNum = String(matchedText.dropFirst().dropLast())
            segments.append(.strongs(strongsNum))
        }
        // Check if it's a bare Strong's number H1234 or G5678
        else if (matchedText.first == "H" || matchedText.first == "G"),
           matchedText.dropFirst().allSatisfy({ $0.isNumber }) {
            segments.append(.strongs(matchedText))
        }
        // Otherwise try parsing as a verse reference
        else if let parsed = parseVerseReference(matchedText) {
            segments.append(.verseRef(display: matchedText, verseId: parsed.verseId, endVerseId: nil, fullRef: nil))
        } else {
            // Couldn't parse as verse ref, treat as plain text
            segments.append(.text(matchedText))
        }

        lastEnd = matchRange.upperBound
    }

    // Add any remaining text
    if lastEnd < text.endIndex {
        let remaining = String(text[lastEnd...])
        if !remaining.isEmpty {
            segments.append(.text(remaining))
        }
    }

    return segments.isEmpty ? [.text(text)] : segments
}

/// Result of parsing a verse reference, including context for continuation refs (lexicon-specific)
private struct LexiconVerseRefContext {
    let verseId: Int
    let bookId: Int
    let chapter: Int
    let verse: Int
}

/// Parses a verse reference string into a verse ID, with optional context from previous reference
/// Context allows parsing continuation references like "14" when previous was "Daniel (4:12"
private func parseVerseReference(_ ref: String, context: LexiconVerseRefContext? = nil) -> LexiconVerseRefContext? {
    var source = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "(", with: "")
        .replacingOccurrences(of: ")", with: "")
    if source.rangeOfCharacter(from: .letters) == nil, let context {
        let book = LampBibleReferenceFormatter.bookAbbreviation(context.bookId)
        source = source.contains(":") ? "\(book) \(source)" : "\(book) \(context.chapter):\(source)"
    }
    guard let point = (try? LampReferenceParser.parse(source))?.start,
          let verse = point.verse else { return nil }
    return LexiconVerseRefContext(
        verseId: point.book * 1_000_000 + point.chapter * 1_000 + verse,
        bookId: point.book, chapter: point.chapter, verse: verse
    )
}



// MARK: - Enhanced Reference Parsing for User Dictionaries

/// Constructs a full reference string from a verse ID (e.g., 45007012 -> "Rom. 7:12")
private func formatVerseReference(verseId: Int) -> String {
    let components = LampBibleReferenceFormatter.components(of: verseId)
    return "\(LampBibleReferenceFormatter.bookAbbreviation(components.book)). \(components.chapter):\(components.verse)"
}

/// A passage's title, "Matt. 7:30–31": its end as a verse where it is in
/// the same chapter, else in full.
func passageTitle(start: Int, end: Int?) -> String {
    let first = formatVerseReference(verseId: start)
    guard let end, end != start else { return first }
    if end / 1000 == start / 1000 { return "\(first)–\(end % 1000)" }
    return "\(first)–\(formatVerseReference(verseId: end))"
}

/// Splits verse reference display text into optional prefix text and button display
/// For patterns like "Daniel (4:12", returns (prefix: "Daniel (", display: "4:12", fullRef: "Dan. 4:12")
/// For patterns like "Matt. 4:23", returns (prefix: nil, display: "Matt. 4:23", fullRef: "Matt. 4:23")
/// For continuation patterns like "14", returns (prefix: nil, display: "14", fullRef: "Dan. 4:14")
private func splitVerseRefDisplay(_ rawText: String, verseId: Int) -> (prefix: String?, display: String, fullRef: String) {
    // Always use formatted reference for popover title
    let fullRef = formatVerseReference(verseId: verseId)

    // Check if it's a continuation ref (just numbers, dashes, colons)
    let isContinuationRef = rawText.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "–" || $0 == ":" })
    if isContinuationRef {
        return (nil, rawText, fullRef)
    }

    // Check for pattern like "BookName (chapter:verse" - split into prefix and button
    // Pattern matches: "Daniel (4:12", "Genesis (1:1", etc.
    let parenPattern = #"^([1-3]?\s*[A-Za-z]+\.?\s*\()(\d+:\d+)"#
    if let regex = try? NSRegularExpression(pattern: parenPattern),
       let match = regex.firstMatch(in: rawText, range: NSRange(rawText.startIndex..., in: rawText)),
       let prefixRange = Range(match.range(at: 1), in: rawText),
       let chapterVerseRange = Range(match.range(at: 2), in: rawText) {
        let prefix = String(rawText[prefixRange])
        let chapterVerse = String(rawText[chapterVerseRange])
        return (prefix, chapterVerse, fullRef)
    }

    // Default: use the raw text as-is for display, formatted ref for popover
    return (nil, rawText, fullRef)
}

/// Parses text with annotated references for accurate linking
/// Format:
///   - Bible refs: ⟦Matt. 4:23⟧ - nth match maps to references[n]
///   - Strong's refs: ⟨G932⟩
///   - BDB cross-refs: ⦃BDB871⦄
/// The markers are stripped for display.
func parseLinkedTextWithReferences(_ text: String, references: [VerseRef]?) -> [LinkedTextSegment] {
    var segments: [LinkedTextSegment] = []
    var refIndex = 0
    let refs = references ?? []
    var previousReference: LexiconVerseRefContext?

    // Combined pattern for annotated references
    // ⟦...⟧ = Bible reference, ⟨...⟩ = Strong's reference, ⦃...⦄ = BDB cross-reference
    let pattern = #"⟦([^⟧]+)⟧|⟨([GH]\d+)⟩|⦃(BDB\d+)⦄"#

    guard let regex = try? NSRegularExpression(pattern: pattern) else {
        return [.text(text)]
    }

    let nsRange = NSRange(text.startIndex..., in: text)
    var lastEnd = text.startIndex

    for match in regex.matches(in: text, range: nsRange) {
        guard let matchRange = Range(match.range, in: text) else { continue }

        // Add any text before this match
        if lastEnd < matchRange.lowerBound {
            let plainText = String(text[lastEnd..<matchRange.lowerBound])
            if !plainText.isEmpty {
                segments.append(.text(plainText))
            }
        }

        // Check which group matched
        if let bibleRefRange = Range(match.range(at: 1), in: text) {
            // Bible reference: ⟦...⟧
            let rawDisplayText = String(text[bibleRefRange])
            if refIndex < refs.count {
                let ref = refs[refIndex]
                let verseId = ref.sv
                let endVerseId = ref.ev
                let last = LampBibleReferenceFormatter.components(of: ref.ev ?? ref.sv)
                previousReference = LexiconVerseRefContext(
                    verseId: ref.ev ?? ref.sv, bookId: last.book, chapter: last.chapter, verse: last.verse
                )

                // Split into optional prefix text and button display
                let (prefix, buttonDisplay, fullRef) = splitVerseRefDisplay(rawDisplayText, verseId: verseId)

                // Add prefix as plain text if present (e.g., "Daniel (")
                if let prefix = prefix {
                    segments.append(.text(prefix))
                }

                segments.append(.verseRef(display: buttonDisplay, verseId: verseId, endVerseId: endVerseId, fullRef: fullRef))
                refIndex += 1
            } else {
                // Fallback: try to parse the reference text directly
                if let parsed = parseVerseReference(rawDisplayText, context: previousReference) {
                    previousReference = parsed
                    let (prefix, buttonDisplay, fullRef) = splitVerseRefDisplay(rawDisplayText, verseId: parsed.verseId)
                    if let prefix = prefix {
                        segments.append(.text(prefix))
                    }
                    segments.append(.verseRef(display: buttonDisplay, verseId: parsed.verseId, endVerseId: nil, fullRef: fullRef))
                } else {
                    segments.append(.text(rawDisplayText))
                }
            }
        } else if let strongsRange = Range(match.range(at: 2), in: text) {
            // Strong's reference: ⟨G/H...⟩
            let strongsNum = String(text[strongsRange])
            segments.append(.strongs(strongsNum))
        } else if let bdbRange = Range(match.range(at: 3), in: text) {
            // BDB cross-reference: ⦃BDB...⦄
            let bdbId = String(text[bdbRange])
            segments.append(.bdbRef(bdbId))
        }

        lastEnd = matchRange.upperBound
    }

    // Add any remaining text
    if lastEnd < text.endIndex {
        let remaining = String(text[lastEnd...])
        if !remaining.isEmpty {
            segments.append(.text(remaining))
        }
    }

    return segments.isEmpty ? [.text(text)] : segments
}

/// Counts the number of popover items (Strong's refs + verse refs + BDB refs) in a text string
/// Used for computing offsets in cross-segment swipe navigation
func countPopoverItemsInText(_ text: String, references: [VerseRef]? = nil) -> Int {
    let segments = references != nil
        ? parseLinkedTextWithReferences(text, references: references)
        : parseLinkedTextSegments(text)

    var count = 0
    for segment in segments {
        switch segment {
        case .strongs, .verseRef, .bdbRef:
            count += 1
        case .text:
            break
        }
    }
    return count
}

/// Counts popover items in a user dictionary sense
/// For v2.0 annotated text, counts tappable annotations (scripture, strongs, lexiconRef)
/// For v1.0 plain text, counts markers (⟦...⟧, ⟨...⟩, ⦃...⦄)
func countPopoverItemsInSense(_ sense: DictionarySense, in lexicon: String? = nil) -> Int {
    countPopoverItemsInField(sense.displayedShortDefinition(in: lexicon), references: sense.references)
        + countPopoverItemsInField(sense.definition, references: sense.references)
        + countPopoverItemsInField(sense.derivation)
}

/// The popover items in a field as it is drawn: an annotated one's tappable
/// annotations, a plain one's markers.
func countPopoverItemsInField(_ field: FlexibleTextField?, references: [VerseRef]? = nil) -> Int {
    guard let field else { return 0 }
    return field.hasAnnotations
        ? countTappableAnnotations(field.asAnnotatedText)
        : countPopoverItemsInText(field.plainText, references: references)
}

/// Keep in step with the Mac's LampDictionarySenseText. A preview can end
/// in either kind of ellipsis, even in the middle of a word.
enum LampDictionarySenseText {
    /// Whether `short` says something `definition` doesn't already open with.
    static func showsShortDefinition(_ short: String?, beside definition: String?) -> Bool {
        guard let short = short.map(normalized), !short.isEmpty else { return false }
        guard let definition = definition.map(normalized), !definition.isEmpty else { return true }
        if short == definition { return false }
        let opening = trimmingEllipsis(short)
        guard !opening.isEmpty else { return false }
        return !definition.hasPrefix(opening)
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func trimmingEllipsis(_ text: String) -> String {
        var result = Substring(text)
        while let last = result.last, last == "…" || last == "." || last == " " {
            result = result.dropLast()
        }
        return String(result)
    }
}

extension DictionarySense {
    func displayedShortDefinition(in lexicon: String? = nil) -> FlexibleTextField? {
        // Bundled Strong's uses this slot for a preview of the KJV renderings
        // already listed below the definition, in both Greek and Hebrew.
        if lexicon == "strongs", definition != nil { return nil }
        return LampDictionarySenseText.showsShortDefinition(shortDefinitionText, beside: definitionText)
            ? shortDefinition : nil
    }

    var leadText: FlexibleTextField? {
        displayedShortDefinition() ?? definition
    }

    func matchingDefinition(_ terms: [String], in lexicon: String?) -> String? {
        if let short = displayedShortDefinition(in: lexicon), LexiconSearchMarks.matches(terms, short.plainText) {
            return "shortDefinition"
        }
        if let definitionText, LexiconSearchMarks.matches(terms, definitionText) {
            return "definition"
        }
        return nil
    }
}

/// Counts tappable annotations in annotated text as the definition view lays
/// them on: a scripture annotation one per passage, a Strong's number or a
/// lexicon reference one where it names something.
private func countTappableAnnotations(_ annotatedText: AnnotatedText) -> Int {
    guard let annotations = annotatedText.annotations else { return 0 }
    let length = annotatedText.text.unicodeScalars.count
    lazy var places = AnnotationPlaces(annotatedText.text)
    return annotations.reduce(0) { count, annotation in
        // In-range offsets always draw. For a broken range, count the link
        // only if the renderer can recover its position from its words.
        if annotation.start < 0 || annotation.start >= annotation.end || annotation.end > length {
            guard places.nsRange(of: annotation, byText: true) != nil else { return count }
        }
        switch annotation.type {
        case .scripture:
            return count + annotation.lexiconPassages.count
        case .strongs:
            return count + ((annotation.data?.strongs ?? annotation.id ?? "").isEmpty ? 0 : 1)
        case .lexiconRef:
            return count + (annotation.lexiconTarget == nil ? 0 : 1)
        default:
            return count
        }
    }
}

/// An entry's senses as the rows it is drawn by: every level of its outline
/// in print order, each with its depth (`DictionarySense.outline`). None when
/// no sense at any level says anything, so the entry's own fields are drawn.
func parseUserSensesStatic(_ json: String?) -> [DictionarySense] {
    displayRows(DictionarySense.senses(fromJSON: json))
}

private func displayRows(_ senses: [DictionarySense]) -> [DictionarySense] {
    let outline = DictionarySense.outline(senses)
    return outline.contains(where: \.hasOwnText) ? outline : []
}

/// Both the loader and the view use the same counts for swipe navigation.
/// LampReferenceParser needs no database or main-thread state.
func countPopoverItemsInEntry(_ entry: LexiconEntry, hasSenses: Bool, senses: [DictionarySense]) -> Int {
    var count = 0

    // Top-level definition (only for entries without multiple senses)
    if let def = entry.def, !def.isEmpty, !hasSenses {
        count += countPopoverItemsInText(def)
    }

    // Derivation (only for entries without multiple senses)
    if let deriv = entry.deriv, !deriv.isEmpty, !hasSenses {
        count += countPopoverItemsInText(deriv)
    }

    // Senses (BDB and user dictionaries use same format)
    if hasSenses {
        for sense in senses {
            count += countPopoverItemsInSense(sense, in: entry.lexiconKey)
        }
    }

    return count
}

/// Consolidated flow item - text segments combined, interactive elements separate
/// A view that displays text with tappable Strong's references, verse references, and BDB cross-references
/// Uses UITextView for proper text wrapping and link handling
/// Data for tappable items (stored for popover display)
struct LexiconTappableItem: Equatable, Identifiable {
    let index: Int
    let type: TappableItemType

    var id: Int { index }

    enum TappableItemType: Equatable {
        case strongs(String)
        case verseRef(display: String, verseId: Int, endVerseId: Int?, fullRef: String?)
        case bdbRef(String)  // BDB cross-reference (e.g., "BDB871")
        /// A lexicon entry cross-reference (e.g., "CWSD_G1234"), with the
        /// lexicon it was written in, which a bare key is looked up in first.
        case lexiconRef(String, source: String? = nil)
    }
}

struct LexiconSheetState: Equatable, Identifiable {
    let currentItem: LexiconTappableItem
    let allItems: [LexiconTappableItem]

    // Use a stable id so the sheet doesn't dismiss/reopen on navigation
    var id: String { "sheet" }

    var currentIndex: Int {
        allItems.firstIndex(where: { $0.index == currentItem.index }) ?? 0
    }

    var canNavigatePrev: Bool {
        currentIndex > 0
    }

    var canNavigateNext: Bool {
        currentIndex < allItems.count - 1
    }

    func withPrev() -> LexiconSheetState? {
        guard canNavigatePrev else { return nil }
        return LexiconSheetState(currentItem: allItems[currentIndex - 1], allItems: allItems)
    }

    func withNext() -> LexiconSheetState? {
        guard canNavigateNext else { return nil }
        return LexiconSheetState(currentItem: allItems[currentIndex + 1], allItems: allItems)
    }
}

// Type aliases for internal use
private typealias TappableItem = LexiconTappableItem
private typealias SheetState = LexiconSheetState

// MARK: - Dictionary Definition View (v2.0 Annotated Text Support)

/// Renders a dictionary definition field, supporting both plain text (v1.0) and annotated text (v2.0)
/// For annotated text, uses LexiconDefinitionText with sheet integration
/// For plain text, falls back to LinkedDefinitionText which parses inline patterns
struct DictionaryDefinitionView: View {
    let field: FlexibleTextField?
    let font: Font
    var fontSize: CGFloat? = nil
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var references: [VerseRef]? = nil
    var isCurrentPage: Bool = true
    var baseOffset: Int = 0
    var sharedSheetState: Binding<LexiconSheetState?>? = nil
    /// Every link of the page, in order, for the sheet's previous and next.
    var sharedAllItems: [LexiconTappableItem]? = nil
    var searchTerms: [String] = []  // Search terms to highlight
    var shouldReportMatchOffset: Bool = false  // Whether to report first match offset for scroll-to-match
    var scrollCoordinateSpace: String = "lexiconScroll"
    /// The lexicon the text is from, where its references are looked up first.
    var sourceLexicon: String? = nil

    // Track local state for annotated text (used when shared state not provided)
    @State private var tappableItems: [LexiconTappableItem] = []
    @State private var localSheetState: LexiconSheetState? = nil
    @State private var localMatchOffset: CGFloat? = nil  // Local Y offset of first match within text view

    // Use shared state if available, otherwise local
    private var effectiveSheetState: Binding<LexiconSheetState?> {
        if let shared = sharedSheetState {
            return shared
        }
        return $localSheetState
    }

    private var effectiveFontSize: CGFloat {
        fontSize ?? 15
    }

    var body: some View {
        if let field = field {
            if field.hasAnnotations, isCurrentPage {
                // Annotated text (v2.0 format) with sheet integration
                LexiconDefinitionText(
                    definition: LexiconDefinition(
                        text: field.asAnnotatedText, fontSize: effectiveFontSize, sourceLexicon: sourceLexicon,
                        baseOffset: baseOffset, searchTerms: searchTerms
                    ),
                    shouldReportMatchOffset: shouldReportMatchOffset,
                    onLinkTap: { index in
                        // Find the tapped item
                        let allItems = sharedAllItems ?? tappableItems
                        if let item = allItems.first(where: { $0.index == index }) {
                            effectiveSheetState.wrappedValue = LexiconSheetState(currentItem: item, allItems: allItems)
                        }
                    },
                    onItemsParsed: { items in
                        tappableItems = items
                    },
                    onFirstMatchOffset: shouldReportMatchOffset ? { offset in
                        localMatchOffset = offset
                    } : nil
                )
                // Report absolute match offset via preference when we have both local offset and geometry
                .background(
                    GeometryReader { geometry in
                        Color.clear
                            .preference(
                                key: FirstMatchOffsetPreferenceKey.self,
                                value: shouldReportMatchOffset && localMatchOffset != nil
                                    ? geometry.frame(in: .named(scrollCoordinateSpace)).minY + (localMatchOffset ?? 0)
                                    : nil
                            )
                    }
                )
                // Only show sheet locally if not using shared state
                .lampSheet(item: sharedSheetState == nil ? $localSheetState : .constant(nil)) { state in
                    annotatedSheetContent(state: state)
                        .presentationDetents([.fraction(0.3), .medium, .large])
                        .presentationDragIndicator(.visible)
                        .presentationContentInteraction(.scrolls)
                }
            } else if field.hasAnnotations {
                // Lightweight placeholder for non-current pages
                Text(field.plainText)
                    .font(font)
                    .foregroundStyle(.primary)
            } else {
                // Use existing LinkedDefinitionText for plain text (v1.0 backwards compatibility)
                LinkedDefinitionText(
                    text: field.plainText,
                    font: font,
                    fontSize: fontSize,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    references: references,
                    isCurrentPage: isCurrentPage,
                    baseOffset: baseOffset,
                    sharedSheetState: sharedSheetState,
                    sharedAllItems: sharedAllItems,
                    searchTerms: searchTerms,
                    shouldReportMatchOffset: shouldReportMatchOffset,
                    scrollCoordinateSpace: scrollCoordinateSpace
                )
            }
        }
    }

    @ViewBuilder
    private func annotatedSheetContent(state: LexiconSheetState) -> some View {
        let item = state.currentItem
        NavigationStack {
            ScrollView {
                LexiconSheetItemContent(
                    itemType: item.type,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse
                )
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .navigationTitle(sheetTitle(for: item))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        effectiveSheetState.wrappedValue = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let navigateAction = sheetNavigateAction(for: item) {
                        Button {
                            navigateAction()
                        } label: {
                            Image(systemName: "arrow.up.right")
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    if state.allItems.count > 1 {
                        Button(action: { navigateToPrev(state) }) {
                            Image(systemName: "chevron.left")
                                .font(.title3)
                                .padding(12)
                                .background(Circle().fill(Color.clear))
                                .contentShape(Circle())
                        }
                        .disabled(!state.canNavigatePrev)

                        Spacer()

                        Text("\(state.currentIndex + 1) of \(state.allItems.count)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .padding(.horizontal, 8)

                        Spacer()

                        Button(action: { navigateToNext(state) }) {
                            Image(systemName: "chevron.right")
                                .font(.title3)
                                .padding(12)
                                .background(Circle().fill(Color.clear))
                                .contentShape(Circle())
                        }
                        .disabled(!state.canNavigateNext)
                    }
                }
            }
        }
    }

    private func navigateToPrev(_ state: LexiconSheetState) {
        guard let newState = state.withPrev() else { return }
        effectiveSheetState.wrappedValue = newState
    }

    private func navigateToNext(_ state: LexiconSheetState) {
        guard let newState = state.withNext() else { return }
        effectiveSheetState.wrappedValue = newState
    }

    private func sheetTitle(for item: LexiconTappableItem) -> String {
        switch item.type {
        case .strongs(let ref):
            return ref
        case .verseRef(let display, let verseId, _, let fullRef):
            // Use fullRef if available, otherwise check if display is a short form like "v1"
            if let ref = fullRef, !ref.isEmpty {
                return ref.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            }
            // If display is short (e.g., "v1", "1", "14-15"), generate full reference from verseId
            let trimmed = display.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if trimmed.count < 10 && !trimmed.contains(where: { $0.isLetter && $0.isUppercase }) {
                // Looks like a short form - generate full reference
                return formatVerseReference(verseId)
            }
            return trimmed
        case .bdbRef(let bdbId):
            return bdbId
        case .lexiconRef(let lexiconId, _):
            return lexiconId
        }
    }

    /// Format a verse ID (BBCCCVVV) into a human-readable reference like "Gen 1:1"
    private func formatVerseReference(_ verseId: Int) -> String {
        LampBibleReferenceFormatter.describeRange(from: verseId, to: verseId)
    }

    private func sheetNavigateAction(for item: LexiconTappableItem) -> (() -> Void)? {
        switch item.type {
        case .strongs(let ref):
            if let onSearch = onSearchStrongs {
                return { onSearch(ref) }
            }
        case .verseRef(_, let verseId, _, _):
            if let onNavigate = onNavigateToVerse {
                return { onNavigate(verseId) }
            }
        case .bdbRef:
            return nil  // BDB entries don't have external navigation
        case .lexiconRef:
            return nil  // Lexicon entries don't have external navigation yet
        }
        return nil
    }
}

struct LinkedDefinitionText: View {
    let text: String
    let font: Font
    var fontSize: CGFloat? = nil  // Explicit font size (for UIKit rendering)
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var references: [VerseRef]? = nil
    var isCurrentPage: Bool = true

    // Base offset for indexing (global index for cross-segment navigation)
    var baseOffset: Int = 0

    // Shared state for cross-segment navigation (optional)
    // When provided, this view contributes to shared navigation instead of standalone
    var sharedSheetState: Binding<LexiconSheetState?>? = nil
    /// Every link of the page, in order, for the sheet's previous and next.
    var sharedAllItems: [LexiconTappableItem]? = nil

    // Search terms to highlight
    var searchTerms: [String] = []

    // Whether this view should report its first match offset for scroll-to-match
    var shouldReportMatchOffset: Bool = false
    var scrollCoordinateSpace: String = "lexiconScroll"

    // Track local state (used only when shared state is not provided)
    @State private var tappableItems: [TappableItem] = []
    @State private var localSheetState: SheetState? = nil
    @State private var localMatchOffset: CGFloat? = nil  // Local Y offset of first match within text view

    // Use shared state if available, otherwise local
    private var effectiveSheetState: Binding<SheetState?> {
        if let shared = sharedSheetState {
            return shared
        }
        return $localSheetState
    }

    private func displayTitle(for fullRef: String?, display: String) -> String {
        let ref = fullRef ?? display
        return ref.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
    }

    private func navigateToPrev() {
        guard let current = effectiveSheetState.wrappedValue, let newState = current.withPrev() else { return }
        effectiveSheetState.wrappedValue = newState
    }

    private func navigateToNext() {
        guard let current = effectiveSheetState.wrappedValue, let newState = current.withNext() else { return }
        effectiveSheetState.wrappedValue = newState
    }

    /// Build style for LexiconTextView from font/fontSize
    private var textStyle: LexiconTextRenderer.Style {
        let effectiveFontSize = fontSize ?? fontPointSize(from: font)
        return LexiconTextRenderer.Style(
            fontSize: effectiveFontSize,
            // The tool panel's line spacing, which every sheet takes.
            lineSpacing: LampToolText.current.lineSpacing,
            paragraphSpacing: LampToolText.current.paragraphSpacing,
            searchTerms: searchTerms
        )
    }

    private func fontPointSize(from font: Font) -> CGFloat {
        switch font {
        case .largeTitle: return 34
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .body: return 17
        case .callout: return 16
        case .subheadline: return 15
        case .footnote: return 13
        case .caption: return 12
        case .caption2: return 11
        default: return 17
        }
    }

    var body: some View {
        // isCurrentPage is now debounced at parent level - only true when swipe finishes
        if isCurrentPage {
            textView
            // Report absolute match offset via preference when we have both local offset and geometry
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .preference(
                            key: FirstMatchOffsetPreferenceKey.self,
                            value: shouldReportMatchOffset && localMatchOffset != nil
                                ? geometry.frame(in: .named(scrollCoordinateSpace)).minY + (localMatchOffset ?? 0)
                                : nil
                        )
                }
            )
            // Only show sheet locally if not using shared state
            .lampSheet(item: sharedSheetState == nil ? $localSheetState : .constant(nil)) { state in
                sheetContent(state: state)
                    .presentationDetents([.fraction(0.3), .medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
            }
        }
        // No placeholder - parent view handles loading state
    }

    private var definition: LexiconDefinition {
        LexiconDefinition(
            text: AnnotatedText(text: text), fontSize: textStyle.fontSize, baseOffset: baseOffset,
            searchTerms: searchTerms, isPlain: true, references: references
        )
    }

    @ViewBuilder
    private var textView: some View {
        let open = { (index: Int) in
            // Find the tapped item
            if let item = tappableItems.first(where: { $0.index == index }) {
                // Use shared items if available, otherwise local items
                let allItems = sharedAllItems ?? tappableItems
                effectiveSheetState.wrappedValue = SheetState(currentItem: item, allItems: allItems)
            }
        }
        let report = shouldReportMatchOffset ? { (offset: CGFloat) in localMatchOffset = offset } : nil
        if LexiconDefinition.isLong(text) {
            LexiconDefinitionText(
                definition: definition, shouldReportMatchOffset: shouldReportMatchOffset,
                onLinkTap: open, onItemsParsed: { tappableItems = $0 }, onFirstMatchOffset: report
            )
        } else {
            LexiconTextView(
                text: text, references: references, style: textStyle, baseOffset: baseOffset,
                onLinkTap: open, onItemsParsed: { tappableItems = $0 },
                shouldReportMatchOffset: shouldReportMatchOffset, onFirstMatchOffset: report
            )
        }
    }

    @ViewBuilder
    private func sheetContent(state: SheetState) -> some View {
        let item = state.currentItem
        NavigationStack {
            ScrollView {
                LexiconSheetItemContent(
                    itemType: item.type,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse
                )
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .navigationTitle(sheetTitle(for: item))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        effectiveSheetState.wrappedValue = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let navigateAction = sheetNavigateAction(for: item) {
                        Button {
                            navigateAction()
                        } label: {
                            Image(systemName: "arrow.up.right")
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    if state.allItems.count > 1 {
                        Button(action: navigateToPrev) {
                            Image(systemName: "chevron.left")
                                .font(.title3)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .disabled(!state.canNavigatePrev)

                        Spacer()

                        Text("\(state.currentIndex + 1) of \(state.allItems.count)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .padding(.horizontal, 8)

                        Spacer()

                        Button(action: navigateToNext) {
                            Image(systemName: "chevron.right")
                                .font(.title3)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .disabled(!state.canNavigateNext)
                    }
                }
            }
        }
    }

    private func sheetTitle(for item: TappableItem) -> String {
        switch item.type {
        case .strongs(let ref):
            return ref
        case .verseRef(let display, let verseId, _, let fullRef):
            // Use fullRef if available, otherwise check if display is a short form like "v1"
            if let ref = fullRef, !ref.isEmpty {
                return ref.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            }
            // If display is short (e.g., "v1", "1", "14-15"), generate full reference from verseId
            let trimmed = display.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if trimmed.count < 10 && !trimmed.contains(where: { $0.isLetter && $0.isUppercase }) {
                return formatVerseReference(verseId)
            }
            return trimmed
        case .bdbRef(let bdbId):
            return bdbId
        case .lexiconRef(let lexiconId, _):
            return lexiconId
        }
    }

    /// Format a verse ID (BBCCCVVV) into a human-readable reference like "Gen 1:1"
    private func formatVerseReference(_ verseId: Int) -> String {
        LampBibleReferenceFormatter.describeRange(from: verseId, to: verseId)
    }

    private func sheetNavigateAction(for item: TappableItem) -> (() -> Void)? {
        switch item.type {
        case .strongs:
            return nil  // Strong's entries don't navigate
        case .verseRef(_, let verseId, _, _):
            guard onNavigateToVerse != nil else { return nil }
            return {
                effectiveSheetState.wrappedValue = nil
                onNavigateToVerse?(verseId)
            }
        case .bdbRef:
            return nil  // BDB entries don't navigate externally
        case .lexiconRef:
            return nil  // Lexicon entries don't navigate externally
        }
    }

}

/// Popover view for BDB cross-references
/// Unified content view for lexicon sheet items (Strong's, verse refs, BDB refs)
/// Used consistently across all sheet contexts for uniform styling
private struct LexiconSheetItemContent: View {
    let itemType: LexiconTappableItem.TappableItemType
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil

    /// The tool panel's text size, which every dictionary sheet takes.
    private var baseFontSize: CGFloat {
        LampToolText.current.size
    }

    // Scaled fonts (matching LexiconEntryView +5% scaling)
    private var titleFont: Font { .system(size: baseFontSize * 1.47, design: LampToolText.current.design) }
    private var headlineFont: Font { .system(size: baseFontSize * 1.155, design: LampToolText.current.design) }
    private var bodyFont: Font { .system(size: baseFontSize * 1.024, design: LampToolText.current.design) }
    private var subheadlineFont: Font { .system(size: baseFontSize * 0.924, design: LampToolText.current.design) }
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }
    private var caption2Font: Font { .system(size: baseFontSize * 0.735, design: LampToolText.current.design) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch itemType {
            case .strongs(let ref):
                StrongsRefContent(
                    strongsNum: ref,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    baseFontSize: baseFontSize
                )

            case .verseRef(let display, let verseId, let endVerseId, let fullRef):
                VerseRefContent(
                    display: display,
                    verseId: verseId,
                    endVerseId: endVerseId,
                    fullRef: fullRef,
                    translationId: translationId,
                    onNavigate: onNavigateToVerse != nil ? { onNavigateToVerse?(verseId) } : nil,
                    baseFontSize: baseFontSize
                )

            case .bdbRef(let bdbId):
                BDBRefContent(
                    bdbId: bdbId,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    baseFontSize: baseFontSize
                )

            case .lexiconRef(let lexiconId, let source):
                LexiconRefContent(
                    lexiconId: lexiconId,
                    source: source,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    baseFontSize: baseFontSize
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Strong's reference content for sheet display: the entry set as the
/// dictionary sheet sets it, so a number followed from an entry opens on the
/// same lexicon name, serif word and chips as the entry it came from.
private struct StrongsRefContent: View {
    let strongsNum: String
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var baseFontSize: CGFloat = 17

    @State private var hitCount: Int? = nil
    /// The first lexicon's entry, looked up once off the main
    /// thread rather than on every render (the hit count's arrival is one).
    @State private var loaded: LexiconEntry?
    @State private var loadedKey: LampExactID?

    private func loadEntry() async {
        let key = strongsNum
        // The reader's first lexicon for the key's language, as the word's
        // own sheet opens on, hidden ones skipped: the first entry found was
        // whichever came back first, often Strong's over the reader's own
        // dictionary placed above it.
        let result = await Task.detached(priority: .userInitiated) { () -> LexiconEntry? in
            let settings = UserDatabase.shared.getSettings()
            let isHebrew = LampStrongsKey.normalized(key).hasPrefix("H")
            let order = isHebrew ? settings.hebrewLexiconOrder : settings.greekLexiconOrder
            let hidden = isHebrew ? settings.hiddenHebrewLexicons : settings.hiddenGreekLexicons
            return visibleLexiconEntries(for: key, orderString: order, hiddenString: hidden).first
                ?? LexiconLookup.sortedEntries(for: key, orderString: order).first
        }.value
        guard !Task.isCancelled else { return }
        loaded = result
        hitCount = nil
        loadedKey = LampExactID(key)
    }

    /// Off the main thread: a count reads every verse that may tag the key.
    private func loadHitCount() async {
        guard let transId = translationId else { return }
        let key = strongsNum
        let count = await Task.detached(priority: .userInitiated) {
            (try? TranslationDatabase.shared.countStrongsOccurrences(translationId: transId, strongsNum: key)) ?? 0
        }.value
        guard !Task.isCancelled else { return }
        hitCount = count
    }

    var body: some View {
        ZStack {
            if loadedKey != LampExactID(strongsNum) {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if let loaded {
                LexiconEntryView(
                    entry: loaded,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    baseFontSize: baseFontSize,
                    hitCount: hitCount
                )
                .task { await loadHitCount() }
            } else {
                Text("Entry not found: \(strongsNum)")
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: LampExactID(strongsNum)) { await loadEntry() }
    }
}

/// Verse reference content for sheet display
private struct VerseRefContent: View {
    let display: String
    let verseId: Int
    let endVerseId: Int?
    let fullRef: String?
    var translationId: String? = nil
    var onNavigate: (() -> Void)? = nil
    var baseFontSize: CGFloat = 17

    // Scaled fonts
    private var bodyFont: Font { .system(size: baseFontSize * 1.024, design: LampToolText.current.design) }
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }

    /// The verses and the translation's name, read once off the main thread
    /// rather than on every render.
    @State private var verses: [TranslationVerse] = []
    @State private var translationName: String?
    @State private var hasLoaded = false

    private func load() async {
        guard let transId = translationId else {
            hasLoaded = true
            return
        }
        let startId = verseId
        let endId = endVerseId ?? verseId
        let (loadedVerses, name) = await Task.detached(priority: .userInitiated) {
            (
                (try? TranslationDatabase.shared.getVerseRange(
                    translationId: transId,
                    startRef: startId,
                    endRef: endId
                )) ?? [],
                (try? TranslationDatabase.shared.getTranslation(id: transId))?.name
            )
        }.value
        guard !Task.isCancelled else { return }
        verses = loadedVerses
        translationName = name
        hasLoaded = true
    }

    private var versesText: AttributedString {
        if verses.isEmpty {
            var notFound = AttributedString("Verse not found")
            notFound.foregroundColor = .secondary
            return notFound
        }

        var result = AttributedString()
        for (index, verse) in verses.enumerated() {
            var verseNum = AttributedString("\(verse.verse)")
            verseNum.font = captionFont
            verseNum.foregroundColor = .secondary
            verseNum.baselineOffset = 4

            var text = AttributedString(" " + verse.text)
            text.font = bodyFont

            result.append(verseNum)
            result.append(text)

            if index < verses.count - 1 {
                result.append(AttributedString("  "))
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasLoaded {
                Text(versesText)
                    .lineSpacing(LampToolText.current.lineSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }

            if let name = translationName {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .task(id: VerseRefKey(translationId: translationId, start: verseId, end: endVerseId)) {
            await load()
        }
    }
}

private struct VerseRefKey: Hashable {
    let translationId: String?
    let start: Int
    let end: Int?
}

/// BDB reference content for sheet display
private struct BDBRefContent: View {
    let bdbId: String
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var baseFontSize: CGFloat = 17

    var body: some View {
        LexiconRefContent(lexiconId: bdbId, bdb: true, translationId: translationId,
                          onSearchStrongs: onSearchStrongs, onNavigateToVerse: onNavigateToVerse,
                          baseFontSize: baseFontSize)
    }
}

private struct LexiconRefContent: View {
    let lexiconId: String
    var source: String? = nil
    var bdb = false
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var baseFontSize: CGFloat = 17

    private struct Request: Hashable {
        let id: LampExactID
        let source: LampExactID?
        let bdb: Bool
    }
    @State private var loaded: (request: Request, entry: LexiconEntry?)?

    var body: some View {
        let request = Request(id: LampExactID(lexiconId), source: source.map(LampExactID.init), bdb: bdb)
        ZStack {
            if loaded?.request != request {
                ProgressView()
            } else if let entry = loaded?.entry {
                LexiconEntryView(
                    entry: entry, translationId: translationId,
                    onSearchStrongs: onSearchStrongs, onNavigateToVerse: onNavigateToVerse, baseFontSize: baseFontSize
                )
            } else {
                Text("\(bdb ? "BDB" : "Lexicon") entry not found: \(lexiconId)")
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: request) {
            let entry = await LexiconLookup.reference(lexiconId, source: source, bdb: bdb)
            guard !Task.isCancelled else { return }
            loaded = (request, entry)
        }
    }
}

// Legacy wrapper for backward compatibility (popover contexts)
private struct BDBPopoverForRef: View {
    let bdbId: String
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil

    var body: some View {
        BDBRefContent(
            bdbId: bdbId,
            translationId: translationId,
            onSearchStrongs: onSearchStrongs,
            onNavigateToVerse: onNavigateToVerse
        )
    }
}

/// Custom attribute key for tappable item index
private let TappableIndexAttributeKey = NSAttributedString.Key("tappableIndex")

/// Lets a tap on a link through beside the text view's own selection
/// gestures, but only once a long press has failed: pressing to select a word
/// doesn't also open the link under it.
private final class LinkTapGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        !(otherGestureRecognizer is UILongPressGestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer is UILongPressGestureRecognizer
    }
}

/// A TextKit 1 stack for a `TappableTextView`, which can be filled and laid
/// out away from the main thread before the view is made.
///
/// Only `layOut(atWidth:)` lays it out. Left to itself, a text view sets its
/// container's size as it stops scrolling, as it is put in its host, and for
/// each size SwiftUI asks its baseline at, and each time TextKit lays the
/// whole text out again on the main thread: half a second for a long entry.
private struct LexiconTextStack {
    private final class Container: NSTextContainer {
        override var size: CGSize {
            get { super.size }
            set {}
        }

        func setWidth(_ width: CGFloat) {
            super.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
    }

    private final class LayoutManager: NSLayoutManager {
        override var allowsNonContiguousLayout: Bool {
            get { false }
            set {}
        }

        #if DEBUG
        /// Whether the text, known by its length, is a long one.
        private var known = (length: 0, isLong: false)

        override func setLineFragmentRect(_ rect: CGRect, forGlyphRange range: NSRange, usedRect: CGRect) {
            if let textStorage, textStorage.length != known.length {
                known = (textStorage.length, LexiconDefinition.isLong(textStorage.string))
            }
            if known.isLong {
                let onMain = Thread.isMainThread
                LexiconDefinition.longLines.withLock { if onMain { $0.main += 1 } else { $0.away += 1 } }
            }
            super.setLineFragmentRect(rect, forGlyphRange: range, usedRect: usedRect)
        }
        #endif
    }

    let storage = NSTextStorage()
    let layoutManager: NSLayoutManager = LayoutManager()
    var container: NSTextContainer { fixedContainer }
    private let fixedContainer = Container()

    init() {
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(fixedContainer)
        fixedContainer.lineFragmentPadding = 0
    }

    /// Lays the text out at a width. One within half a point of the last is
    /// the same width, rounded to the screen.
    func layOut(atWidth width: CGFloat) {
        if abs(fixedContainer.size.width - width) >= 0.5 { fixedContainer.setWidth(width) }
        layoutManager.ensureLayout(for: fixedContainer)
    }

    /// The text's height at a width, in whole pixels of the screen, as a text
    /// view measures itself.
    func height(atWidth width: CGFloat, scale: CGFloat) -> CGFloat {
        layOut(atWidth: width)
        return ceil(layoutManager.usedRect(for: fixedContainer).maxY * scale) / scale
    }
}

/// Custom UITextView subclass using TextKit 1 with tap handling
private class TappableTextView: UITextView {
    var onTappableIndexTap: ((Int) -> Void)?
    private let linkTapDelegate = LinkTapGestureDelegate()
    private let stack: LexiconTextStack

    init(stack: LexiconTextStack = LexiconTextStack()) {
        self.stack = stack
        super.init(frame: .zero, textContainer: stack.container)

        isEditable = false
        // Selectable, so a word can be looked up, copied or shared.
        isSelectable = true
        // Apple's Writing Tools only with the AI features on.
        AIFeatures.shared.govern(self)
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .vertical)

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tapGesture.delegate = linkTapDelegate
        addGestureRecognizer(tapGesture)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func height(atWidth width: CGFloat, scale: CGFloat) -> CGFloat {
        stack.height(atWidth: width, scale: scale)
    }

    /// Links are drawn as the text has them. Setting this, even to nothing,
    /// would lay the text out again.
    override var linkTextAttributes: [NSAttributedString.Key: Any]! {
        get { [:] }
        set {}
    }

    /// Laid out at the width it was placed at, should that not be the last
    /// one it was measured at.
    override func layoutSubviews() {
        if bounds.width > 0 { stack.layOut(atWidth: bounds.width) }
        super.layoutSubviews()
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: self)

        // Adjust for text container inset
        let locationInTextContainer = CGPoint(
            x: location.x - textContainerInset.left,
            y: location.y - textContainerInset.top
        )

        // Get character index at tap location
        let characterIndex = stack.layoutManager.characterIndex(
            tappedAt: locationInTextContainer,
            in: stack.container
        )

        guard characterIndex < stack.storage.length else { return }

        let attributes = stack.storage.attributes(at: characterIndex, effectiveRange: nil)
        if let tappableIndex = attributes[TappableIndexAttributeKey] as? Int {
            onTappableIndexTap?(tappableIndex)
        }
    }

    /// How far down `range` starts, or nil where it isn't laid out.
    func offset(of range: NSRange) -> CGFloat? {
        layoutIfNeeded()
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let textRange = textRange(from: start, to: end) else { return nil }
        let rect = firstRect(for: textRange)
        return rect.isNull || rect.isInfinite ? nil : rect.origin.y
    }
}

// MARK: - Annotated Definition Text View (v2.0 Schema Support)

/// A definition as it is asked for: its text, the link numbers it starts
/// from, and how it is set. Two are the same only where their links are:
/// the annotations of one entry's redraws are one array, which is compared
/// without reading it.
struct LexiconDefinition: Equatable {
    let text: AnnotatedText
    let fontSize: CGFloat
    /// The lexicon the text is from, where its references are looked up first.
    var sourceLexicon: String? = nil
    var baseOffset: Int = 0
    var searchTerms: [String] = []
    /// A text without annotations, whose links are read out of its words
    /// (`LexiconTextRenderer`), with the passages its entry lists.
    var isPlain = false
    var references: [VerseRef]? = nil
    /// The tool panel's typeface and spacing, as every dictionary sheet's.
    var toolText = LampToolText.current

    /// A text this long is built and laid out away from the main thread. A
    /// shorter one takes a few milliseconds, and is drawn with its row.
    static let longLength = 2_000
    static func isLong(_ text: String) -> Bool { text.utf8.count > longLength }
    var isLong: Bool { Self.isLong(text.text) }

    /// What the text's annotations open, numbered from `baseOffset`, each
    /// link's first with the range it is drawn on: a list of passages is one
    /// link, and the sheet goes on through the rest of it ("7:21, 28").
    func links() -> [(item: LexiconTappableItem, range: NSRange?)] {
        guard let annotations = text.annotations, !annotations.isEmpty else { return [] }
        var links: [(item: LexiconTappableItem, range: NSRange?)] = []
        func add(_ type: LexiconTappableItem.TappableItemType, _ range: NSRange?) {
            links.append((LexiconTappableItem(index: baseOffset + links.count, type: type), range))
        }
        let places = AnnotationPlaces(text.text)
        for annotation in annotations {
            // Where it is drawn: scalar offsets, checked against its text
            guard let range = places.nsRange(of: annotation, byText: true) else { continue }
            switch annotation.type {
            case .strongs:
                let number = annotation.data?.strongs ?? annotation.id ?? ""
                if !number.isEmpty { add(.strongs(number), range) }
            case .scripture:
                let passages = annotation.lexiconPassages
                guard !passages.isEmpty else { continue }
                let display = annotation.text ?? (text.text as NSString).substring(with: range)
                for (index, passage) in passages.enumerated() {
                    // A list's previews are each titled by their own passage.
                    let title = passages.count > 1 ? passageTitle(start: passage.start, end: passage.end) : nil
                    add(.verseRef(display: display, verseId: passage.start, endVerseId: passage.end, fullRef: title),
                        index == 0 ? range : nil)
                }
            case .lexiconRef:
                if let target = annotation.lexiconTarget { add(.lexiconRef(target, source: sourceLexicon), range) }
            default:
                continue
            }
        }
        return links
    }

    /// The text as drawn, and what its links open.
    func drawn() -> (text: NSAttributedString, items: [LexiconTappableItem]) {
        if isPlain {
            let style = LexiconTextRenderer.Style(
                fontSize: fontSize, lineSpacing: toolText.lineSpacing, paragraphSpacing: toolText.paragraphSpacing,
                searchTerms: searchTerms, toolText: toolText
            )
            let result = LexiconTextRenderer.render(text.text, references: references, style: style, baseOffset: baseOffset)
            return (result.attributedString, result.tappableItems)
        }
        #if DEBUG
        Self.noteBuilt(text.text)
        #endif
        var style = CommentaryRenderer.Style(
            uiBodyFont: toolText.uiFont(size: fontSize),
            scriptureColor: .lampLink,
            strongsColor: .lampOriginalLanguageInText,
            boldStrongs: false,
            footnoteColor: Color.secondary,
            abbreviationColor: Color.secondary
        )
        style.findsAnnotationsByText = true
        style.lineSpacing = toolText.lineSpacing
        style.paragraphSpacing = toolText.paragraphSpacing
        style.isSerif = toolText.isSerif

        // Numbers after Hebrew are held left to right last, below, since the
        // tappable ranges here are laid on by the text's own offsets.
        let drawn = NSMutableAttributedString(
            attributedString: CommentaryRenderer.renderUIKit(text, style: style, holdsNumbersLeftToRight: false)
        )
        let links = links()
        for (item, range) in links {
            if let range, NSMaxRange(range) <= drawn.length {
                drawn.addAttribute(TappableIndexAttributeKey, value: item.index, range: range)
            }
        }

        // What the search matched, by core's rule, as its hit's snippet marked it.
        for range in LexiconSearchMarks.ranges(searchTerms, in: drawn) {
            drawn.markFindMatch(in: range)
        }

        CommentaryRenderer.holdNumbersLeftToRight(in: drawn)
        return (drawn, links.map(\.item))
    }

    /// The search's first match in the text as drawn, past its footnote markers.
    func firstMatch(in drawn: NSAttributedString) -> NSRange? {
        searchTerms.isEmpty ? nil : LexiconSearchMarks.ranges(searchTerms, in: drawn).min { $0.location < $1.location }
    }

    #if DEBUG
    /// The lengths of the texts built on the main thread, for a test to see
    /// that no long one was.
    static let builtOnMain = OSAllocatedUnfairLock(initialState: [Int]())
    static func noteBuilt(_ text: String) {
        if Thread.isMainThread { builtOnMain.withLock { $0.append(text.utf8.count) } }
    }
    /// The lines of long texts laid out, on the main thread and away from it.
    static let longLines = OSAllocatedUnfairLock(initialState: (main: 0, away: 0))
    #endif
}

/// A long definition built and laid out at one width, ready for a text view
/// to take as it is. Made on one thread and then handed to the main one.
final class LexiconLaidOutText: @unchecked Sendable {
    let definition: LexiconDefinition
    let size: CGSize
    let items: [LexiconTappableItem]
    let firstMatch: NSRange?
    private let stack = LexiconTextStack()
    /// The view that has the stack, which can serve only one.
    @MainActor private weak var host: LexiconLaidOutTextHost?
    /// What was selected in the view this one's replaces.
    @MainActor private var selection: NSRange?

    #if DEBUG
    /// Called with each width once its text is built, before it is laid out,
    /// for a test to change what is asked for meanwhile.
    static let built = OSAllocatedUnfairLock<(@Sendable (CGFloat) -> Void)?>(initialState: nil)
    #endif

    /// Made in the task that asks for it, away from the main thread, so one
    /// no longer wanted stops before its layout, the longest part.
    @concurrent nonisolated static func make(
        _ definition: LexiconDefinition, width: CGFloat, scale: CGFloat
    ) async -> LexiconLaidOutText? {
        guard !Task.isCancelled else { return nil }
        let (text, items) = definition.drawn()
        #if DEBUG
        built.withLock { $0 }?(width)
        #endif
        guard !Task.isCancelled else { return nil }
        return LexiconLaidOutText(definition, text: text, items: items, width: width, scale: scale)
    }

    private init(
        _ definition: LexiconDefinition, text: NSAttributedString, items: [LexiconTappableItem], width: CGFloat, scale: CGFloat
    ) {
        self.definition = definition
        self.items = items
        firstMatch = definition.firstMatch(in: text)
        stack.storage.setAttributedString(text)
        size = CGSize(width: width, height: stack.height(atWidth: width, scale: scale))
    }

    @MainActor fileprivate func view() -> LexiconLaidOutTextHost {
        if let host { return host }
        let made = LexiconLaidOutTextHost(TappableTextView(stack: stack), size: size)
        host = made
        if let selection {
            made.textView.selectedRange = selection
            made.isSelecting = true
        }
        selection = nil
        return made
    }

    /// Takes over what is selected in the same text at another width.
    @MainActor fileprivate func takeSelection(from last: LexiconLaidOutText?) {
        guard let last, last.definition == definition, let view = last.host?.textView, view.isFirstResponder,
              view.selectedRange.length > 0 else { return }
        selection = view.selectedRange
    }
}

/// Holds a finished text at the size it was laid out at, whatever size the
/// page gives it: a text view given another width lays its text out again,
/// on the main thread.
private final class LexiconLaidOutTextHost: UIView {
    let textView: TappableTextView
    /// Whether to show a selection, which only the first responder does.
    var isSelecting = false

    init(_ textView: TappableTextView, size: CGSize) {
        self.textView = textView
        super.init(frame: CGRect(origin: .zero, size: size))
        textView.frame = bounds
        addSubview(textView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard isSelecting, window != nil else { return }
        isSelecting = false
        textView.becomeFirstResponder()
    }

    // A sense's mark stands on the first line.
    override var forFirstBaselineLayout: UIView { textView }
    override var forLastBaselineLayout: UIView { textView }
}

/// Lets a page keep in view what it opened at, a search's match or a word's
/// sense: a long text above it takes its real height only once it is laid
/// out. Once the person scrolls, the page is theirs, and with VoiceOver
/// running it is theirs as soon as it has opened.
@MainActor @Observable final class LexiconPageHold {
    /// How many long texts have taken their real height.
    private(set) var textsDrawn = 0
    @ObservationIgnored var isLetGo = false
    /// Each field's long text as last laid out. A row scrolled far off is
    /// built again when it comes back, and finds its text here.
    @ObservationIgnored private var texts: [String: LexiconLaidOutText] = [:]
    /// Whether the page has come to where it opens.
    @ObservationIgnored var isPlaced = false
    @ObservationIgnored static var isVoiceOverRunning = { UIAccessibility.isVoiceOverRunning }

    func text(of definition: LexiconDefinition, in field: String) -> LexiconLaidOutText? {
        texts[field].flatMap { $0.definition == definition ? $0 : nil }
    }

    func keep(_ text: LexiconLaidOutText, in field: String) {
        texts[field] = text
        // VoiceOver may be reading any part of a page already in its place.
        if isPlaced, Self.isVoiceOverRunning() { isLetGo = true }
        if !isLetGo { textsDrawn += 1 }
    }
}

/// The field of a page that a definition is drawn in.
struct LexiconPageField {
    let hold: LexiconPageHold
    let id: String
}

extension EnvironmentValues {
    @Entry var lexiconPageField: LexiconPageField?
}

private extension View {
    /// A field of an entry, which its page scrolls to by this ID. An entry
    /// in a sheet has no page to keep its texts.
    func lexiconField(_ id: String, in hold: LexiconPageHold?) -> some View {
        self.id(id).environment(\.lexiconPageField, hold.map { LexiconPageField(hold: $0, id: id) })
    }
}

/// A definition with tappable references: a short one drawn with its row, a
/// long one once it has been laid out away from the main thread.
private struct LexiconDefinitionText: View {
    let definition: LexiconDefinition
    var shouldReportMatchOffset: Bool = false
    let onLinkTap: (Int) -> Void
    let onItemsParsed: ([TappableItem]) -> Void
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil

    private struct Request: Equatable {
        let definition: LexiconDefinition
        let width: CGFloat
    }
    @Environment(\.displayScale) private var displayScale
    @Environment(\.lexiconPageField) private var pageField
    @State private var width: CGFloat?
    @State private var laidOut: LexiconLaidOutText?

    /// The text as last laid out, which stays, at its own width and height,
    /// until it is laid out as asked for now.
    private var shown: LexiconLaidOutText? {
        if let laidOut, laidOut.definition.text.text == definition.text.text { return laidOut }
        return pageField.flatMap { $0.hold.text(of: definition, in: $0.id) }
    }

    var body: some View {
        if definition.isLong {
            let shown = shown
            let request = width.flatMap { $0 > 0 ? Request(definition: definition, width: $0) : nil }
            ZStack(alignment: .topLeading) {
                if let shown {
                    LexiconLaidOutTextView(
                        laidOut: shown, onLinkTap: onLinkTap,
                        onFirstMatchOffset: shouldReportMatchOffset ? onFirstMatchOffset : nil
                    )
                    .id(ObjectIdentifier(shown))
                } else {
                    // A line's text, so the sense's mark stays beside the first.
                    Text(verbatim: " ")
                        .font(definition.toolText.font(size: definition.fontSize))
                        .frame(height: estimatedHeight, alignment: .top)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .task(id: request) {
                guard let request else { return }
                if let shown, shown.size.width == request.width, shown.definition == request.definition {
                    laidOut = shown
                    return onItemsParsed(shown.items)
                }
                let made = await LexiconLaidOutText.make(request.definition, width: request.width, scale: displayScale)
                guard let made, !Task.isCancelled else { return }
                made.takeSelection(from: shown)
                laidOut = made
                onItemsParsed(made.items)
                if let pageField { pageField.hold.keep(made, in: pageField.id) }
            }
        } else {
            AnnotatedDefinitionTextView(
                definition: definition, shouldReportMatchOffset: shouldReportMatchOffset,
                onLinkTap: onLinkTap, onItemsParsed: onItemsParsed, onFirstMatchOffset: onFirstMatchOffset
            )
        }
    }

    /// About the height it will have, so what follows starts near its place.
    private var estimatedHeight: CGFloat {
        let line = definition.fontSize * 1.2 + definition.toolText.lineSpacing
        let inLine = max(1, (width ?? 320) / (definition.fontSize * 0.47))
        // Hebrew's points and accents take no width, and are most of it.
        let letters = definition.text.text.unicodeScalars.reduce(into: 0) { count, scalar in
            if !(0x0591...0x05C7).contains(scalar.value), !(0x0300...0x036F).contains(scalar.value) { count += 1 }
        }
        return line * max(1, CGFloat(letters) / inLine)
    }
}

/// A long definition as it was laid out, at its own size.
private struct LexiconLaidOutTextView: UIViewRepresentable {
    let laidOut: LexiconLaidOutText
    let onLinkTap: (Int) -> Void
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> LexiconLaidOutTextHost {
        let host = laidOut.view()
        // A plain text's links are the text view's own.
        host.textView.delegate = context.coordinator
        return host
    }

    func updateUIView(_ host: LexiconLaidOutTextHost, context: Context) {
        context.coordinator.onLinkTap = onLinkTap
        host.textView.onTappableIndexTap = onLinkTap
        guard let onFirstMatchOffset, let match = laidOut.firstMatch else { return }
        DispatchQueue.main.async {
            if let offset = host.textView.offset(of: match) { onFirstMatchOffset(offset) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: LexiconLaidOutTextHost, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? laidOut.size.width, height: laidOut.size.height)
    }

    func makeCoordinator() -> LexiconTextView.Coordinator {
        LexiconTextView.Coordinator(onLinkTap: onLinkTap)
    }
}

/// UIKit-based view for a short annotated text, with sheet integration
private struct AnnotatedDefinitionTextView: UIViewRepresentable {
    let definition: LexiconDefinition
    var shouldReportMatchOffset: Bool = false  // Whether to report first match offset for scrolling
    let onLinkTap: (Int) -> Void
    let onItemsParsed: ([TappableItem]) -> Void
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil  // Callback to report first match Y offset

    func makeUIView(context: Context) -> TappableTextView {
        TappableTextView()
    }

    func updateUIView(_ textView: TappableTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onLinkTap = onLinkTap
        textView.onTappableIndexTap = coordinator.handleTap

        if coordinator.definition != definition {
            coordinator.definition = definition
            coordinator.sizes = [:]
            let (text, items) = definition.drawn()
            textView.attributedText = text
            coordinator.firstMatch = definition.firstMatch(in: text)
            textView.invalidateIntrinsicContentSize()
            DispatchQueue.main.async {
                onItemsParsed(items)
            }
        }

        // Report first match offset if requested
        if shouldReportMatchOffset, let callback = onFirstMatchOffset, let match = coordinator.firstMatch {
            DispatchQueue.main.async {
                if let offset = textView.offset(of: match) { callback(offset) }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTap: onLinkTap)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TappableTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        // The narrowest and the widest it could be are asked for only to
        // find that it takes any width.
        guard width > 0, width.isFinite else { return CGSize(width: width, height: 0) }
        // A stack asks for the same few widths several times over.
        if let known = context.coordinator.sizes[width] { return known }
        let size = CGSize(width: width, height: uiView.height(atWidth: width, scale: context.environment.displayScale))
        context.coordinator.sizes[width] = size
        return size
    }

    class Coordinator {
        var onLinkTap: (Int) -> Void
        var definition: LexiconDefinition?
        var firstMatch: NSRange?
        var sizes: [CGFloat: CGSize] = [:]

        init(onLinkTap: @escaping (Int) -> Void) {
            self.onLinkTap = onLinkTap
        }

        func handleTap(_ index: Int) {
            onLinkTap(index)
        }
    }
}

// MARK: - Lexicon Entry Data

/// An entry's senses as its rows are drawn: worked out once, as the entry is
/// read, and not again each time a row is.
struct LexiconSenseOutline {
    struct Row {
        let sense: DictionarySense
        /// The lexicon's own mark where it prints them, else the top-level
        /// senses numbered (`DictionarySense.marks`).
        let mark: String?
        let shortDefinition: FlexibleTextField?
        /// The number of each field's first link, counted through the entry.
        let shortDefinitionOffset: Int
        let definitionOffset: Int
        let derivationOffset: Int
    }

    let rows: [Row]
    /// The part of speech where only the first sense gives one: it is set
    /// beside the headword instead.
    let liftedPartOfSpeech: String?

    init(_ senses: [DictionarySense], in lexicon: String) {
        let marks = DictionarySense.marks(for: senses)
        var offset = 0
        rows = zip(senses, marks).map { sense, mark in
            let short = sense.displayedShortDefinition(in: lexicon)
            let definitionOffset = offset + countPopoverItemsInField(short, references: sense.references)
            let derivationOffset = definitionOffset + countPopoverItemsInField(sense.definition, references: sense.references)
            defer { offset = derivationOffset + countPopoverItemsInField(sense.derivation) }
            return Row(sense: sense, mark: mark, shortDefinition: short, shortDefinitionOffset: offset,
                       definitionOffset: definitionOffset, derivationOffset: derivationOffset)
        }
        let given = senses.map { $0.partOfSpeech ?? "" }
        liftedPartOfSpeech = given.first.flatMap { first in
            !first.isEmpty && given.dropFirst().allSatisfy(\.isEmpty) ? first : nil
        }
    }
}

struct LexiconEntry: Identifiable {
    let id: String  // e.g., "H1-strongs" or "G26-ubs_greek" or "BDB871-bdb"
    let strongsId: String
    let lemma: String
    let xlit: String?
    let pron: String?
    let def: String?
    let kjv: String?
    let deriv: String?
    let lexiconKey: String  // "strongs", "bdb", "tbesg", "ubs_greek", "user-<module>"
    let lexiconName: String
    let lexiconTitle: String

    // Extended fields (used by BDB and user dictionaries)
    let pos: String?  // Part of speech
    let gloss: String?  // Short gloss/meaning
    /// The sheet, popovers and analysis reuse these rows, even across redraws.
    let parsedSenses: [DictionarySense]
    let outline: LexiconSenseOutline
    let referencesJson: String?  // Verse references as JSON [{"sv": verseId, "ev": endVerseId}]

    // BDB-specific fields
    let bdbId: String?  // BDB entry ID (e.g., "BDB871")
    let homograph: Int?  // Homograph number for display as Roman numeral (1=I, 2=II, etc.)

    init(
        id: String,
        strongsId: String,
        lemma: String,
        xlit: String? = nil,
        pron: String? = nil,
        def: String? = nil,
        kjv: String? = nil,
        deriv: String? = nil,
        lexiconKey: String,
        lexiconName: String,
        lexiconTitle: String? = nil,
        pos: String? = nil,
        gloss: String? = nil,
        sensesJson: String? = nil,
        decodedSenses: [DictionarySense]? = nil,
        referencesJson: String? = nil,
        bdbId: String? = nil,
        homograph: Int? = nil
    ) {
        self.id = id
        self.strongsId = strongsId
        self.lemma = lemma
        self.xlit = xlit
        self.pron = pron
        self.def = def
        self.kjv = kjv
        self.deriv = deriv
        self.lexiconKey = lexiconKey
        self.lexiconName = lexiconName
        self.lexiconTitle = lexiconTitle ?? lexiconName
        self.pos = pos
        self.gloss = gloss
        self.parsedSenses = displayRows(decodedSenses ?? DictionarySense.senses(fromJSON: sensesJson))
        self.outline = LexiconSenseOutline(parsedSenses, in: lexiconKey)
        self.referencesJson = referencesJson
        self.bdbId = bdbId
        self.homograph = homograph
    }

    /// Top-level references from referencesJson, for annotated text linking
    var references: [VerseRef]? {
        guard let json = referencesJson, !json.isEmpty,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([VerseRef].self, from: data)
    }

    /// Everything the entry's shared links open, in print order, numbered
    /// from `baseOffset`: what its rows give as they are drawn, known before
    /// any is.
    func linkItems(baseOffset: Int) -> [LexiconTappableItem] {
        func items(_ field: FlexibleTextField?, _ references: [VerseRef]?, _ offset: Int) -> [LexiconTappableItem] {
            guard let field else { return [] }
            guard field.hasAnnotations else {
                return LexiconTextRenderer.items(field.plainText, references: references, baseOffset: baseOffset + offset)
            }
            return LexiconDefinition(text: field.asAnnotatedText, fontSize: 0, sourceLexicon: lexiconKey,
                                     baseOffset: baseOffset + offset).links().map(\.item)
        }
        guard !outline.rows.isEmpty else {
            return def.map { LexiconTextRenderer.items($0, references: references, baseOffset: baseOffset) } ?? []
        }
        return outline.rows.flatMap { row in
            items(row.shortDefinition, row.sense.references, row.shortDefinitionOffset)
                + items(row.sense.definition, row.sense.references, row.definitionOffset)
                + items(row.sense.derivation, nil, row.derivationOffset)
        }
    }
}

// MARK: - Lexicon Entry Display

struct LexiconEntryView: View {
    static func lemmaColor(_ lemma: String) -> Color {
        PhoneVerseTool.wordColor(lemma, fallback: LampTheme.readerText)
    }

    /// A piece of an entry set as a row of the lazy stack it is in, so a long
    /// entry builds only what is near the screen.
    enum Part: Hashable {
        /// Everything but the senses.
        case header
        /// The line above a top-level sense after the first.
        case senseDivider(Int)
        case sense(Int)

        static func all(of entry: LexiconEntry) -> [Part] {
            [.header] + entry.outline.rows.enumerated().flatMap { index, row -> [Part] in
                index > 0 && row.sense.depth == 0 ? [.senseDivider(index), .sense(index)] : [.sense(index)]
            }
        }

        /// What the part is scrolled to by: a sense by its row in the
        /// entry's outline (`LexiconSubMeaningPick.Target.senseAnchor`).
        func scrollID(in entryID: String) -> String {
            switch self {
            case .header: entryID
            case .senseDivider(let index): "\(entryID)-divider-\(index)"
            case .sense(let index): "\(entryID)-sense-\(index)"
            }
        }
    }

    let entry: LexiconEntry
    /// The one part to draw, in a stack that has the others; the whole entry
    /// where none is named.
    var part: Part? = nil
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onAnalyzeStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var baseFontSize: CGFloat = 17  // Base font size (scaled from user's reader font size)
    var hitCount: Int? = nil  // Number of occurrences in the translation
    var isCurrentPage: Bool = true
    var searchTerms: [String] = []  // Search terms to highlight
    // Shared state for cross-segment navigation
    var baseOffset: Int = 0
    var sharedSheetState: Binding<LexiconSheetState?>? = nil
    /// Every link of the page, in order, for the sheet's previous and next.
    var sharedAllItems: [LexiconTappableItem]? = nil
    /// The page it is a part of, if it is one's.
    var hold: LexiconPageHold? = nil

    // Scroll-to-match support: which sense/field should report its match offset
    var reportMatchForSense: Int? = nil  // Sense index (0-based) that should report
    var reportMatchForField: String? = nil  // Field name within that sense
    var scrollCoordinateSpace: String = "lexiconScroll"

    // Scaled fonts relative to base size
    private var titleFont: Font { .system(size: baseFontSize * 1.4, design: LampToolText.current.design) }  // ~title2 (+5%)
    private var headlineFont: Font { .system(size: baseFontSize * 1.155, design: LampToolText.current.design) }  // ~headline (+5%)
    private var bodyFont: Font { .system(size: baseFontSize, design: LampToolText.current.design) }  // definition text (+5%)
    private var calloutFont: Font { .system(size: baseFontSize * 0.987, design: LampToolText.current.design) }  // ~callout (+5%)
    private var subheadlineFont: Font { .system(size: baseFontSize * 0.924, design: LampToolText.current.design) }  // ~subheadline (+5%)
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }  // ~caption (+5%)
    private var caption2Font: Font { .system(size: baseFontSize * 0.735, design: LampToolText.current.design) }  // ~caption2 (+5%)

    /// True if this entry has multiple senses
    private var hasSenses: Bool {
        !entry.outline.rows.isEmpty
    }

    private var liftedPartOfSpeech: String? { entry.outline.liftedPartOfSpeech }

    /// A header word set in the reader's serif, which draws Greek and Hebrew
    /// with the same care as the English.
    private var lemmaFont: Font { .system(size: baseFontSize * 1.6, weight: .regular, design: .serif) }

    /// Between an entry's rows, as between entries.
    static let rowSpacing: CGFloat = 16

    var body: some View {
        switch part {
        case nil:
            LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                ForEach(Part.all(of: entry), id: \.self) { part in
                    row(part)
                }
            }
        case .header: header
        case .senseDivider: Divider()
        case .sense(let index): sense(index)
        }
    }

    private func row(_ part: Part) -> LexiconEntryView {
        var row = self
        row.part = part
        return row
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Which lexicon this is, a quiet line above the word: capitals, but
            // small and faint, since at the section labels' size and colour a
            // long name such as "Complete Word Study Dictionary: Old
            // Testament" shouted.
            Text(entry.lexiconTitle.uppercased())
                // Sans, as the entry's other small capital labels are,
                // whichever typeface the text is in.
                .font(.system(size: baseFontSize * 0.735))
                .foregroundStyle(.tertiary)

            // Header: the lemma (with a homograph's Roman numeral), and on
            // its baseline how it is said and what part of speech it is.
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                HStack(alignment: .lastTextBaseline, spacing: 4) {
                    Text(entry.lemma)
                        .font(lemmaFont)
                        .foregroundStyle(Self.lemmaColor(entry.lemma))
                        .textSelection(.enabled)
                    if let homographNum = LexiconLookup.homographLabel(entry.homograph) {
                        Text(homographNum)
                            .font(subheadlineFont)
                            .foregroundStyle(LampTheme.caption)
                    }
                }
                .layoutPriority(1)

                if !entry.strongsId.isEmpty {
                    PronounceButton(key: entry.strongsId, size: baseFontSize)
                }

                let pos = entry.pos ?? liftedPartOfSpeech
                let xlit = entry.xlit
                if (xlit?.isEmpty == false) || (pos?.isEmpty == false) {
                    let said = Text(xlit ?? "").italic().foregroundStyle(LampTheme.caption)
                    let dot = Text((xlit?.isEmpty == false && pos?.isEmpty == false) ? "  ·  " : "")
                        .foregroundStyle(LampTheme.caption)
                    let part = Text(pos ?? "").italic().foregroundStyle(LampTheme.caption)
                    Text("\(said)\(dot)\(part)")
                        .font(subheadlineFont)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }

            // The entry's numbers and what can be done with them, as quiet
            // chips: its IDs, then its uses in the translation and their
            // analysis. A chip that doesn't fit moves to the next line whole,
            // rather than its words breaking inside it.
            WrappingHStack(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                if !entry.strongsId.isEmpty {
                    LexiconChip {
                        Text(entry.strongsId)
                            .monospacedDigit()
                            .foregroundStyle(Color.lampOriginalLanguage)
                            .accessibilityIdentifier("lamp.lexicon.key.\(entry.strongsId)")
                    }
                }

                // BDB ID badge (when available)
                if let bdbId = entry.bdbId {
                    LexiconChip {
                        Text(bdbId)
                    }
                }

                // Separate search button with occurrence count
                if let onSearch = onSearchStrongs, let count = hitCount, count > 0 {
                    Button {
                        onSearch(entry.strongsId)
                    } label: {
                        LexiconChip {
                            HStack(spacing: 4) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: baseFontSize * 0.72, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                // Show "(Strong's)" suffix when BDB ID is also shown to clarify what's being searched
                                Text(entry.bdbId != nil ? "\(count)× (Strong's)" : "\(count)×")
                                    .monospacedDigit()
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Search \(count) uses of \(entry.strongsId)")
                }

                // Where those occurrences fall, and what renders them
                if let onAnalyze = onAnalyzeStrongs, let count = hitCount, count > 0 {
                    Button {
                        onAnalyze(entry.strongsId)
                    } label: {
                        LexiconChip {
                            HStack(spacing: 4) {
                                Image(systemName: "chart.bar.xaxis")
                                    .font(.system(size: baseFontSize * 0.72, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text("Analyse")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Analyse \(entry.strongsId)")
                }
            }
            .font(.system(size: baseFontSize * 0.86, weight: .medium))
            .padding(.top, 2)

            if let pron = entry.pron, !pron.isEmpty, pron != entry.xlit {
                Text(pron)
                    .font(captionFont)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            // Gloss (short meaning) - show if no senses and no top-level definition
            if let gloss = entry.gloss, !gloss.isEmpty, !hasSenses, entry.def == nil {
                LinkedDefinitionText(
                    text: gloss,
                    font: bodyFont,
                    fontSize: baseFontSize,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    isCurrentPage: isCurrentPage,
                    searchTerms: searchTerms,
                    shouldReportMatchOffset: reportMatchForSense == nil && reportMatchForField == "entry-gloss",
                    scrollCoordinateSpace: scrollCoordinateSpace
                )
                .lexiconField("\(entry.id)-entry-gloss", in: hold)
            }

            // Top-level definition (for entries without multiple senses)
            if let def = entry.def, !def.isEmpty, !hasSenses {
                LinkedDefinitionText(
                    text: def,
                    font: bodyFont,
                    fontSize: baseFontSize,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse,
                    references: entry.references,
                    isCurrentPage: isCurrentPage,
                    baseOffset: baseOffset,
                    sharedSheetState: sharedSheetState,
                    sharedAllItems: sharedAllItems,
                    searchTerms: searchTerms,
                    shouldReportMatchOffset: reportMatchForSense == nil && reportMatchForField == "entry-def",
                    scrollCoordinateSpace: scrollCoordinateSpace
                )
                .lexiconField("\(entry.id)-entry-def", in: hold)
            }

            // The senses follow, each a row of its own, closer to their
            // label than rows are to each other.
            if hasSenses {
                LexiconSectionLabel(entry.outline.rows.count == 1 ? "Sense" : "Senses", size: baseFontSize * 0.76)
                    .padding(.top, 12)
                    .padding(.bottom, 10 - Self.rowSpacing)
            }

            // KJV Usage - only show for single-sense entries
            if let kjv = entry.kjv, !kjv.isEmpty, !hasSenses {
                VStack(alignment: .leading, spacing: 6) {
                    LexiconSectionLabel("KJV Usage", size: baseFontSize * 0.76)
                    Text(kjv)
                        .font(subheadlineFont)
                        .foregroundStyle(.primary)
                        .lineSpacing(3)
                }
                .padding(.top, 10)
                .id("\(entry.id)-entry-kjv")
            }

            // Derivation - only show for single-sense entries
            if let deriv = entry.deriv, !deriv.isEmpty, !hasSenses {
                VStack(alignment: .leading, spacing: 6) {
                    LexiconSectionLabel("Derivation", size: baseFontSize * 0.76)
                    LinkedDefinitionText(
                        text: deriv,
                        font: subheadlineFont,
                        fontSize: baseFontSize * 0.924,
                        translationId: translationId,
                        onSearchStrongs: onSearchStrongs,
                        onNavigateToVerse: onNavigateToVerse,
                        isCurrentPage: isCurrentPage,
                        searchTerms: searchTerms,
                        shouldReportMatchOffset: reportMatchForSense == nil && reportMatchForField == "entry-deriv",
                        scrollCoordinateSpace: scrollCoordinateSpace
                    )
                }
                .padding(.top, 10)
                .lexiconField("\(entry.id)-entry-deriv", in: hold)
            }
        }
    }

    private func sense(_ index: Int) -> some View {
        let row = entry.outline.rows[index]
        return UserDictionarySenseView(
            row: row,
            senseNumber: index + 1,
            sourceLexicon: entry.lexiconKey,
            entryId: entry.id,
            hidePartOfSpeech: index == 0 && liftedPartOfSpeech != nil,
            baseFontSize: baseFontSize,
            translationId: translationId,
            onSearchStrongs: onSearchStrongs,
            onNavigateToVerse: onNavigateToVerse,
            isCurrentPage: isCurrentPage,
            searchTerms: searchTerms,
            baseOffset: baseOffset,
            sharedSheetState: sharedSheetState,
            sharedAllItems: sharedAllItems,
            hold: hold,
            reportMatchForField: reportMatchForSense == index ? reportMatchForField : nil,
            scrollCoordinateSpace: scrollCoordinateSpace
        )
        .id(Part.sense(index).scrollID(in: entry.id))
        .padding(.leading, CGFloat(row.sense.depth) * baseFontSize * 1.1)
    }
}

// MARK: - Entry parts

/// Says a Strong's word aloud, as the Mac's dictionary does.
///
/// Not from its spelling: an English voice reads "agápē" as the English
/// "agape". Core gives the word in IPA for an English voice, Greek from any
/// lexicon's headword and Hebrew from Strong's respelling; or, where the
/// reader chose Modern Greek in Settings and has a Greek voice, the Greek
/// word itself for that voice. Held down, a Greek word can be heard the
/// other way without changing the setting. Shown only once there is
/// something to say.
struct PronounceButton: View {
    let key: String
    var size: CGFloat = 17

    @AppStorage(LampPronunciation.GreekReading.preferenceKey) private var storedReading = ""
    @State private var loaded: (key: LampExactID, entries: [LampDictionaryResult])?

    var body: some View {
        // A ZStack, not a Group: a Group's modifiers go to its children, and
        // with no button yet there are none, so the task that finds the
        // word's entries would never run and the button never appear.
        ZStack {
            let reading = LampPronunciation.GreekReading.resolved(
                storedReading, hasGreekVoice: WordSpeaker.hasGreekVoice
            )
            if let spoken = utterance(reading) {
                Button {
                    WordSpeaker.shared.say(spoken)
                } label: {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: size * 0.85, weight: .medium))
                        .foregroundStyle(LampTheme.caption)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    // Modern Greek only with a voice to read it.
                    if spoken.greekReading != nil, WordSpeaker.hasGreekVoice {
                        ForEach(LampPronunciation.GreekReading.allCases, id: \.self) { other in
                            if let otherWay = utterance(other) {
                                Button("Say in \(other.title)", systemImage: "speaker.wave.2") {
                                    WordSpeaker.shared.say(otherWay)
                                }
                            }
                        }
                    }
                }
                .accessibilityLabel("Say \(spoken.word) aloud\(spoken.greekReading.map { ", \($0.title)" } ?? "")")
            }
        }
        .task(id: LampExactID(key)) {
            let key = key
            let entries = await Task.detached(priority: .userInitiated) { Self.entries(forKey: key) }.value
            guard !Task.isCancelled else { return }
            loaded = (LampExactID(key), entries)
        }
    }

    private func utterance(_ reading: LampPronunciation.GreekReading) -> LampPronunciation.Utterance? {
        guard let loaded, loaded.key == LampExactID(key) else { return nil }
        return LampPronunciation.utterance(forKey: key, entries: loaded.entries, greekReading: reading)
    }

    /// The key's word in IPA from every dictionary entry the phone has for it,
    /// or nil when none can say it.
    nonisolated static func ipa(forKey key: String) -> String? {
        LampPronunciation.ipa(forKey: key, entries: entries(forKey: key))
    }

    /// Every dictionary entry the phone has for the key, as core reads them
    /// to say a word.
    nonisolated static func entries(forKey key: String) -> [LampDictionaryResult] {
        LexiconLookup.allEntries(for: key).map { entry in
            LampDictionaryResult(
                entryID: entry.id,
                moduleID: entry.lexiconKey,
                moduleName: entry.lexiconTitle,
                key: entry.strongsId,
                lemma: entry.lemma,
                transliteration: entry.xlit,
                pronunciation: entry.pron,
                senses: []
            )
        }
    }
}

/// A small overline naming a part of an entry: its lexicon, its senses, a
/// derivation. Darker than tertiary grey, which vanished at this size.
struct LexiconSectionLabel: View {
    let title: String
    var size: CGFloat = 13

    init(_ title: String, size: CGFloat = 13) {
        self.title = title
        self.size = size
    }

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: max(11, size), weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(LampTheme.caption)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A quiet capsule for an entry's numbers and the actions on them.
struct LexiconChip<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(LampTheme.tileFill, in: Capsule())
    }
}

/// One way a translation renders the word, with how often, as a chip.
struct TranslationUsageChip: View {
    let word: String
    let count: Int?
    let fontSize: CGFloat

    /// Strong's marks a KJV rendering made with other words "+" and one made
    /// by idiom "×", which the data spells "X".
    static func hasStrongsMark(_ word: String) -> Bool {
        word.hasPrefix("X ") || word.hasPrefix("+ ")
    }

    /// The word as Strong's prints it, with × for the data's "X".
    private var displayWord: String {
        word.hasPrefix("X ") ? "×" + word.dropFirst(1) : word
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(displayWord)
                .foregroundStyle(.primary)
            if let count {
                Text(count.formatted())
                    .font(.system(size: fontSize * 0.82))
                    .monospacedDigit()
                    .foregroundStyle(LampTheme.caption)
            }
        }
        .font(.system(size: fontSize))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Sense View (used by BDB and user dictionaries)

struct UserDictionarySenseView: View {
    let row: LexiconSenseOutline.Row
    /// Its row in the entry's outline, counted from 1, for scroll IDs.
    let senseNumber: Int
    /// The lexicon it is from (`LexiconEntry.lexiconKey`).
    var sourceLexicon: String? = nil
    var entryId: String = ""  // Entry ID for generating field-specific scroll IDs
    var hidePartOfSpeech: Bool = false  // True when POS was lifted to top level
    var baseFontSize: CGFloat = 17
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var isCurrentPage: Bool = true
    var searchTerms: [String] = []  // Search terms to highlight

    /// The number of the entry's first link, which the row's are counted from.
    var baseOffset: Int = 0
    // Shared state for cross-segment navigation
    var sharedSheetState: Binding<LexiconSheetState?>? = nil
    /// Every link of the page, in order, for the sheet's previous and next.
    var sharedAllItems: [LexiconTappableItem]? = nil
    /// The page it is a part of, if it is one's.
    var hold: LexiconPageHold? = nil

    // Scroll-to-match support: which field (if any) should report its match offset
    var reportMatchForField: String? = nil  // "gloss", "shortDefinition", "definition", "usage", "derivation", or "translationUsage-{version}"
    var scrollCoordinateSpace: String = "lexiconScroll"

    // Sense index (0-based) for scroll ID generation
    private var senseIndex: Int { senseNumber - 1 }

    // Scaled fonts
    private var bodyFont: Font { .system(size: baseFontSize, design: LampToolText.current.design) }  // definition text (+5%)
    private var calloutFont: Font { .system(size: baseFontSize * 0.987, design: LampToolText.current.design) }  // (+5%)
    private var subheadlineFont: Font { .system(size: baseFontSize * 0.924, design: LampToolText.current.design) }  // (+5%)
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }  // (+5%)
    private var caption2Font: Font { .system(size: baseFontSize * 0.735, design: LampToolText.current.design) }  // (+5%)

    var body: some View {
        let sense = row.sense
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // The sense's mark, its label or number; an unmarked
                // sense keeps the column, so its text lines up with its
                // siblings'.
                Text(row.mark ?? "")
                    .font(.system(size: baseFontSize * 0.86, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(LampTheme.caption)
                    .fixedSize()
                    .frame(minWidth: 18, alignment: .trailing)

                VStack(alignment: .leading, spacing: 12) {
                    // Part of speech (if present and not lifted to top level)
                    if !hidePartOfSpeech, let pos = sense.partOfSpeech, !pos.isEmpty {
                        Text(pos)
                            .font(calloutFont)
                            .italic()
                            .foregroundStyle(LampTheme.caption)
                    }

                    if let gloss = sense.gloss, !gloss.isEmpty {
                        LinkedDefinitionText(
                            text: gloss,
                            font: bodyFont,
                            fontSize: baseFontSize,
                            translationId: translationId,
                            onSearchStrongs: onSearchStrongs,
                            onNavigateToVerse: onNavigateToVerse,
                            isCurrentPage: isCurrentPage,
                            searchTerms: searchTerms,
                            shouldReportMatchOffset: reportMatchForField == "gloss",
                            scrollCoordinateSpace: scrollCoordinateSpace
                        )
                        .lexiconField("\(entryId)-sense-\(senseIndex)-gloss", in: hold)
                    }

                    // UBS Greek gives the meaning here and translators' notes below.
                    if let short = row.shortDefinition {
                        DictionaryDefinitionView(
                            field: short,
                            font: bodyFont,
                            fontSize: baseFontSize,
                            translationId: translationId,
                            onSearchStrongs: onSearchStrongs,
                            onNavigateToVerse: onNavigateToVerse,
                            references: sense.references,
                            isCurrentPage: isCurrentPage,
                            baseOffset: baseOffset + row.shortDefinitionOffset,
                            sharedSheetState: sharedSheetState,
                            sharedAllItems: sharedAllItems,
                            searchTerms: searchTerms,
                            shouldReportMatchOffset: reportMatchForField == "shortDefinition",
                            scrollCoordinateSpace: scrollCoordinateSpace,
                            sourceLexicon: sourceLexicon
                        )
                        .lexiconField("\(entryId)-sense-\(senseIndex)-shortDefinition", in: hold)
                    }

                    // Full definition - supports both v1.0 plain text and v2.0 annotated text
                    if sense.definition != nil {
                        DictionaryDefinitionView(
                            field: sense.definition,
                            font: bodyFont,
                            fontSize: baseFontSize,
                            translationId: translationId,
                            onSearchStrongs: onSearchStrongs,
                            onNavigateToVerse: onNavigateToVerse,
                            references: sense.references,
                            isCurrentPage: isCurrentPage,
                            baseOffset: baseOffset + row.definitionOffset,
                            sharedSheetState: sharedSheetState,
                            sharedAllItems: sharedAllItems,
                            searchTerms: searchTerms,
                            shouldReportMatchOffset: reportMatchForField == "definition",
                            scrollCoordinateSpace: scrollCoordinateSpace,
                            sourceLexicon: sourceLexicon
                        )
                        .lexiconField("\(entryId)-sense-\(senseIndex)-definition", in: hold)
                    }

                    // Usage - plain text, no scroll-to-match needed (short field)
                    if let usage = sense.usage, !usage.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            LexiconSectionLabel("Usage", size: baseFontSize * 0.76)
                            Text(usage)
                                .font(subheadlineFont)
                                .foregroundStyle(.primary)
                        }
                        .id("\(entryId)-sense-\(senseIndex)-usage")
                    }

                    // Derivation - may also contain Strong's refs
                    if sense.derivation != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            LexiconSectionLabel("Derivation", size: baseFontSize * 0.76)
                            DictionaryDefinitionView(
                                field: sense.derivation,
                                font: subheadlineFont,
                                fontSize: baseFontSize * 0.924,
                                translationId: translationId,
                                onSearchStrongs: onSearchStrongs,
                                onNavigateToVerse: onNavigateToVerse,
                                isCurrentPage: isCurrentPage,
                                baseOffset: baseOffset + row.derivationOffset,
                                sharedSheetState: sharedSheetState,
                                sharedAllItems: sharedAllItems,
                                searchTerms: searchTerms,
                                shouldReportMatchOffset: reportMatchForField == "derivation",
                                scrollCoordinateSpace: scrollCoordinateSpace,
                                sourceLexicon: sourceLexicon
                            )
                        }
                        .lexiconField("\(entryId)-sense-\(senseIndex)-derivation", in: hold)
                    }

                    // Translation usages from Bible versions
                    if let usages = sense.translationUsages, !usages.isEmpty {
                        ForEach(usages, id: \.version) { usage in
                            VStack(alignment: .leading, spacing: 8) {
                                LexiconSectionLabel("\(usage.version) Usages", size: baseFontSize * 0.76)
                                if searchTerms.isEmpty {
                                    // The key to Strong's marks first, where it is
                                    // read before the words it explains.
                                    if usage.translations.contains(where: { TranslationUsageChip.hasStrongsMark($0.word) }) {
                                        Text("+ with other words    × by idiom")
                                            .font(.system(size: max(11, baseFontSize * 0.74)))
                                            .foregroundStyle(LampTheme.caption)
                                    }
                                    // Two columns read down, in alphabetical order, as
                                    // an index is: plain words, so nothing in the list
                                    // looks like a button.
                                    let words = usage.translations
                                    let half = (words.count + 1) / 2
                                    HStack(alignment: .top, spacing: 16) {
                                        ForEach([0, 1], id: \.self) { column in
                                            VStack(alignment: .leading, spacing: 7) {
                                                ForEach(Array(words.enumerated()).filter { column == 0 ? $0.offset < half : $0.offset >= half }, id: \.offset) { _, translation in
                                                    TranslationUsageChip(
                                                        word: translation.word,
                                                        count: translation.count,
                                                        fontSize: baseFontSize * 0.9
                                                    )
                                                }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                } else {
                                    LinkedDefinitionText(
                                        text: formatTranslationUsage(usage),
                                        font: subheadlineFont,
                                        fontSize: baseFontSize * 0.924,
                                        translationId: translationId,
                                        onSearchStrongs: onSearchStrongs,
                                        onNavigateToVerse: onNavigateToVerse,
                                        isCurrentPage: isCurrentPage,
                                        searchTerms: searchTerms,
                                        shouldReportMatchOffset: reportMatchForField == "translationUsage-\(usage.version)",
                                        scrollCoordinateSpace: scrollCoordinateSpace
                                    )
                                }
                            }
                            .lexiconField("\(entryId)-sense-\(senseIndex)-translationUsage-\(usage.version)", in: hold)
                        }
                    }
                }
            }
        }
    }

    /// Formats translation usage as comma-separated "word (count)" items
    private func formatTranslationUsage(_ usage: TranslationUsage) -> String {
        usage.translations.map { translation in
            if let count = translation.count {
                return "\(translation.word) (\(count))"
            } else {
                return translation.word
            }
        }.joined(separator: ", ")
    }
}

// MARK: - Lexicon Lookup Helper

struct LexiconLookup {
    /// Headers and hit counts omit padding but keep a distinguishing suffix.
    /// An article's own key supplies its header and buttons unchanged.
    static func displayKey(_ key: String) -> String {
        guard let normalized = LampStrongsKey.typedKey(key) else { return key }
        if let suffix = key.trimmingCharacters(in: .whitespacesAndNewlines).last, suffix.isLowercase {
            return String(normalized.dropLast()) + String(suffix)
        }
        return normalized
    }

    static func allEntries(for key: String, database: ModuleDatabase = .shared, lexiconsOnly: Bool = false) -> [LexiconEntry] {
        let num = displayKey(key)
        var entries: [LexiconEntry] = []
        let bundledDb = BundledModuleDatabase.shared
        let language = BundledModuleDatabase.Lexicon.language(ofStrongs: num)

        // A lexicon keyed by Strong's has the number's own entry; one keyed
        // otherwise, as BDB, the entries the bundle's mappings lead to.
        var mappedKeys: [String]?
        for lexicon in bundledDb.lexicons() where lexicon.language == language && lexicon.answers(num) {
            if lexicon.isKeyedByStrongs {
                if let entry = try? bundledDb.read({ db in
                    try DictionaryEntry.strongsEntry(for: key, in: lexicon.moduleId, keyType: lexicon.keyType, db: db)
                }) {
                    entries.append(bundledEntry(entry, in: lexicon, strongsId: num))
                }
                continue
            }
            if mappedKeys == nil {
                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                mappedKeys = (try? bundledDb.getLexiconMappings(sourceKey: trimmed)) ?? []
                if mappedKeys?.isEmpty == true, let normalized = LampStrongsKey.typedKey(key), normalized != trimmed {
                    mappedKeys = (try? bundledDb.getLexiconMappings(sourceKey: normalized)) ?? []
                }
            }
            for key in mappedKeys ?? [] where lexicon.answers(key) {
                if let entry = try? bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, key: key) {
                    entries.append(bundledEntry(entry, in: lexicon, strongsId: num, mappedKey: key))
                }
            }
        }

        // Also check user dictionaries from SQLite
        entries.append(contentsOf: userDictionaryEntries(for: key, database: database, lexiconsOnly: lexiconsOnly))

        return entries
    }

    /// A bundled lexicon's entry: its senses for the sheet, and its first
    /// sense's fields lifted for the views that show a line of it. One reached
    /// through a mapping carries the key it was reached by, as BDB's number.
    private static func bundledEntry(
        _ entry: DictionaryEntry,
        in lexicon: BundledModuleDatabase.Lexicon,
        strongsId: String,
        mappedKey: String? = nil
    ) -> LexiconEntry {
        let senses = entry.senses
        let firstSense = senses.first
        return LexiconEntry(
            id: "\(mappedKey ?? strongsId)-\(lexicon.lexiconKey)",
            strongsId: strongsId,
            lemma: entry.lemma,
            xlit: entry.transliteration,
            pron: entry.pronunciation,
            def: firstSense?.displayedShortDefinition(in: lexicon.lexiconKey)?.plainText ?? firstSense?.definitionText,
            kjv: firstSense?.usage,
            deriv: firstSense?.derivation?.plainText,
            lexiconKey: lexicon.lexiconKey,
            lexiconName: lexicon.shortName,
            lexiconTitle: lexicon.name,
            pos: firstSense?.partOfSpeech,
            gloss: firstSense?.gloss,
            decodedSenses: senses,
            bdbId: mappedKey
        )
    }

    /// The Greek order every install was given before TBESG was bundled. It is
    /// all a user who never reordered still has, so it is a default and not a
    /// choice, and it reads as today's.
    static let earlierDefaultGreekOrder = "strongs,dodson"

    /// The Greek lexicons a user who has chosen none is given, as core names
    /// them for both apps: Strong's, which reads without Greek, then TBESG.
    /// UBS Greek and the rest follow.
    static let defaultGreekOrder = LampModuleSelection.preferredGreekDictionaryIDs
        .map(BundledModuleDatabase.Lexicon.lexiconKey(forModuleId:))
        .joined(separator: ",")

    /// The lexicon keys `orderString` puts first.
    static func preferredKeys(in orderString: String) -> [String] {
        LampModuleSelection.identifiers(
            in: orderString == earlierDefaultGreekOrder ? defaultGreekOrder : orderString
        )
    }

    /// Look up entries in user dictionary modules
    static func userDictionaryEntries(for key: String, database: ModuleDatabase, lexiconsOnly: Bool = false) -> [LexiconEntry] {
        let num = displayKey(key)
        var entries: [LexiconEntry] = []

        do {
            for (module, dictEntry) in try database.dictionaries.strongsEntries(for: key, displayKey: num) {
                if lexiconsOnly && LampDictionaryKeyType.isHeadword(module.keyType) { continue }
                // Always pass sensesJson to ensure references are available for annotated parsing
                entries.append(LexiconEntry(
                    id: "\(num)-user-\(module.id)",
                    strongsId: num,
                    lemma: dictEntry.lemma,
                    xlit: dictEntry.transliteration,
                    pron: dictEntry.pronunciation,
                    def: nil,  // Use senses path for all user dictionaries
                    kjv: nil,
                    deriv: nil,
                    lexiconKey: "user-\(module.id)",
                    lexiconName: module.name,
                    pos: nil,
                    sensesJson: dictEntry.sensesJson  // Always pass for reference parsing
                ))
            }
        } catch {
            print("Failed to look up user dictionary entries: \(error)")
        }

        return entries
    }

    /// Returns entries sorted by user's preferred order
    static func sortedEntries(for num: String, orderString: String, database: ModuleDatabase = .shared) -> [LexiconEntry] {
        LampModuleSelection.ordered(
            allEntries(for: num, database: database).sorted { LampExactID($0.lexiconKey) < LampExactID($1.lexiconKey) },
            preferredIDs: preferredKeys(in: orderString), id: \.lexiconKey
        )
    }

    /// Look up a BDB entry directly by its BDB ID (for cross-references like ⦃BDB871⦄)
    static func lookupBDB(_ bdbId: String) -> LexiconEntry? {
        let bundledDb = BundledModuleDatabase.shared
        guard let bdb = bundledDb.lexicons().first(where: { $0.lexiconKey == "bdb" }),
              let bdbEntry = try? bundledDb.getDictionaryEntry(moduleId: bdb.moduleId, key: bdbId) else {
            return nil
        }

        // Find the Strong's number(s) that map to this BDB entry via reverse lookup
        let strongsIds = (try? bundledDb.getReverseLexiconMappings(targetKey: bdbId)) ?? []
        return bundledEntry(bdbEntry, in: bdb, strongsId: strongsIds.first ?? "", mappedKey: bdbId)
    }

    @concurrent static func reference(
        _ lexiconId: String, source: String?, bdb: Bool = false, database: ModuleDatabase = .shared
    ) async -> LexiconEntry? {
        if bdb { return lookupBDB(lexiconId) }
        let db = database.dictionaries
        let userModules = (try? db.getAllModules()) ?? []
        let bundledDb = BundledModuleDatabase.shared
        let bundled = bundledDb.lexicons()

        // An installed dictionary's entry, named "user-" and its module, as
        // the Strong's sheet names it, so a link followed from it is looked
        // up in it and not in a bundled lexicon of the same name.
        func installed(_ entry: DictionaryEntry) -> LexiconEntry {
            let senses = entry.senses
            return LexiconEntry(
                id: entry.id,
                strongsId: entry.key,
                lemma: entry.lemma,
                xlit: entry.transliteration,
                def: senses.first?.leadText?.plainText,
                lexiconKey: "user-\(entry.moduleId)",
                lexiconName: userModules.first { LampExactID.same($0.id, entry.moduleId) }?.name ?? entry.moduleId,
                decodedSenses: senses
            )
        }

        // Try to find entry by ID first
        if let entry = try? db.getDictionaryEntry(id: lexiconId) {
            return installed(entry)
        }

        // A key, as a lexicon's own reference gives one (`EX2`, `G26`), in
        // any case, in the lexicon the reference is written in: before the
        // older "module_key" reading, so a key that holds an underscore is
        // still its own lexicon's.
        let order = sourceFirst(userModules.map(\.id), source: source)
        let ordered = order.compactMap { id in userModules.first { LampExactID.same($0.id, id) } }
        if let source {
            if let sourceLexicon = bundled.first(where: { $0.lexiconKey == source }), sourceLexicon.answers(lexiconId),
               let entry = try? bundledDb.getDictionaryEntry(moduleId: sourceLexicon.moduleId, matchingKey: lexiconId) {
                return bundledReference(entry, in: sourceLexicon)
            }
            if let module = userModules.first(where: { LampExactID.same($0.id, installedModuleID(namedBy: source)) }),
               DictionaryKeyRule.answers(lexiconId, keyType: module.keyType),
               let entry = try? db.getDictionaryEntry(moduleId: module.id, matchingKey: lexiconId) {
                return installed(entry)
            }
        }

        // Try parsing as moduleId_key format
        let parts = lexiconId.split(separator: "_", maxSplits: 1)
        if parts.count == 2,
           let entry = try? db.getDictionaryEntry(moduleId: String(parts[0]), key: String(parts[1])) {
            return installed(entry)
        }

        // Then the user's other dictionaries, then the bundle's, each asked
        // only for the keys it answers.
        for module in ordered where DictionaryKeyRule.answers(lexiconId, keyType: module.keyType) {
            if let entry = try? db.getDictionaryEntry(moduleId: module.id, matchingKey: lexiconId) {
                return installed(entry)
            }
        }
        for lexicon in bundled where lexicon.answers(lexiconId) {
            if let entry = try? bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, matchingKey: lexiconId) {
                return bundledReference(entry, in: lexicon)
            }
        }

        return nil
    }

    /// `moduleIds` with the one `source` names first: a user dictionary's
    /// entry names it as its module ID, or as "user-" and it.
    static func sourceFirst(_ moduleIds: [String], source: String?) -> [String] {
        let named = source.map(installedModuleID(namedBy:))
        return moduleIds.filter { LampExactID.same($0, named) } + moduleIds.filter { !LampExactID.same($0, named) }
    }

    /// The installed module a lexicon key names: "user-" and its ID, or, as
    /// an older entry named it, its ID alone.
    static func installedModuleID(namedBy source: String) -> String {
        source.hasPrefix("user-") ? String(source.dropFirst("user-".count)) : source
    }

    /// A bundled lexicon's entry reached by its key: one keyed by Strong's
    /// under its number, one keyed otherwise, as BDB, under the Strong's
    /// number its mappings lead back to.
    static func bundledReference(_ entry: DictionaryEntry, in lexicon: BundledModuleDatabase.Lexicon) -> LexiconEntry {
        if lexicon.isKeyedByStrongs {
            return bundledEntry(entry, in: lexicon, strongsId: entry.key)
        }
        let strongsIds = (try? BundledModuleDatabase.shared.getReverseLexiconMappings(targetKey: entry.key)) ?? []
        return bundledEntry(entry, in: lexicon, strongsId: strongsIds.first ?? "", mappedKey: entry.key)
    }

    /// Converts a homograph number to Roman numeral string
    static func homographLabel(_ num: Int?) -> String? {
        guard let num = num, num > 0 else { return nil }
        let numerals = ["", "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X"]
        return num <= 10 ? numerals[num] : String(num)
    }
}

/// Pre-parsed entry data to avoid JSON parsing on swipes
struct ParsedLexiconEntryData: Identifiable {
    var id: String { entry.id }
    let entry: LexiconEntry
    let senses: [DictionarySense]  // Senses parsed from sensesJson (used by BDB and user dictionaries)
    let offset: Int

    var hasSenses: Bool { !senses.isEmpty }
}

// MARK: - Single Entry Page View

struct LexiconPageView: View {
    // Pre-parsed data passed from parent (no JSON parsing needed here)
    let parsedEntries: [ParsedLexiconEntryData]
    /// Every link on the page, in order, for the sheet's previous and next.
    let linkItems: [LexiconTappableItem]
    let morphology: String?
    /// The word's English in this verse, shown with its morphology.
    var gloss: String? = nil
    /// The entry, and sense, the word's lettered number opens this page at.
    var subMeaningTarget: LexiconSubMeaningPick.Target? = nil
    var translationId: String? = nil
    var baseFontSize: CGFloat = 17
    var isCurrentPage: Bool = true  // True when swipe settles on this page (debounced)
    var strongsHitCounts: [String: Int] = [:]  // Hit counts for display
    var searchTerms: [String] = []  // Search terms to highlight
    var onSearchStrongs: ((String) -> Void)? = nil
    var onAnalyzeStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    // Shared state for cross-segment navigation
    @State private var sheetState: LexiconSheetState? = nil

    // Scroll-to-match state (only used when searchTerms is not empty)
    @State private var hasScrolledToMatch: Bool = false
    @State private var matchLocation: MatchLocation? = nil
    @State private var preciseMatchOffset: CGFloat? = nil
    /// Whether the match's row is built, and so says where the match is.
    @State private var isMatchDrawn = false
    @State private var scrollViewRef: UIScrollView? = nil
    /// Its long texts as laid out, and whether the person has scrolled it.
    @State private var hold = LexiconPageHold()

    // Named coordinate space for scroll-to-match
    private let scrollCoordinateSpaceName = "lexiconScroll"

    // Whether we need scroll-to-match functionality (only from search view)
    private var needsScrollToMatch: Bool { !searchTerms.isEmpty }

    // Scaled fonts
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }  // (+5%)

    /// The first entry, sense and field a search's words match: `senseIndex`
    /// is nil for a match in an entry's own field.
    private struct MatchLocation {
        let entryId: String
        let senseIndex: Int?
        let field: String

        /// The row the field is in, which a lazy stack can scroll to before
        /// it has built it, and then the field.
        var rowID: String {
            (senseIndex.map(LexiconEntryView.Part.sense) ?? .header).scrollID(in: entryId)
        }
        var fieldID: String { senseIndex == nil ? "\(entryId)-\(field)" : "\(rowID)-\(field)" }
    }

    private nonisolated static func firstMatch(
        of searchTerms: [String], in parsedEntries: [ParsedLexiconEntryData]
    ) -> MatchLocation? {
        guard !searchTerms.isEmpty else { return nil }
        for data in parsedEntries {
            let hasSenses = !data.senses.isEmpty

            // Check entry-level fields first (only for single-sense entries where these are rendered)
            if !hasSenses {
                // Check gloss (shown if no def)
                if data.entry.def == nil, let gloss = data.entry.gloss, !gloss.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, gloss) {
                        return MatchLocation(entryId: data.id, senseIndex: nil, field: "entry-gloss")
                    }
                }
                // Check definition
                if let def = data.entry.def, !def.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, def) {
                        return MatchLocation(entryId: data.id, senseIndex: nil, field: "entry-def")
                    }
                }
                // Check KJV usage
                if let kjv = data.entry.kjv, !kjv.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, kjv) {
                        return MatchLocation(entryId: data.id, senseIndex: nil, field: "entry-kjv")
                    }
                }
                // Check derivation
                if let deriv = data.entry.deriv, !deriv.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, deriv) {
                        return MatchLocation(entryId: data.id, senseIndex: nil, field: "entry-deriv")
                    }
                }
            }

            // Check senses - check each field individually to know where to scroll
            for (index, sense) in data.senses.enumerated() {
                // Check gloss first
                if let gloss = sense.gloss, !gloss.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, gloss) {
                        return MatchLocation(entryId: data.id, senseIndex: index, field: "gloss")
                    }
                }
                if let field = sense.matchingDefinition(searchTerms, in: data.entry.lexiconKey) {
                    return MatchLocation(entryId: data.id, senseIndex: index, field: field)
                }
                // Check usage
                if let usage = sense.usage, !usage.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, usage) {
                        return MatchLocation(entryId: data.id, senseIndex: index, field: "usage")
                    }
                }
                // Check derivation
                if let deriv = sense.derivationText, !deriv.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, deriv) {
                        return MatchLocation(entryId: data.id, senseIndex: index, field: "derivation")
                    }
                }
                // Check translation usages
                if let usages = sense.translationUsages {
                    for usage in usages {
                        let usageText = usage.translations.map { $0.word }.joined(separator: " ")
                        if LexiconSearchMarks.matches(searchTerms, usageText) {
                            return MatchLocation(entryId: data.id, senseIndex: index, field: "translationUsage-\(usage.version)")
                        }
                    }
                }
            }
        }
        return nil
    }

    private func navigateToPrev() {
        guard let current = sheetState, let newState = current.withPrev() else { return }
        sheetState = newState
    }

    private func navigateToNext() {
        guard let current = sheetState, let newState = current.withNext() else { return }
        sheetState = newState
    }

    private func displayTitle(for fullRef: String?, display: String) -> String {
        let ref = fullRef ?? display
        return ref.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
    }

    var body: some View {
        // Show loading spinner while swiping, content when settled
        if !isCurrentPage {
            // Loading state during swipe
            VStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if needsScrollToMatch {
            scrollViewWithMatchSupport
        } else {
            simpleScrollView
        }
    }

    // Simple scroll view for reader view (no search terms)
    private var simpleScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                lexiconContent
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
            }
            // The page is built anew each time it settles, at its top; it
            // opens at the word's pick instead, where there is one. Twice,
            // since a lazy stack guesses at the height of the rows above
            // until it has built those near the place.
            .task(id: subMeaningTarget) {
                hold.isLetGo = false
                hold.isPlaced = false
                scrollToTarget(proxy)
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                scrollToTarget(proxy)
                // A long text above is most often drawn by then.
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                hold.isPlaced = true
            }
            .onChange(of: hold.textsDrawn) { scrollToTarget(proxy) }
            // The page's own scrolls are not animated.
            .onScrollPhaseChange { if $1 != .idle { hold.isLetGo = true } }
        }
        .lampSheet(item: $sheetState) { state in
            sheetContent(state: state)
                .presentationDetents([.fraction(0.4), .medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        }
    }

    /// Opens the page at the word's sense, unless the person has scrolled it.
    private func scrollToTarget(_ proxy: ScrollViewProxy) {
        guard let subMeaningTarget, !hold.isLetGo else { return }
        proxy.scrollTo(subMeaningTarget.senseAnchor ?? subMeaningTarget.entryID, anchor: .top)
    }

    // Full scroll view with scroll-to-match support (search view case)
    private var scrollViewWithMatchSupport: some View {
        ScrollViewReader { proxy in
            ScrollView {
                lexiconContent
                    .padding()
                    .background(
                        ScrollViewFinder { scrollView in
                            if scrollViewRef == nil {
                                scrollViewRef = scrollView
                            }
                        }
                    )
                    // The content's, not the screen's: a match in a row built
                    // only once it is scrolled to is still placed right.
                    .coordinateSpace(name: scrollCoordinateSpaceName)
            }
            .onPreferenceChange(FirstMatchOffsetPreferenceKey.self) { offset in
                // Said again as the text above it takes its real height.
                isMatchDrawn = offset != nil
                if let offset { preciseMatchOffset = offset }
            }
            .task {
                guard !hasScrolledToMatch else { return }
                hasScrolledToMatch = true
                defer { hold.isPlaced = true }
                let (terms, entries) = (searchTerms, parsedEntries)
                let found = await Task.detached(priority: .userInitiated) { Self.firstMatch(of: terms, in: entries) }.value
                matchLocation = found
                do {
                    try await Task.sleep(for: .milliseconds(400))
                    if preciseMatchOffset != nil { return scrollToMatch() }
                    guard let found, !hold.isLetGo else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(found.rowID, anchor: .top) }
                    // Its row now built, the text says where its match is,
                    // or has none to mark, and the field is scrolled to.
                    try await Task.sleep(for: .milliseconds(400))
                    guard preciseMatchOffset == nil, !hold.isLetGo else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(found.fieldID, anchor: .top) }
                } catch { return }
            }
            .task(id: hold.textsDrawn) {
                guard hold.textsDrawn > 0, let matchLocation else { return }
                // Once the page has placed what is below the text. It may
                // have left the match's row so far off that it is no longer
                // built, and the field is found only after the row.
                for place in [matchLocation.fieldID, matchLocation.rowID, matchLocation.fieldID] {
                    do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                    guard !isMatchDrawn, !hold.isLetGo else { return }
                    proxy.scrollTo(place, anchor: .top)
                }
            }
            .onScrollPhaseChange { if $1 == .interacting { hold.isLetGo = true } }
            .onChange(of: preciseMatchOffset) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { scrollToMatch() }
            }
        }
        .lampSheet(item: $sheetState) { state in
            sheetContent(state: state)
                .presentationDetents([.fraction(0.4), .medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        }
    }

    /// Brings the match on screen, unless it is there or the person has
    /// scrolled the page since.
    private func scrollToMatch() {
        guard !hold.isLetGo, let preciseMatchOffset, let scrollView = scrollViewRef else { return }
        let offset = preciseMatchOffset + scrollView.adjustedContentInset.top
        let visibleTop = scrollView.contentOffset.y + 120
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
        guard offset < visibleTop || offset > visibleBottom - 50 else { return }
        let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        scrollView.setContentOffset(CGPoint(x: 0, y: min(max(0, offset - 120), maxScrollY)), animated: true)
    }

    /// A row of the page: a part of an entry, or the line under one.
    private struct Row: Identifiable {
        let id: String
        let entry: Int
        let part: LexiconEntryView.Part?
    }

    private var rows: [Row] {
        parsedEntries.indices.flatMap { index in
            let entry = parsedEntries[index].entry
            let parts = LexiconEntryView.Part.all(of: entry).map {
                Row(id: $0.scrollID(in: entry.id), entry: index, part: $0)
            }
            return index == parsedEntries.count - 1 ? parts : parts + [Row(id: "\(entry.id)-end", entry: index, part: nil)]
        }
    }

    private func part(_ part: LexiconEntryView.Part, of data: ParsedLexiconEntryData) -> LexiconEntryView {
        let match = matchLocation?.entryId == data.id ? matchLocation : nil
        return LexiconEntryView(
            entry: data.entry,
            part: part,
            translationId: translationId,
            onSearchStrongs: onSearchStrongs,
            onAnalyzeStrongs: onAnalyzeStrongs,
            onNavigateToVerse: onNavigateToVerse,
            baseFontSize: baseFontSize,
            hitCount: strongsHitCounts[data.entry.strongsId],
            isCurrentPage: true,  // Always true here since we only render when settled
            searchTerms: searchTerms,
            baseOffset: data.offset,
            sharedSheetState: $sheetState,
            sharedAllItems: linkItems,
            hold: hold,
            reportMatchForSense: match?.senseIndex,
            reportMatchForField: match?.field,
            scrollCoordinateSpace: scrollCoordinateSpaceName
        )
    }

    // Shared content for both scroll view variants (only rendered when page is settled)
    private var lexiconContent: some View {
        // A row for each sense, not each entry: a long entry has fifty.
        LazyVStack(alignment: .leading, spacing: LexiconEntryView.rowSpacing) {
            ForEach(rows) { row in
                if let part = row.part {
                    self.part(part, of: parsedEntries[row.entry])
                } else {
                    Divider()
                }
            }

            if let gloss, !gloss.isEmpty {
                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("In This Verse")
                        .font(captionFont)
                        .foregroundStyle(.secondary)
                    Text(gloss)
                        .font(.system(size: baseFontSize, design: LampToolText.current.design))
                        .textSelection(.enabled)
                }
            }

            if let morph = morphology, !morph.isEmpty {
                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("Morphology")
                        .font(captionFont)
                        .foregroundStyle(.secondary)
                    Text(morph)
                        .font(captionFont.monospaced())
                }
            }
        }
    }

    @ViewBuilder
    private func sheetContent(state: LexiconSheetState) -> some View {
        let item = state.currentItem
        NavigationStack {
            ScrollView {
                LexiconSheetItemContent(
                    itemType: item.type,
                    translationId: translationId,
                    onSearchStrongs: onSearchStrongs,
                    onNavigateToVerse: onNavigateToVerse
                )
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .navigationTitle(sheetTitle(for: item))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        sheetState = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let navigateAction = sheetNavigateAction(for: item) {
                        Button {
                            navigateAction()
                        } label: {
                            Image(systemName: "arrow.up.right")
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    if state.allItems.count > 1 {
                        Button {
                            navigateToPrev()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(!state.canNavigatePrev)

                        Spacer()

                        Text("\(state.currentIndex + 1) of \(state.allItems.count)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .padding(.horizontal, 8)

                        Spacer()

                        Button {
                            navigateToNext()
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(!state.canNavigateNext)
                    }
                }
            }
        }
    }

    private func sheetTitle(for item: LexiconTappableItem) -> String {
        switch item.type {
        case .strongs(let ref):
            return ref
        case .verseRef(let display, let verseId, _, let fullRef):
            // Use fullRef if available, otherwise check if display is a short form like "v1"
            if let ref = fullRef, !ref.isEmpty {
                return ref.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            }
            // If display is short (e.g., "v1", "1", "14-15"), generate full reference from verseId
            let trimmed = display.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if trimmed.count < 10 && !trimmed.contains(where: { $0.isLetter && $0.isUppercase }) {
                return formatVerseReference(verseId)
            }
            return trimmed
        case .bdbRef(let bdbId):
            return bdbId
        case .lexiconRef(let lexiconId, _):
            return lexiconId
        }
    }

    /// Format a verse ID (BBCCCVVV) into a human-readable reference like "Gen 1:1"
    private func formatVerseReference(_ verseId: Int) -> String {
        LampBibleReferenceFormatter.describeRange(from: verseId, to: verseId)
    }

    private func sheetNavigateAction(for item: LexiconTappableItem) -> (() -> Void)? {
        switch item.type {
        case .strongs:
            return nil  // Strong's entries don't navigate
        case .verseRef(_, let verseId, _, _):
            guard onNavigateToVerse != nil else { return nil }
            return {
                sheetState = nil
                onNavigateToVerse?(verseId)
            }
        case .bdbRef:
            return nil  // BDB entries don't navigate
        case .lexiconRef:
            return nil  // Lexicon entries don't navigate
        }
    }
}

// MARK: - Lexicon Sheet View (with swipeable lexicons)

/// Wrapper for Strong's search to use with sheet(item:)
struct StrongsSearchItem: Identifiable {
    let id = UUID()
    let strongsNum: String
}

/// Search sheet wrapper for presenting from lexicon
struct LexiconSearchSheet: View {
    let strongsNum: String
    let translationId: String
    let fontSize: Int
    let onNavigateToVerse: (Int) -> Void
    /// The translation the reader `onNavigateToVerse` moves shows, where it
    /// isn't `translationId`.
    var readerTranslationId: String? = nil

    @State private var isPresented: Bool = true
    @State private var requestScrollToVerseId: Int? = nil
    @State private var requestScrollAnimated: Bool = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SearchView(
            isPresented: $isPresented,
            translationId: translationId,
            requestScrollToVerseId: $requestScrollToVerseId,
            requestScrollAnimated: $requestScrollAnimated,
            initialSearchText: strongsNum,
            initialSearchMode: .strongs,
            initialSearchScope: .bible,  // Always use Bible search for Strong's lookup
            fontSize: fontSize,
            readerTranslationId: readerTranslationId
        )
        .onChange(of: isPresented) {
            if !isPresented {
                dismiss()
            }
        }
        .onChange(of: requestScrollToVerseId) {
            if let verseId = requestScrollToVerseId {
                onNavigateToVerse(verseId)
            }
        }
    }
}

// Background parsing queue
private let lexiconParsingQueue = DispatchQueue(label: "com.lampbible.lexiconParsing", qos: .userInitiated)

// Observable class to hold lexicon loading state
@MainActor
class LexiconLoader: ObservableObject {
    @Published var cachedLexicons: [String] = []
    @Published var cachedParsedData: [LampExactID: [ParsedLexiconEntryData]] = [:]
    /// Every link on each lexicon's page, in order.
    @Published var cachedLinkItems: [LampExactID: [LexiconTappableItem]] = [:]
    @Published var isLoading: Bool = true
    @Published var strongsHitCounts: [String: Int] = [:]  // Hit counts per Strong's number
    /// Where each lexicon's page opens, by the word's lettered numbers.
    @Published var subMeaningTargets: [LampExactID: LexiconSubMeaningPick.Target] = [:]
    private var loadGeneration = 0

    func load(
        strongs: [String],
        restrictToLexicon: String?,
        hebrewLexiconOrder: String,
        greekLexiconOrder: String,
        hiddenHebrewLexicons: String = "",
        hiddenGreekLexicons: String = "",
        translationId: String? = nil,  // For counting hits (GRDB translation ID)
        subKeys: [String] = [],  // The word's lettered numbers, which say where each page opens
        database: ModuleDatabase? = nil,
        lexiconsOnly: Bool = false
    ) {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        strongsHitCounts = [:]

        // Step 1 and 2, off the main thread: the lookups (every lexicon's
        // entry for every number, and each user dictionary's) and the parse of
        // their senses. On the main thread they held up the sheet as it opened.
        lexiconParsingQueue.async { [weak self] in
            // Keep each link's original spelling through the dictionary lookup.
            let entriesByNumber = Dictionary(
                strongs.map { ($0, LexiconLookup.allEntries(for: $0, database: database ?? .shared, lexiconsOnly: lexiconsOnly)) },
                uniquingKeysWith: { first, _ in first }
            )
            let lexicons = Self.computeAvailableLexicons(
                strongs: strongs,
                entriesByNumber: entriesByNumber,
                restrictToLexicon: restrictToLexicon,
                hebrewLexiconOrder: hebrewLexiconOrder,
                greekLexiconOrder: greekLexiconOrder,
                hiddenHebrewLexicons: hiddenHebrewLexicons,
                hiddenGreekLexicons: hiddenGreekLexicons
            )

            var parsedDataByLexicon: [LampExactID: [ParsedLexiconEntryData]] = [:]
            var linkItemsByLexicon: [LampExactID: [LexiconTappableItem]] = [:]
            var targetsByLexicon: [LampExactID: LexiconSubMeaningPick.Target] = [:]
            var mappingsBySubKey: [String: [String]] = [:]
            func letteredTargets(_ subKey: String) -> [String] {
                if let known = mappingsBySubKey[subKey] { return known }
                let targets = (try? BundledModuleDatabase.shared.getLexiconMappings(sourceKey: subKey)) ?? []
                mappingsBySubKey[subKey] = targets
                return targets
            }

            for lexiconKey in lexicons {
                var parsedData: [ParsedLexiconEntryData] = []
                var runningOffset = 0
                for entry in Self.computeEntries(for: lexiconKey, strongs: strongs, entriesByNumber: entriesByNumber) {
                    let senses = entry.parsedSenses
                    let hasSenses = !senses.isEmpty
                    parsedData.append(ParsedLexiconEntryData(
                        entry: entry,
                        senses: senses,
                        offset: runningOffset
                    ))
                    runningOffset += countPopoverItemsInEntry(entry, hasSenses: hasSenses, senses: senses)
                }
                parsedDataByLexicon[LampExactID(lexiconKey)] = parsedData
                linkItemsByLexicon[LampExactID(lexiconKey)] = parsedData.flatMap { $0.entry.linkItems(baseOffset: $0.offset) }
                targetsByLexicon[LampExactID(lexiconKey)] = LexiconSubMeaningPick.target(
                    subKeys: subKeys, entries: parsedData, letteredTargets: letteredTargets
                )
            }

            // Step 3: Update state on main thread, unless a later load began
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.cachedLexicons = lexicons
                self.cachedParsedData = parsedDataByLexicon
                self.cachedLinkItems = linkItemsByLexicon
                self.subMeaningTargets = targetsByLexicon
                self.isLoading = false

                // Step 4: Load hit counts asynchronously (after UI update)
                if let translationId = translationId {
                    self.loadHitCounts(for: strongs.map(LexiconLookup.displayKey), translationId: translationId, generation: generation)
                }
            }
        }
    }

    /// Loads Strong's hit counts using GRDB
    /// Called after initial UI update so loading state shows first
    /// Off the main thread, a verse's keys counted one after another: each
    /// count reads every verse that may tag its key.
    private func loadHitCounts(for strongs: [String], translationId: String, generation: Int) {
        lexiconParsingQueue.async { [weak self] in
            var counts: [String: Int] = [:]
            for strongsNum in strongs {
                counts[strongsNum] = (try? TranslationDatabase.shared.countStrongsOccurrences(
                    translationId: translationId,
                    strongsNum: strongsNum
                )) ?? 0
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.strongsHitCounts = counts
            }
        }
    }

    private nonisolated static func computeAvailableLexicons(
        strongs: [String],
        entriesByNumber: [String: [LexiconEntry]],
        restrictToLexicon: String?,
        hebrewLexiconOrder: String,
        greekLexiconOrder: String,
        hiddenHebrewLexicons: String = "",
        hiddenGreekLexicons: String = ""
    ) -> [String] {
        if let restricted = restrictToLexicon {
            return entriesByNumber.values.contains { entries in
                entries.contains { LampExactID.same($0.lexiconKey, restricted) }
            } ? [restricted] : []
        }

        let isHebrew = strongs.first.map(LexiconLookup.displayKey)?.hasPrefix("H") ?? false
        let hiddenString = isHebrew ? hiddenHebrewLexicons : hiddenGreekLexicons
        let hiddenKeys = parseHiddenLexiconKeys(hiddenString)

        var lexicons: Set<LampExactID> = []
        for num in strongs {
            for entry in entriesByNumber[num] ?? [] {
                // Skip hidden lexicons
                if !hiddenKeys.contains(LampExactID(entry.lexiconKey)) {
                    lexicons.insert(LampExactID(entry.lexiconKey))
                }
            }
        }

        let orderString = isHebrew ? hebrewLexiconOrder : greekLexiconOrder
        return LampModuleSelection.ordered(
            lexicons.sorted().map(\.string), preferredIDs: LexiconLookup.preferredKeys(in: orderString),
            id: { $0 }
        )
    }

    private nonisolated static func computeEntries(
        for lexiconKey: String,
        strongs: [String],
        entriesByNumber: [String: [LexiconEntry]]
    ) -> [LexiconEntry] {
        var result: [LexiconEntry] = []
        var seenIds = Set<LampExactID>()
        // A lexicon reached through a mapping, as BDB, may have several
        // entries for one number; the rest have one.
        for num in strongs {
            for entry in entriesByNumber[num] ?? [] where LampExactID.same(entry.lexiconKey, lexiconKey) {
                if seenIds.insert(LampExactID(entry.id)).inserted {
                    result.append(entry)
                }
            }
        }
        return result
    }
}

/// Where a word's lexicon page opens, by its lettered numbers (`subKey`):
/// core's rule (`LampSubMeaning.pick`), over a page's entries as this app
/// reads them, whose senses are their outline's rows (`parseUserSensesStatic`),
/// as core's `outline` is. A sense at any level that names the lettered number
/// first (TBESG's Joshua of Luke 3:29, `G2424K`), else the entry the lettered
/// number's own mapping row names (`H1254A` to BDB's "create", not "be fat"),
/// else nowhere: the page opens at its top, as before. It never filters or
/// reorders.
enum LexiconSubMeaningPick {
    struct Target: Equatable {
        /// The entry's id, which its view is scrolled by.
        let entryID: String
        /// The sense's row in the entry's outline, where a sense names the
        /// number: core's `Pick.outlineRow`.
        let outlineRow: Int?

        /// The scroll id of the sense's row (`LexiconEntryView`).
        var senseAnchor: String? { outlineRow.map { "\(entryID)-sense-\($0)" } }
    }

    /// `letteredTargets` gives a lettered number's mapping row's targets,
    /// as `getLexiconMappings(sourceKey:)` does.
    static func target(
        subKeys: [String],
        entries: [ParsedLexiconEntryData],
        letteredTargets: (String) -> [String]
    ) -> Target? {
        guard !subKeys.isEmpty else { return nil }
        // The lettered number of the plain key the entry was found by: its
        // own number and one letter, the letter's case kept.
        func subKey(of entry: LexiconEntry) -> String? {
            subKeys.lazy.compactMap {
                LampSubMeaning.key(for: entry.strongsId, strongs: entry.strongsId, subKey: $0)
            }.first
        }
        for data in entries {
            guard let subKey = subKey(of: data.entry),
                  let index = data.senses.firstIndex(where: { $0.subMeanings?.contains(subKey) == true })
            else { continue }
            return Target(entryID: data.id, outlineRow: index)
        }
        for data in entries {
            // Only an entry reached through a mapping has a mapped key to match.
            guard let subKey = subKey(of: data.entry), let mapped = data.entry.bdbId else { continue }
            let targets = Set(letteredTargets(subKey).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() })
            if targets.contains(mapped.uppercased()) {
                return Target(entryID: data.id, outlineRow: nil)
            }
        }
        return nil
    }
}

/// Where a search's words fall in a dictionary entry opened from its hit,
/// by core's rule (`LampSearchQuery.matchRanges`), the one the hit's snippet
/// was marked by, and the Mac's entry: a typed word where a word starts with
/// it, else anywhere; a quoted word or phrase whole.
enum LexiconSearchMarks {
    /// The direction marks the renderers put round Hebrew and numbers:
    /// drawn, never searched.
    private static let directionMarks: Set<unichar> = [
        0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
    ]

    /// In a text as stored, which holds no footnote markers.
    static func ranges(_ search: [String], in text: String) -> [NSRange] {
        ranges(search, in: text, skipping: [])
    }

    /// In a text as drawn: past the footnote markers the renderer put in, so
    /// a phrase one splits, "Holy[1] Spirit", still matches, and nothing
    /// else, so an entry's own brackets are searched as written.
    static func ranges(_ search: [String], in drawn: NSAttributedString) -> [NSRange] {
        ranges(search, in: drawn.string, skipping: CommentaryRenderer.footnoteMarkerRanges(in: drawn))
    }

    static func matches(_ search: [String], _ text: String) -> Bool {
        !ranges(search, in: text).isEmpty
    }

    private static func ranges(_ search: [String], in text: String, skipping markers: [NSRange]) -> [NSRange] {
        let query = LampSearchQuery(search.joined(separator: " "))
        guard !query.isEmpty, !text.isEmpty else { return [] }
        let source = text as NSString
        var skipping = markers
        for index in 0..<source.length where directionMarks.contains(source.character(at: index)) {
            skipping.append(NSRange(location: index, length: 1))
        }
        // Overlapping matches, as two phrases sharing a word, marked as one.
        var merged: [NSRange] = []
        let found = matches(of: query, in: text, skipping: skipping.sorted { $0.location < $1.location })
        for range in found.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, range.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Core's matches in `text` without `skipping`, as UTF-16 ranges in
    /// `text`: every position searched is mapped back, so a mark spans what
    /// was left out of the search. Core reads a phrase across a line break
    /// as the snippet does (core 6efbafa).
    private static func matches(of query: LampSearchQuery, in text: String, skipping: [NSRange]) -> [NSRange] {
        guard !skipping.isEmpty else { return characterRanges(of: query, in: text) }
        let source = text as NSString
        var units: [unichar] = []
        var origin: [Int] = []
        units.reserveCapacity(source.length)
        origin.reserveCapacity(source.length)
        var index = 0
        var skip = 0
        while index < source.length {
            while skip < skipping.count, NSMaxRange(skipping[skip]) <= index { skip += 1 }
            if skip < skipping.count, skipping[skip].location <= index {
                index = NSMaxRange(skipping[skip])
                skip += 1
                continue
            }
            units.append(source.character(at: index))
            origin.append(index)
            index += 1
        }
        let searched = String(utf16CodeUnits: units, count: units.count)
        return characterRanges(of: query, in: searched).compactMap { range in
            guard range.length > 0, range.location + range.length <= origin.count else { return nil }
            let lower = origin[range.location]
            return NSRange(location: lower, length: origin[range.location + range.length - 1] + 1 - lower)
        }
    }

    /// Core's matches in `text`, which it counts in Characters, as UTF-16
    /// ranges. In one walk along the text, in order: from its start for
    /// each, a long entry with many matches, as BDB's, took a quarter of a
    /// second.
    private static func characterRanges(of query: LampSearchQuery, in text: String) -> [NSRange] {
        var ranges: [NSRange] = []
        var index = text.startIndex
        var offset = 0
        for match in query.matchRanges(in: text).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard match.lowerBound >= offset,
                  let lower = text.index(index, offsetBy: match.lowerBound - offset, limitedBy: text.endIndex),
                  let upper = text.index(lower, offsetBy: match.count, limitedBy: text.endIndex) else { continue }
            ranges.append(NSRange(lower..<upper, in: text))
            index = lower
            offset = match.lowerBound
        }
        return ranges
    }
}

struct LexiconSheetView: View {
    let lookup: PhoneWordLookup
    var word: String { lookup.word.text }
    var strongs: [String] { lookup.word.strongs }
    var morphology: String? { lookup.word.morphology }
    var gloss: String? { lookup.word.gloss }
    var subKeys: [String] { lookup.word.subKeys }
    let translationId: String  // GRDB translation ID
    var onNavigateToVerse: ((Int) -> Void)? = nil
    /// The translation the reader `onNavigateToVerse` moves shows, where the
    /// host knows it differs from `translationId`: a verse from the
    /// analysis is mapped into it.
    var readerTranslationId: String? = nil
    var restrictToLexicon: String? { lookup.lexicon }
    var searchQuery: String? { lookup.query }
    @Environment(\.readerLexicon) private var readerLexicon
    var inPane = false
    @Environment(\.leaveStudySheet) private var leaveStudySheet
    @Environment(\.dismiss) private var dismiss
    @State private var currentPage: Int = 0
    @State private var settledPage: Int = 0  // Debounced - only updates when swipe finishes
    @State private var settleTask: Task<Void, Never>? = nil
    @State private var searchItem: StrongsSearchItem? = nil
    @State private var analysisItem: StrongsAnalysisItem? = nil
    @State private var requestScrollToVerseId: Int? = nil
    @State private var requestScrollAnimated: Bool = false
    // Use ObservableObject for async loading
    @StateObject private var loader = LexiconLoader()

    private struct Request: Hashable {
        let strongs: [LampExactID]
        let lexicon: LampExactID?
        let translation: LampExactID
        let subKeys: [LampExactID]
    }
    @State private var loading: Request?
    private var request: Request {
        Request(strongs: strongs.map(LampExactID.init), lexicon: restrictToLexicon.map(LampExactID.init),
                translation: LampExactID(translationId), subKeys: subKeys.map(LampExactID.init))
    }

    /// The tool panel's text size, which every dictionary sheet takes.
    private var scaledBaseFontSize: CGFloat {
        LampToolText.current.size
    }

    /// The search as typed, whole, for the entry to mark what it matched:
    /// split into bare words, its quotes and `*` were lost, and every word
    /// was marked wherever it fell inside another. Read by
    /// `LexiconSearchMarks`, by the rule the hit's snippet was marked by.
    private var searchTerms: [String] {
        guard let query = searchQuery?.trimmingCharacters(in: .whitespaces), !query.isEmpty else { return [] }
        return [query]
    }

    func sheetExit<Item>(for item: Binding<Item?>) -> StudySheetExit? {
        if inPane { return StudySheetExit { item.wrappedValue = nil } }
        return leaveStudySheet ?? StudySheetExit { dismiss() }
    }

    /// Opens search sheet for the given Strong's number
    private func openSearch(_ strongsNum: String) {
        searchItem = StrongsSearchItem(strongsNum: strongsNum)
    }

    /// Opens the analysis of the given Strong's number
    private func openAnalysis(_ strongsNum: String) {
        analysisItem = StrongsAnalysisItem(key: strongsNum)
    }

    /// Handle navigation from search results
    private func handleNavigateToVerse(_ verseId: Int) {
        searchItem = nil
        analysisItem = nil
        if !inPane { dismiss() }
        onNavigateToVerse?(verseId)
    }

    var body: some View {
        if inPane {
            pages
        } else {
            NavigationStack {
                pages
                    .navigationTitle(word)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { dismiss() }
                                .labelStyle(.iconOnly)
                                .accessibilityIdentifier("lamp.lexicon.close")
                        }
                        if readerLexicon.canOpenInPane(lookup) {
                            ToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    Button("Open in Tool Pane", systemImage: "rectangle.split.1x2") {
                                        let target = lookup.forPane(page: currentPage, in: loader.cachedLexicons)
                                        readerLexicon.openInPane(target, leaving: StudySheetExit {
                                            dismiss()
                                            leaveStudySheet?.dismiss()
                                        })
                                    }
                                } label: { Label("More", systemImage: "ellipsis") }
                                .accessibilityIdentifier("lamp.lexicon.more")
                            }
                        }
                    }
            }
        }
    }

    private var pages: some View {
        ZStack {
            VStack(spacing: 0) {
                if loading != request || loader.isLoading {
                    // Loading state - show immediately while data loads
                    VStack {
                        Spacer()
                        ProgressView()
                            .scaleEffect(1.2)
                        Spacer()
                    }
                } else if loader.cachedLexicons.count > 1 {
                    // Swipeable pages for multiple lexicons, each named at its
                    // top, with a pill for each below
                    TabView(selection: $currentPage) {
                        ForEach(Array(loader.cachedLexicons.enumerated()), id: \.offset) { index, lexiconKey in
                            LexiconPageView(
                                parsedEntries: loader.cachedParsedData[LampExactID(lexiconKey)] ?? [],
                                linkItems: loader.cachedLinkItems[LampExactID(lexiconKey)] ?? [],
                                morphology: morphology,
                                gloss: gloss,
                                subMeaningTarget: loader.subMeaningTargets[LampExactID(lexiconKey)],
                                translationId: translationId,
                                baseFontSize: scaledBaseFontSize,
                                isCurrentPage: settledPage == index,  // Only true when swipe finishes
                                strongsHitCounts: loader.strongsHitCounts,
                                searchTerms: searchTerms,
                                // Disable search when restricted to a specific lexicon (e.g., from module search)
                                onSearchStrongs: (!translationId.isEmpty && restrictToLexicon == nil) ? openSearch : nil,
                                onAnalyzeStrongs: (!translationId.isEmpty && restrictToLexicon == nil) ? openAnalysis : nil,
                                onNavigateToVerse: restrictToLexicon == nil ? handleNavigateToVerse : nil
                            )
                            .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: currentPage) { _, newPage in
                        if inPane { lookup.selectPage(newPage, in: loader.cachedLexicons) }
                        // Debounce: only update settledPage after swipe finishes (no change for 250ms)
                        settleTask?.cancel()
                        settleTask = Task {
                            try? await Task.sleep(nanoseconds: 250_000_000)  // 250ms
                            if !Task.isCancelled {
                                settledPage = newPage
                            }
                        }
                    }

                    // Pill page indicator
                    HStack(spacing: 8) {
                        ForEach(Array(loader.cachedLexicons.enumerated()), id: \.offset) { index, _ in
                            Capsule()
                                .fill(currentPage == index ? Color.primary : Color.secondary)
                                .frame(width: currentPage == index ? 20 : 8, height: 8)
                                .animation(.easeInOut(duration: 0.2), value: currentPage)
                                .onTapGesture {
                                    withAnimation {
                                        currentPage = index
                                    }
                                }
                        }
                    }
                    .padding(.vertical, 12)
                } else {
                    if loader.cachedLexicons.isEmpty && inPane {
                        Text("No lexicon entry found.").foregroundStyle(.secondary).padding()
                    } else if let lexiconKey = loader.cachedLexicons.first {
                        LexiconPageView(
                            parsedEntries: loader.cachedParsedData[LampExactID(lexiconKey)] ?? [],
                            linkItems: loader.cachedLinkItems[LampExactID(lexiconKey)] ?? [],
                            morphology: morphology,
                            gloss: gloss,
                            subMeaningTarget: loader.subMeaningTargets[LampExactID(lexiconKey)],
                            translationId: translationId,
                            baseFontSize: scaledBaseFontSize,
                            strongsHitCounts: loader.strongsHitCounts,
                            searchTerms: searchTerms,
                            // Disable search when restricted to a specific lexicon (e.g., from module search)
                            onSearchStrongs: (!translationId.isEmpty && restrictToLexicon == nil) ? openSearch : nil,
                            onAnalyzeStrongs: (!translationId.isEmpty && restrictToLexicon == nil) ? openAnalysis : nil,
                            onNavigateToVerse: restrictToLexicon == nil ? handleNavigateToVerse : nil
                        )
                    }
                }
            }
            .task(id: request) {
                let settings = await Task.detached(priority: .userInitiated) { UserDatabase.shared.getSettings() }.value
                guard !Task.isCancelled else { return }
                if loading != request {
                    settleTask?.cancel()
                    currentPage = 0
                    settledPage = 0
                }
                loading = request
                loader.load(
                    strongs: strongs,
                    restrictToLexicon: restrictToLexicon,
                    hebrewLexiconOrder: settings.hebrewLexiconOrder,
                    greekLexiconOrder: settings.greekLexiconOrder,
                    hiddenHebrewLexicons: settings.hiddenHebrewLexicons,
                    hiddenGreekLexicons: settings.hiddenGreekLexicons,
                    translationId: translationId,
                    subKeys: subKeys,
                    lexiconsOnly: inPane
                )
            }
            .onReceive(loader.$cachedLexicons.dropFirst()) { keys in
                guard inPane, loading == request, !keys.isEmpty else { return }
                let index = lookup.selectedPage(in: keys) ?? 0
                lookup.selectPage(index, in: keys)
                settleTask?.cancel()
                currentPage = index
                settledPage = index
            }
            .lampSheet(item: $searchItem) { item in
                LexiconSearchSheet(
                    strongsNum: item.strongsNum,
                    translationId: translationId,
                    fontSize: Int(LampToolText.current.size),
                    onNavigateToVerse: handleNavigateToVerse,
                    readerTranslationId: readerTranslationId
                )
                .environment(\.leaveStudySheet, sheetExit(for: $searchItem))
            }
            .lampSheet(item: $analysisItem) { item in
                StrongsAnalysisSheet(
                    key: item.key,
                    translationId: translationId,
                    reader: onNavigateToVerse == nil ? nil : ReaderDestination(
                        translationID: readerTranslationId ?? translationId, open: handleNavigateToVerse
                    )
                )
                .environment(\.leaveStudySheet, sheetExit(for: $analysisItem))
            }
        }
    }
}

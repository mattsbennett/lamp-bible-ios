//
//  LexiconView.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-29.
//

import SwiftUI
import GRDB
import LampCore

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
        var font: UIFont { LampToolText.current.uiFont(size: fontSize) }
    }

    struct RenderResult {
        let attributedString: NSAttributedString
        let tappableItems: [LexiconTappableItem]
    }

    /// Render plain text with embedded references to NSAttributedString
    /// Parses Strong's (H1234, G5678), verse refs, and BDB refs into tappable links
    /// URLs include indices for prev/next navigation: lampbible://type/index/value
    static func render(_ text: String, references: [VerseRef]? = nil, style: Style = Style(), baseOffset: Int = 0) -> RenderResult {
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
func countPopoverItemsInSense(_ sense: DictionarySense) -> Int {
    countPopoverItemsInField(sense.leadText, references: sense.references)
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

extension DictionarySense {
    /// The text drawn first under a sense's mark: its definition, or, where
    /// it has none, its short definition, as an outline's point is often all
    /// it says ("b. a saying").
    var leadText: FlexibleTextField? {
        definition ?? (shortDefinitionText?.isEmpty == false ? shortDefinition : nil)
    }
}

/// Counts tappable annotations in annotated text as the definition view lays
/// them on: a scripture annotation one per passage, a Strong's number or a
/// lexicon reference one where it names something.
private func countTappableAnnotations(_ annotatedText: AnnotatedText) -> Int {
    guard let annotations = annotatedText.annotations else { return 0 }
    return annotations.reduce(0) { count, annotation in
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
    let outline = DictionarySense.outline(DictionarySense.senses(fromJSON: json))
    return outline.contains(where: \.hasOwnText) ? outline : []
}

/// Parse senses based on lexicon type
private func parseSensesForEntry(_ entry: LexiconEntry) -> [DictionarySense] {
    // All dictionaries (including BDB) now use the same schema
    return parseUserSensesStatic(entry.sensesJson)
}

extension LexiconEntry {
    /// The entry's senses, as `LexiconEntryView` is handed them.
    var parsedSenses: [DictionarySense] { parseSensesForEntry(self) }
}

/// Thread-safe popover count that doesn't require Realm access
/// Uses simple regex counting instead of full verse reference parsing
private func countPopoverItemsInTextThreadSafe(_ text: String) -> Int {
    // Count Strong's numbers: H1234, G5678, or bracketed ⟨H1234⟩
    let strongsPattern = #"⟨[GH]\d+⟩|(?<![A-Za-z])[GH]\d+(?![A-Za-z0-9])"#
    // Count annotated verse refs: ⟦...⟧
    let annotatedRefPattern = #"⟦[^⟧]+⟧"#
    // Count BDB cross-refs: ⦃BDB...⦄
    let bdbRefPattern = #"⦃BDB\d+⦄"#
    // Count plain verse refs: Book chapter:verse
    let plainRefPattern = #"\(?\b([1-3]?\s*[A-Z][a-z]+\.?)\s+(\d+):(\d+)\)?"#

    var count = 0

    // Count Strong's numbers
    if let regex = try? NSRegularExpression(pattern: strongsPattern) {
        count += regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    // Count annotated verse refs
    if let regex = try? NSRegularExpression(pattern: annotatedRefPattern) {
        count += regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    // Count BDB cross-refs
    if let regex = try? NSRegularExpression(pattern: bdbRefPattern) {
        count += regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    // Count plain verse refs (only if no annotated refs, to avoid double-counting)
    if count == 0, let regex = try? NSRegularExpression(pattern: plainRefPattern) {
        count += regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    return count
}

/// Thread-safe popover count for a user dictionary sense
private func countPopoverItemsInSenseThreadSafe(_ sense: DictionarySense) -> Int {
    var count = 0

    // Count items in the text drawn first
    if let lead = sense.leadText {
        if lead.hasAnnotations {
            // v2.0 format: count tappable annotations
            count += countTappableAnnotations(lead.asAnnotatedText)
        } else {
            // v1.0 format: count markers in plain text
            count += countPopoverItemsInTextThreadSafe(lead.plainText)
        }
    }

    // Count items in derivation
    if let derivation = sense.derivation {
        if derivation.hasAnnotations {
            count += countTappableAnnotations(derivation.asAnnotatedText)
        } else {
            count += countPopoverItemsInTextThreadSafe(derivation.plainText)
        }
    }

    return count
}

/// Thread-safe popover count for an entry (no Realm access)
private func countPopoverItemsInEntryThreadSafe(_ entry: LexiconEntry, hasSenses: Bool, senses: [DictionarySense]) -> Int {
    var count = 0

    // Top-level definition (only for entries without multiple senses)
    if let def = entry.def, !def.isEmpty, !hasSenses {
        count += countPopoverItemsInTextThreadSafe(def)
    }

    // Derivation (only for entries without multiple senses)
    if let deriv = entry.deriv, !deriv.isEmpty, !hasSenses {
        count += countPopoverItemsInTextThreadSafe(deriv)
    }

    // Senses (BDB and user dictionaries use same format)
    if hasSenses {
        for sense in senses {
            count += countPopoverItemsInSenseThreadSafe(sense)
        }
    }

    return count
}

/// Counts all popover items in a lexicon entry (for cross-segment swipe navigation)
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
            count += countPopoverItemsInSense(sense)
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
/// For annotated text, uses AnnotatedDefinitionTextView with sheet integration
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
    var sharedAllItems: Binding<[LexiconTappableItem]>? = nil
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
                // Use AnnotatedDefinitionTextView for annotated text (v2.0 format) with sheet integration
                AnnotatedDefinitionTextView(
                    annotatedText: field.asAnnotatedText,
                    fontSize: effectiveFontSize,
                    sourceLexicon: sourceLexicon,
                    baseOffset: baseOffset,
                    searchTerms: searchTerms,
                    shouldReportMatchOffset: shouldReportMatchOffset,
                    onLinkTap: { index in
                        // Find the tapped item
                        let allItems = sharedAllItems?.wrappedValue ?? tappableItems
                        if let item = allItems.first(where: { $0.index == index }) {
                            effectiveSheetState.wrappedValue = LexiconSheetState(currentItem: item, allItems: allItems)
                        }
                    },
                    onItemsParsed: { items in
                        tappableItems = items
                        // Update shared items if using shared state
                        if let sharedItems = sharedAllItems {
                            let otherItems = sharedItems.wrappedValue.filter { item in
                                item.index < baseOffset || item.index >= baseOffset + items.count
                            }
                            sharedItems.wrappedValue = (otherItems + items).sorted { $0.index < $1.index }
                        }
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
                .sheet(item: sharedSheetState == nil ? $localSheetState : .constant(nil)) { state in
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
        let book = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000
        let bookName = (try? BundledModuleDatabase.shared.getBook(id: book))?.name ?? "Book \(book)"
        return "\(bookName) \(chapter):\(verse)"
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
    var sharedAllItems: Binding<[LexiconTappableItem]>? = nil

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
            LexiconTextView(
                text: text,
                references: references,
                style: textStyle,
                baseOffset: baseOffset,
                onLinkTap: { index in
                    // Find the tapped item
                    if let item = tappableItems.first(where: { $0.index == index }) {
                        // Use shared items if available, otherwise local items
                        let allItems = sharedAllItems?.wrappedValue ?? tappableItems
                        effectiveSheetState.wrappedValue = SheetState(currentItem: item, allItems: allItems)
                    }
                },
                onItemsParsed: { items in
                    tappableItems = items
                    // Update shared items if using shared state
                    if let sharedItems = sharedAllItems {
                        // Remove old items from this segment and add new ones
                        let otherItems = sharedItems.wrappedValue.filter { item in
                            item.index < baseOffset || item.index >= baseOffset + items.count
                        }
                        sharedItems.wrappedValue = (otherItems + items).sorted { $0.index < $1.index }
                    }
                },
                shouldReportMatchOffset: shouldReportMatchOffset,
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
            .sheet(item: sharedSheetState == nil ? $localSheetState : .constant(nil)) { state in
                sheetContent(state: state)
                    .presentationDetents([.fraction(0.3), .medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
            }
        }
        // No placeholder - parent view handles loading state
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
        let book = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000
        let bookName = (try? BundledModuleDatabase.shared.getBook(id: book))?.name ?? "Book \(book)"
        return "\(bookName) \(chapter):\(verse)"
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

    private var userSettings: UserSettings {
        UserDatabase.shared.getSettings()
    }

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
    /// The first lexicon's entry and its senses, looked up once off the main
    /// thread rather than on every render (the hit count's arrival is one).
    @State private var loaded: (entry: LexiconEntry, senses: [DictionarySense])?
    @State private var hasLoaded = false

    private func loadEntry() async {
        let key = strongsNum
        // The reader's first lexicon for the key's language, as the word's
        // own sheet opens on, hidden ones skipped: the first entry found was
        // whichever came back first, often Strong's over the reader's own
        // dictionary placed above it.
        let settings = UserDatabase.shared.getSettings()
        let isHebrew = LampStrongsKey.normalized(key).hasPrefix("H")
        let order = isHebrew ? settings.hebrewLexiconOrder : settings.greekLexiconOrder
        let hidden = isHebrew ? settings.hiddenHebrewLexicons : settings.hiddenGreekLexicons
        let result = await Task.detached(priority: .userInitiated) { () -> (entry: LexiconEntry, senses: [DictionarySense])? in
            guard let entry = visibleLexiconEntries(for: key, orderString: order, hiddenString: hidden).first
                ?? LexiconLookup.sortedEntries(for: key, orderString: order).first
            else { return nil }
            return (entry, parseSensesForEntry(entry))
        }.value
        guard !Task.isCancelled else { return }
        loaded = result
        hasLoaded = true
    }

    /// Off the main thread: a count reads every verse that may tag the key.
    private func loadHitCount() async {
        guard let transId = translationId else { return }
        let key = strongsNum
        hitCount = await Task.detached(priority: .userInitiated) {
            (try? TranslationDatabase.shared.countStrongsOccurrences(translationId: transId, strongsNum: key)) ?? 0
        }.value
    }

    var body: some View {
        Group {
            if !hasLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if let loaded {
                LexiconEntryView(
                    entry: loaded.entry,
                    senses: loaded.senses,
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
        .task(id: strongsNum) { await loadEntry() }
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
        if let entry = LexiconLookup.lookupBDB(bdbId) {
            let senses = parseUserSensesStatic(entry.sensesJson)
            LexiconEntryView(
                entry: entry,
                senses: senses,
                translationId: translationId,
                onSearchStrongs: onSearchStrongs,
                onNavigateToVerse: onNavigateToVerse,
                baseFontSize: baseFontSize
            )
        } else {
            Text("BDB entry not found: \(bdbId)")
                .foregroundStyle(.secondary)
        }
    }
}

/// Lexicon cross-reference content for sheet display (user dictionary entries)
private struct LexiconRefContent: View {
    let lexiconId: String
    var source: String? = nil
    var translationId: String? = nil
    var onSearchStrongs: ((String) -> Void)? = nil
    var onNavigateToVerse: ((Int) -> Void)? = nil
    var baseFontSize: CGFloat = 17

    var body: some View {
        if let entry = LexiconLookup.lookupUserDictionary(lexiconId, in: source) {
            let senses = parseUserSensesStatic(entry.sensesJson)
            LexiconEntryView(
                entry: entry,
                senses: senses,
                translationId: translationId,
                onSearchStrongs: onSearchStrongs,
                onNavigateToVerse: onNavigateToVerse,
                baseFontSize: baseFontSize
            )
        } else {
            Text("Lexicon entry not found: \(lexiconId)")
                .foregroundStyle(.secondary)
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

/// UIKit UITextView wrapper using TextKit 1 for proper text wrapping and link handling
private struct LinkedTextView: UIViewRepresentable {
    let text: String
    let font: Font
    let fontSize: CGFloat?  // Explicit font size (preferred over deriving from Font)
    let references: [VerseRef]?
    let baseOffset: Int
    let searchTerms: [String]  // Search terms to highlight with yellow background
    var shouldReportMatchOffset: Bool = false  // Whether to report first match offset for scrolling
    let onLinkTap: (Int) -> Void
    let onItemsParsed: ([TappableItem]) -> Void
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil  // Callback to report first match Y offset

    func makeUIView(context: Context) -> TappableTextView {
        let textView = TappableTextView()
        textView.isEditable = false
        // Selectable, so a word can be looked up, copied or shared.
        textView.isSelectable = true
        // Apple's Writing Tools only with the AI features on.
        AIFeatures.shared.govern(textView)
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        textView.onTappableIndexTap = context.coordinator.handleTap
        return textView
    }

    func updateUIView(_ textView: TappableTextView, context: Context) {
        // Only update if text or search terms changed
        if context.coordinator.lastText != text || context.coordinator.lastSearchTerms != searchTerms {
            context.coordinator.lastText = text
            context.coordinator.lastSearchTerms = searchTerms
            let (attrString, items) = buildAttributedString()
            textView.attributedText = attrString
            context.coordinator.onLinkTap = onLinkTap
            textView.invalidateIntrinsicContentSize()

            DispatchQueue.main.async {
                onItemsParsed(items)
            }
        }

        // Report first match offset if requested
        if shouldReportMatchOffset, let callback = onFirstMatchOffset, !searchTerms.isEmpty {
            DispatchQueue.main.async {
                textView.layoutIfNeeded()
                if let matchRange = self.findFirstMatchRange(in: text) {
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
        LexiconSearchMarks.ranges(searchTerms, in: content).min { $0.location < $1.location }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTap: onLinkTap)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TappableTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width
        let size = uiView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height)
    }

    private func buildAttributedString() -> (NSAttributedString, [TappableItem]) {
        let segments = references != nil
            ? parseLinkedTextWithReferences(text, references: references)
            : parseLinkedTextSegments(text)

        let result = NSMutableAttributedString()
        var tappableItems: [TappableItem] = []
        var popoverIndex = baseOffset
        // Use explicit fontSize if provided, otherwise derive from Font
        let effectiveFontSize = fontSize ?? fontPointSize(from: font)
        let uiFont = UIFont.systemFont(ofSize: effectiveFontSize)

        // Add paragraph style for better line/paragraph spacing
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = effectiveFontSize * 0.4  // 40% of font size
        paragraphStyle.paragraphSpacing = effectiveFontSize * 0.5  // 50% of font size between paragraphs
        // Force LTR base direction to prevent RTL Hebrew from reordering mixed content
        paragraphStyle.baseWritingDirection = .leftToRight

        for segment in segments {
            switch segment {
            case .text(let str):
                result.append(NSAttributedString(string: str, attributes: [
                    .font: uiFont,
                    .foregroundColor: UIColor.label,
                    .paragraphStyle: paragraphStyle
                ]))

            case .strongs(let ref):
                result.append(NSAttributedString(string: ref, attributes: [
                    .font: uiFont,
                    .foregroundColor: UIColor.lampOriginalLanguageInText,
                    .paragraphStyle: paragraphStyle,
                    TappableIndexAttributeKey: popoverIndex
                ]))
                tappableItems.append(TappableItem(index: popoverIndex, type: .strongs(ref)))
                popoverIndex += 1

            case .verseRef(let display, let verseId, let endVerseId, let fullRef):
                result.append(NSAttributedString(string: display, attributes: [
                    .font: uiFont,
                    .foregroundColor: UIColor.lampLink,
                    .paragraphStyle: paragraphStyle,
                    TappableIndexAttributeKey: popoverIndex
                ]))
                tappableItems.append(TappableItem(index: popoverIndex, type: .verseRef(display: display, verseId: verseId, endVerseId: endVerseId, fullRef: fullRef)))
                popoverIndex += 1

            case .bdbRef(let bdbId):
                result.append(NSAttributedString(string: bdbId, attributes: [
                    .font: uiFont,
                    .foregroundColor: UIColor.lampOriginalLanguageInText,
                    .paragraphStyle: paragraphStyle,
                    TappableIndexAttributeKey: popoverIndex
                ]))
                tappableItems.append(TappableItem(index: popoverIndex, type: .bdbRef(bdbId)))
                popoverIndex += 1
            }
        }

        // What the search matched, by core's rule, as its hit's snippet marked it.
        for range in LexiconSearchMarks.ranges(searchTerms, in: result) {
            result.markFindMatch(in: range)
        }

        return (result, tappableItems)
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

    class Coordinator {
        var onLinkTap: (Int) -> Void
        var lastText: String = ""
        var lastSearchTerms: [String] = []

        init(onLinkTap: @escaping (Int) -> Void) {
            self.onLinkTap = onLinkTap
        }

        func handleTap(_ index: Int) {
            onLinkTap(index)
        }
    }
}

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

/// Custom UITextView subclass using TextKit 1 with tap handling
private class TappableTextView: UITextView {
    var onTappableIndexTap: ((Int) -> Void)?
    private let linkTapDelegate = LinkTapGestureDelegate()

    // Use TextKit 1
    private let textKit1LayoutManager = NSLayoutManager()
    private let textKit1TextContainer = NSTextContainer()
    private let textKit1TextStorage = NSTextStorage()

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        // Set up TextKit 1 stack
        textKit1TextStorage.addLayoutManager(textKit1LayoutManager)
        textKit1LayoutManager.addTextContainer(textKit1TextContainer)
        textKit1TextContainer.widthTracksTextView = true
        textKit1TextContainer.heightTracksTextView = false

        super.init(frame: frame, textContainer: textKit1TextContainer)

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tapGesture.delegate = linkTapDelegate
        addGestureRecognizer(tapGesture)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: self)

        // Adjust for text container inset
        let textContainerOffset = CGPoint(
            x: textContainerInset.left,
            y: textContainerInset.top
        )
        let locationInTextContainer = CGPoint(
            x: location.x - textContainerOffset.x,
            y: location.y - textContainerOffset.y
        )

        // Get character index at tap location
        let characterIndex = textKit1LayoutManager.characterIndex(
            tappedAt: locationInTextContainer,
            in: textKit1TextContainer
        )

        guard characterIndex < textKit1TextStorage.length else { return }

        let attributes = textKit1TextStorage.attributes(at: characterIndex, effectiveRange: nil)
        if let tappableIndex = attributes[TappableIndexAttributeKey] as? Int {
            onTappableIndexTap?(tappableIndex)
        }
    }

    override var attributedText: NSAttributedString! {
        didSet {
            textKit1TextStorage.setAttributedString(attributedText ?? NSAttributedString())
        }
    }
}

// MARK: - Annotated Definition Text View (v2.0 Schema Support)

/// UIKit-based view for rendering v2.0 annotated text with sheet integration
/// Uses CommentaryRenderer for attributed string generation, with tappable items for sheet navigation
private struct AnnotatedDefinitionTextView: UIViewRepresentable {
    let annotatedText: AnnotatedText
    let fontSize: CGFloat
    /// The lexicon the text is from, where its references are looked up first.
    var sourceLexicon: String? = nil
    let baseOffset: Int
    let searchTerms: [String]
    var shouldReportMatchOffset: Bool = false  // Whether to report first match offset for scrolling
    let onLinkTap: (Int) -> Void
    let onItemsParsed: ([TappableItem]) -> Void
    var onFirstMatchOffset: ((CGFloat) -> Void)? = nil  // Callback to report first match Y offset

    func makeUIView(context: Context) -> TappableTextView {
        let textView = TappableTextView()
        textView.isEditable = false
        // Selectable, so a word can be looked up, copied or shared.
        textView.isSelectable = true
        // Apple's Writing Tools only with the AI features on.
        AIFeatures.shared.govern(textView)
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        textView.onTappableIndexTap = context.coordinator.handleTap
        return textView
    }

    func updateUIView(_ textView: TappableTextView, context: Context) {
        // Only update if text or search terms changed
        let textId = "\(annotatedText.text.hashValue)_\(fontSize)"
        if context.coordinator.lastTextId != textId || context.coordinator.lastSearchTerms != searchTerms {
            context.coordinator.lastTextId = textId
            context.coordinator.lastSearchTerms = searchTerms
            let (attrString, items) = buildAttributedString()
            textView.attributedText = attrString
            context.coordinator.onLinkTap = onLinkTap
            textView.invalidateIntrinsicContentSize()

            DispatchQueue.main.async {
                onItemsParsed(items)
            }
        }

        // Report first match offset if requested
        if shouldReportMatchOffset, let callback = onFirstMatchOffset, !searchTerms.isEmpty {
            DispatchQueue.main.async {
                textView.layoutIfNeeded()
                // Searched in the text as drawn, which left-to-right marks and
                // footnote markers have moved off the module text's offsets.
                if let matchRange = self.firstDrawnMatchRange(in: textView.attributedText ?? NSAttributedString(string: annotatedText.text)) {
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

    /// The first match in the text as drawn, past its footnote markers.
    private func firstDrawnMatchRange(in drawn: NSAttributedString) -> NSRange? {
        LexiconSearchMarks.ranges(searchTerms, in: drawn).min { $0.location < $1.location }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTap: onLinkTap)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TappableTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        let constraintSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        let fittingSize = uiView.sizeThatFits(constraintSize)
        return CGSize(width: width, height: fittingSize.height)
    }

    private func buildAttributedString() -> (NSAttributedString, [TappableItem]) {
        var tappableItems: [TappableItem] = []
        var itemIndex = baseOffset

        // Use CommentaryRenderer style
        // The tool panel's typeface and spacing, as every dictionary sheet's.
        let toolText = LampToolText.current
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

        // Get the base attributed string from CommentaryRenderer
        // Numbers after Hebrew are held left to right last, below, since the
        // tappable ranges here are laid on by the text's own offsets.
        let baseAttrString = CommentaryRenderer.renderUIKit(annotatedText, style: style, holdsNumbersLeftToRight: false)
        let mutableAttrString = NSMutableAttributedString(attributedString: baseAttrString)

        // Add tappable index attributes and collect items
        if let annotations = annotatedText.annotations {
            for annotation in annotations {
                // Where it is drawn: scalar offsets, checked against its text
                guard let nsRange = annotatedText.nsRange(of: annotation, byText: true) else { continue }

                // Create tappable item based on annotation type
                let tappableType: TappableItem.TappableItemType?
                var laterPassages: [TappableItem.TappableItemType] = []
                switch annotation.type {
                case .strongs:
                    let strongsNum = annotation.data?.strongs ?? annotation.id ?? ""
                    if !strongsNum.isEmpty {
                        tappableType = .strongs(strongsNum)
                    } else {
                        tappableType = nil
                    }
                case .scripture:
                    // One link per passage: the text opens the first, and the
                    // sheet swipes on through the rest of a list ("7:21, 28").
                    let passages = annotation.lexiconPassages
                    if let first = passages.first {
                        let display = annotation.text ?? (annotatedText.text as NSString).substring(with: nsRange)
                        // A list's previews are each titled by their own passage.
                        func title(_ passage: (start: Int, end: Int?)) -> String? {
                            passages.count > 1 ? passageTitle(start: passage.start, end: passage.end) : nil
                        }
                        tappableType = .verseRef(display: display, verseId: first.start, endVerseId: first.end, fullRef: title(first))
                        for passage in passages.dropFirst() {
                            laterPassages.append(.verseRef(display: display, verseId: passage.start, endVerseId: passage.end, fullRef: title(passage)))
                        }
                    } else {
                        tappableType = nil
                    }
                case .lexiconRef:
                    tappableType = annotation.lexiconTarget.map { .lexiconRef($0, source: sourceLexicon) }
                default:
                    tappableType = nil
                }

                if let itemType = tappableType {
                    tappableItems.append(TappableItem(index: itemIndex, type: itemType))

                    // Add tappable index attribute to the range
                    if nsRange.location + nsRange.length <= mutableAttrString.length {
                        mutableAttrString.addAttribute(TappableIndexAttributeKey, value: itemIndex, range: nsRange)
                    }

                    itemIndex += 1
                }
                for passage in laterPassages {
                    tappableItems.append(TappableItem(index: itemIndex, type: passage))
                    itemIndex += 1
                }
            }
        }

        // What the search matched, by core's rule, as its hit's snippet marked it.
        for range in LexiconSearchMarks.ranges(searchTerms, in: mutableAttrString) {
            mutableAttrString.markFindMatch(in: range)
        }

        CommentaryRenderer.holdNumbersLeftToRight(in: mutableAttrString)
        return (mutableAttrString, tappableItems)
    }

    class Coordinator {
        var onLinkTap: (Int) -> Void
        var lastTextId: String = ""
        var lastSearchTerms: [String] = []

        init(onLinkTap: @escaping (Int) -> Void) {
            self.onLinkTap = onLinkTap
        }

        func handleTap(_ index: Int) {
            onLinkTap(index)
        }
    }
}

// MARK: - Lexicon Entry Data

struct LexiconEntry: Identifiable {
    let id: String  // e.g., "H1-strongs" or "G18-dodson" or "BDB871-bdb"
    let strongsId: String
    let lemma: String
    let xlit: String?
    let pron: String?
    let def: String?
    let kjv: String?
    let deriv: String?
    let lexiconKey: String  // "strongs", "bdb", "dodson", "tbesg", "user-<module>"
    let lexiconName: String  // Display name

    // Extended fields (used by BDB and user dictionaries)
    let pos: String?  // Part of speech
    let gloss: String?  // Short gloss/meaning
    let sensesJson: String?  // Full senses data as JSON (DictionarySense schema for all dictionaries)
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
        pos: String? = nil,
        gloss: String? = nil,
        sensesJson: String? = nil,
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
        self.pos = pos
        self.gloss = gloss
        self.sensesJson = sensesJson
        self.referencesJson = referencesJson
        self.bdbId = bdbId
        self.homograph = homograph
    }
}

// MARK: - Lexicon Entry Display

struct LexiconEntryView: View {
    let entry: LexiconEntry
    // Pre-parsed senses passed from parent (BDB and user dictionaries use same format)
    let senses: [DictionarySense]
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
    var sharedAllItems: Binding<[LexiconTappableItem]>? = nil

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
        !senses.isEmpty
    }

    /// Parse top-level references from referencesJson for annotated text linking
    private var topLevelReferences: [VerseRef]? {
        guard let json = entry.referencesJson, !json.isEmpty,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([VerseRef].self, from: data)
    }

    /// Count items in the top-level definition for offset calculation
    private var topLevelDefItemCount: Int {
        guard let def = entry.def, !def.isEmpty, !hasSenses else { return 0 }
        return countPopoverItemsInText(def, references: topLevelReferences)
    }

    /// Part of speech lifted from first sense (when only first sense has POS)
    private var liftedPartOfSpeech: String? {
        guard hasSenses else { return nil }

        // Check if only the first sense has a non-empty POS
        guard let firstPos = senses.first?.partOfSpeech, !firstPos.isEmpty else { return nil }

        // Verify no other senses have a POS
        let otherSensesHavePos = senses.dropFirst().contains {
            if let pos = $0.partOfSpeech, !pos.isEmpty { return true }
            return false
        }

        return otherSensesHavePos ? nil : firstPos
    }

    /// A header word set in the reader's serif, which draws Greek and Hebrew
    /// with the same care as the English.
    private var lemmaFont: Font { .system(size: baseFontSize * 1.6, weight: .regular, design: .serif) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Which lexicon this is, a quiet line above the word: capitals, but
            // small and faint, since at the section labels' size and colour a
            // long name such as "Complete Word Study Dictionary: Old
            // Testament" shouted.
            Text(entry.lexiconName.uppercased())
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
                        .foregroundStyle(LampTheme.readerText)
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
                .id("\(entry.id)-entry-gloss")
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
                    references: topLevelReferences,
                    isCurrentPage: isCurrentPage,
                    baseOffset: baseOffset,
                    sharedSheetState: sharedSheetState,
                    sharedAllItems: sharedAllItems,
                    searchTerms: searchTerms,
                    shouldReportMatchOffset: reportMatchForSense == nil && reportMatchForField == "entry-def",
                    scrollCoordinateSpace: scrollCoordinateSpace
                )
                .id("\(entry.id)-entry-def")
            }

            // Senses (BDB and user dictionaries use same format)
            if hasSenses {
                // Pre-compute offsets for each sense
                let senseOffsets = senses.enumerated().reduce(into: [Int: Int]()) { result, item in
                    let (index, _) = item
                    if index == 0 {
                        result[index] = baseOffset + topLevelDefItemCount
                    } else {
                        let prevSense = senses[index - 1]
                        result[index] = (result[index - 1] ?? 0) + countPopoverItemsInSense(prevSense)
                    }
                }

                // The lexicon's own marks where it prints them, else the
                // top-level senses numbered; each level indented under the last.
                let marks = DictionarySense.marks(for: senses)

                VStack(alignment: .leading, spacing: 10) {
                    LexiconSectionLabel(senses.count == 1 ? "Sense" : "Senses", size: baseFontSize * 0.76)

                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(Array(senses.enumerated()), id: \.offset) { index, sense in
                            if index > 0 && sense.depth == 0 {
                                Divider()
                            }

                            UserDictionarySenseView(
                                sense: sense,
                                senseNumber: index + 1,
                                mark: marks[index],
                                sourceLexicon: entry.lexiconKey,
                                entryId: entry.id,
                                hidePartOfSpeech: index == 0 && liftedPartOfSpeech != nil,
                                baseFontSize: baseFontSize,
                                translationId: translationId,
                                onSearchStrongs: onSearchStrongs,
                                onNavigateToVerse: onNavigateToVerse,
                                isCurrentPage: isCurrentPage,
                                searchTerms: searchTerms,
                                baseOffset: senseOffsets[index] ?? 0,
                                sharedSheetState: sharedSheetState,
                                sharedAllItems: sharedAllItems,
                                reportMatchForField: reportMatchForSense == index ? reportMatchForField : nil,
                                scrollCoordinateSpace: scrollCoordinateSpace
                            )
                            .id("\(entry.id)-sense-\(index)")
                            .padding(.leading, CGFloat(sense.depth) * baseFontSize * 1.1)
                        }
                    }
                }
                .padding(.top, 12)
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
                .id("\(entry.id)-entry-deriv")
            }
        }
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
    @State private var entries: [LampDictionaryResult]?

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
        .task(id: key) {
            entries = nil
            let key = key
            entries = await Task.detached(priority: .userInitiated) { Self.entries(forKey: key) }.value
        }
    }

    private func utterance(_ reading: LampPronunciation.GreekReading) -> LampPronunciation.Utterance? {
        entries.flatMap { LampPronunciation.utterance(forKey: key, entries: $0, greekReading: reading) }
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
                moduleName: entry.lexiconName,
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
    let sense: DictionarySense
    /// Its row in the entry's outline, counted from 1, for scroll IDs.
    let senseNumber: Int
    /// What is drawn beside it: the lexicon's label, or a number.
    var mark: String? = nil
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

    // Shared state for cross-segment navigation
    var baseOffset: Int = 0
    var sharedSheetState: Binding<LexiconSheetState?>? = nil
    var sharedAllItems: Binding<[LexiconTappableItem]>? = nil

    // Scroll-to-match support: which field (if any) should report its match offset
    var reportMatchForField: String? = nil  // "gloss", "definition", "usage", "derivation", or "translationUsage-{version}"
    var scrollCoordinateSpace: String = "lexiconScroll"

    // Sense index (0-based) for scroll ID generation
    private var senseIndex: Int { senseNumber - 1 }

    // Scaled fonts
    private var bodyFont: Font { .system(size: baseFontSize, design: LampToolText.current.design) }  // definition text (+5%)
    private var calloutFont: Font { .system(size: baseFontSize * 0.987, design: LampToolText.current.design) }  // (+5%)
    private var subheadlineFont: Font { .system(size: baseFontSize * 0.924, design: LampToolText.current.design) }  // (+5%)
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }  // (+5%)
    private var caption2Font: Font { .system(size: baseFontSize * 0.735, design: LampToolText.current.design) }  // (+5%)

    // Items in the text drawn first, counted as it is drawn, so the
    // derivation's are numbered after them.
    private var definitionItemCount: Int {
        countPopoverItemsInField(sense.leadText, references: sense.references)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // The sense's mark, its label or number; an unmarked
                // sense keeps the column, so its text lines up with its
                // siblings'.
                Text(mark ?? "")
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

                    // Gloss only (short definitions are subsets of full definition)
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
                        .id("\(entryId)-sense-\(senseIndex)-gloss")
                    }

                    // A short definition where it's all the sense says, as
                    // an outline's point often is ("b. a saying").
                    if sense.definition == nil, let short = sense.leadText {
                        DictionaryDefinitionView(
                            field: short,
                            font: bodyFont,
                            fontSize: baseFontSize,
                            translationId: translationId,
                            onSearchStrongs: onSearchStrongs,
                            onNavigateToVerse: onNavigateToVerse,
                            references: sense.references,
                            isCurrentPage: isCurrentPage,
                            baseOffset: baseOffset,
                            sharedSheetState: sharedSheetState,
                            sharedAllItems: sharedAllItems,
                            searchTerms: searchTerms,
                            shouldReportMatchOffset: reportMatchForField == "shortDefinition",
                            scrollCoordinateSpace: scrollCoordinateSpace,
                            sourceLexicon: sourceLexicon
                        )
                        .id("\(entryId)-sense-\(senseIndex)-shortDefinition")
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
                            baseOffset: baseOffset,
                            sharedSheetState: sharedSheetState,
                            sharedAllItems: sharedAllItems,
                            searchTerms: searchTerms,
                            shouldReportMatchOffset: reportMatchForField == "definition",
                            scrollCoordinateSpace: scrollCoordinateSpace,
                            sourceLexicon: sourceLexicon
                        )
                        .id("\(entryId)-sense-\(senseIndex)-definition")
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
                                baseOffset: baseOffset + definitionItemCount,
                                sharedSheetState: sharedSheetState,
                                sharedAllItems: sharedAllItems,
                                searchTerms: searchTerms,
                                shouldReportMatchOffset: reportMatchForField == "derivation",
                                scrollCoordinateSpace: scrollCoordinateSpace,
                                sourceLexicon: sourceLexicon
                            )
                        }
                        .id("\(entryId)-sense-\(senseIndex)-derivation")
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
                            .id("\(entryId)-sense-\(senseIndex)-translationUsage-\(usage.version)")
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
    /// Returns all available lexicon entries for a Strong's number: those of
    /// every lexicon the bundle carries in its language, then the user's.
    static func allEntries(for num: String) -> [LexiconEntry] {
        var entries: [LexiconEntry] = []
        let bundledDb = BundledModuleDatabase.shared
        let language = BundledModuleDatabase.Lexicon.language(ofStrongs: num)

        // A lexicon keyed by Strong's has the number's own entry; one keyed
        // otherwise, as BDB, the entries the bundle's mappings lead to.
        var mappedKeys: [String]?
        for lexicon in bundledDb.lexicons() where lexicon.language == language {
            if lexicon.isKeyedByStrongs {
                if lexicon.answers(num),
                   let entry = try? bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, key: num) {
                    entries.append(bundledEntry(entry, in: lexicon, strongsId: num))
                }
                continue
            }
            if mappedKeys == nil {
                mappedKeys = (try? bundledDb.getLexiconMappings(sourceKey: num)) ?? []
            }
            for key in mappedKeys ?? [] where lexicon.answers(key) {
                if let entry = try? bundledDb.getDictionaryEntry(moduleId: lexicon.moduleId, key: key) {
                    entries.append(bundledEntry(entry, in: lexicon, strongsId: num, mappedKey: key))
                }
            }
        }

        // Also check user dictionaries from SQLite
        entries.append(contentsOf: userDictionaryEntries(for: num))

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
        let firstSense = entry.senses.first
        return LexiconEntry(
            id: "\(mappedKey ?? strongsId)-\(lexicon.lexiconKey)",
            strongsId: strongsId,
            lemma: entry.lemma,
            xlit: entry.transliteration,
            pron: entry.pronunciation,
            def: firstSense?.definition?.plainText ?? firstSense?.shortDefinition?.plainText,
            kjv: firstSense?.usage,
            deriv: firstSense?.derivation?.plainText,
            lexiconKey: lexicon.lexiconKey,
            lexiconName: lexicon.shortName,
            pos: firstSense?.partOfSpeech,
            gloss: firstSense?.gloss,
            sensesJson: entry.sensesJson,
            bdbId: mappedKey
        )
    }

    /// The Greek order every install was given before TBESG was bundled. It is
    /// all a user who never reordered still has, so it is a default and not a
    /// choice, and it reads as today's.
    static let earlierDefaultGreekOrder = "strongs,dodson"

    /// The Greek lexicons a user who has chosen none is given, as core names
    /// them for both apps: Strong's, which reads without Greek, then TBESG.
    /// Dodson and the rest follow.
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
    private static func userDictionaryEntries(for num: String) -> [LexiconEntry] {
        var entries: [LexiconEntry] = []
        let database = ModuleDatabase.shared

        do {
            // Get all dictionary modules
            let modules = try database.getAllModules(type: .dictionary)

            for module in modules where DictionaryKeyRule.answers(num, keyType: module.keyType) {
                // Look up entry by key (Strong's number)
                if let dictEntry = try database.getDictionaryEntry(moduleId: module.id, key: num) {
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
            }
        } catch {
            print("Failed to look up user dictionary entries: \(error)")
        }

        return entries
    }

    /// Returns entries sorted by user's preferred order
    static func sortedEntries(for num: String, orderString: String) -> [LexiconEntry] {
        LampModuleSelection.ordered(
            allEntries(for: num).sorted { $0.lexiconKey < $1.lexiconKey },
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

    /// Look up a user dictionary entry by its lexicon ID (e.g., "CWSD_G1234" or entry ID)
    static func lookupUserDictionary(_ lexiconId: String, in source: String? = nil) -> LexiconEntry? {
        let db = ModuleDatabase.shared
        let userModules = (try? db.getAllModules(type: .dictionary)) ?? []
        let bundledDb = BundledModuleDatabase.shared
        let bundled = bundledDb.lexicons()

        // An installed dictionary's entry, named "user-" and its module, as
        // the Strong's sheet names it, so a link followed from it is looked
        // up in it and not in a bundled lexicon of the same name.
        func installed(_ entry: DictionaryEntry) -> LexiconEntry {
            LexiconEntry(
                id: entry.id,
                strongsId: entry.key,
                lemma: entry.lemma,
                xlit: entry.transliteration,
                def: entry.definition,
                lexiconKey: "user-\(entry.moduleId)",
                lexiconName: userModules.first { $0.id == entry.moduleId }?.name ?? entry.moduleId,
                sensesJson: entry.sensesJson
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
        let ordered = order.compactMap { id in userModules.first { $0.id == id } }
        if let source {
            if let sourceLexicon = bundled.first(where: { $0.lexiconKey == source }), sourceLexicon.answers(lexiconId),
               let entry = try? bundledDb.getDictionaryEntry(moduleId: sourceLexicon.moduleId, matchingKey: lexiconId) {
                return bundledReference(entry, in: sourceLexicon)
            }
            if let module = userModules.first(where: { $0.id == installedModuleID(namedBy: source) }),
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
        return moduleIds.filter { $0 == named } + moduleIds.filter { $0 != named }
    }

    /// The installed module a lexicon key names: "user-" and its ID, or, as
    /// an older entry named it, its ID alone.
    static func installedModuleID(namedBy source: String) -> String {
        source.hasPrefix("user-") ? String(source.dropFirst("user-".count)) : source
    }

    /// A bundled lexicon's entry reached by its key: one keyed by Strong's
    /// under its number, one keyed otherwise, as BDB, under the Strong's
    /// number its mappings lead back to.
    private static func bundledReference(_ entry: DictionaryEntry, in lexicon: BundledModuleDatabase.Lexicon) -> LexiconEntry {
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
    let totalPopoverCount: Int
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
    @State private var allItems: [LexiconTappableItem] = []

    // Scroll-to-match state (only used when searchTerms is not empty)
    @State private var hasScrolledToMatch: Bool = false
    @State private var preciseMatchOffset: CGFloat? = nil
    @State private var scrollViewRef: UIScrollView? = nil

    // Named coordinate space for scroll-to-match
    private let scrollCoordinateSpaceName = "lexiconScroll"

    // Whether we need scroll-to-match functionality (only from search view)
    private var needsScrollToMatch: Bool { !searchTerms.isEmpty }

    // Scaled fonts
    private var captionFont: Font { .system(size: baseFontSize * 0.798, design: LampToolText.current.design) }  // (+5%)

    /// Find the first entry/sense/field that contains a search term match
    /// Returns (entryId, senseIndex, fieldName) where senseIndex is nil for entry-level match
    private var firstMatchLocation: (entryId: String, senseIndex: Int?, field: String?)? {
        guard !searchTerms.isEmpty else { return nil }
        for data in parsedEntries {
            let hasSenses = !data.senses.isEmpty

            // Check entry-level fields first (only for single-sense entries where these are rendered)
            if !hasSenses {
                // Check gloss (shown if no def)
                if data.entry.def == nil, let gloss = data.entry.gloss, !gloss.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, gloss) {
                        return (data.id, nil, "entry-gloss")
                    }
                }
                // Check definition
                if let def = data.entry.def, !def.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, def) {
                        return (data.id, nil, "entry-def")
                    }
                }
                // Check KJV usage
                if let kjv = data.entry.kjv, !kjv.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, kjv) {
                        return (data.id, nil, "entry-kjv")
                    }
                }
                // Check derivation
                if let deriv = data.entry.deriv, !deriv.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, deriv) {
                        return (data.id, nil, "entry-deriv")
                    }
                }
            }

            // Check senses - check each field individually to know where to scroll
            for (index, sense) in data.senses.enumerated() {
                // Check gloss first
                if let gloss = sense.gloss, !gloss.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, gloss) {
                        return (data.id, index, "gloss")
                    }
                }
                // Check a short definition drawn in a definition's place
                if sense.definition == nil, let short = sense.shortDefinitionText, !short.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, short) {
                        return (data.id, index, "shortDefinition")
                    }
                }
                // Check definition
                if let def = sense.definitionText, !def.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, def) {
                        return (data.id, index, "definition")
                    }
                }
                // Check usage
                if let usage = sense.usage, !usage.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, usage) {
                        return (data.id, index, "usage")
                    }
                }
                // Check derivation
                if let deriv = sense.derivationText, !deriv.isEmpty {
                    if LexiconSearchMarks.matches(searchTerms, deriv) {
                        return (data.id, index, "derivation")
                    }
                }
                // Check translation usages
                if let usages = sense.translationUsages {
                    for usage in usages {
                        let usageText = usage.translations.map { $0.word }.joined(separator: " ")
                        if LexiconSearchMarks.matches(searchTerms, usageText) {
                            return (data.id, index, "translationUsage-\(usage.version)")
                        }
                    }
                }
            }
        }
        return nil
    }

    /// Computed scroll target ID based on first match location
    private var scrollTargetId: String? {
        guard let location = firstMatchLocation else { return nil }
        if let senseIndex = location.senseIndex {
            if let field = location.field {
                return "\(location.entryId)-sense-\(senseIndex)-\(field)"
            }
            return "\(location.entryId)-sense-\(senseIndex)"
        }
        // Entry-level field (e.g., "entry-def", "entry-gloss")
        if let field = location.field {
            return "\(location.entryId)-\(field)"
        }
        return location.entryId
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
            // opens at the word's pick instead, where there is one. To the
            // entry first, which a lazy stack may not have built, then to its
            // sense once it is.
            .task(id: subMeaningTarget) {
                guard let target = subMeaningTarget else { return }
                proxy.scrollTo(target.entryID, anchor: .top)
                guard let sense = target.senseAnchor else { return }
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                proxy.scrollTo(sense, anchor: .top)
            }
        }
        .sheet(item: $sheetState) { state in
            sheetContent(state: state)
                .presentationDetents([.fraction(0.4), .medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        }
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
            }
            .coordinateSpace(name: scrollCoordinateSpaceName)
            .onPreferenceChange(FirstMatchOffsetPreferenceKey.self) { offset in
                if let offset = offset, preciseMatchOffset == nil {
                    preciseMatchOffset = offset
                }
            }
            .onAppear {
                if !hasScrolledToMatch {
                    hasScrolledToMatch = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        if let offset = preciseMatchOffset, let scrollView = scrollViewRef {
                            let visibleTop = scrollView.contentOffset.y + 120
                            let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
                            let isAlreadyVisible = offset >= visibleTop && offset <= visibleBottom - 50

                            if !isAlreadyVisible {
                                let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                                let targetY = min(max(0, offset - 120), maxScrollY)
                                scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
                            }
                        } else if let targetId = scrollTargetId {
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo(targetId, anchor: .top)
                            }
                        }
                    }
                }
            }
            .onChange(of: preciseMatchOffset) { _, newOffset in
                if hasScrolledToMatch, let offset = newOffset, let scrollView = scrollViewRef {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        let visibleTop = scrollView.contentOffset.y + 120
                        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
                        let isAlreadyVisible = offset >= visibleTop && offset <= visibleBottom - 50

                        if !isAlreadyVisible {
                            let maxScrollY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                            let targetY = min(max(0, offset - 120), maxScrollY)
                            scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
                        }
                    }
                }
            }
        }
        .sheet(item: $sheetState) { state in
            sheetContent(state: state)
                .presentationDetents([.fraction(0.4), .medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        }
    }

    // Shared content for both scroll view variants (only rendered when page is settled)
    private var lexiconContent: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            // Only compute match location when needed (has search terms)
            let matchLocation = needsScrollToMatch ? firstMatchLocation : nil

            ForEach(parsedEntries) { data in
                let isMatchEntry = matchLocation?.entryId == data.id
                let matchSenseIndex = isMatchEntry ? matchLocation?.senseIndex : nil
                let matchFieldName = isMatchEntry ? matchLocation?.field : nil

                LexiconEntryView(
                    entry: data.entry,
                    senses: data.senses,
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
                    sharedAllItems: $allItems,
                    reportMatchForSense: matchSenseIndex,
                    reportMatchForField: matchFieldName,
                    scrollCoordinateSpace: scrollCoordinateSpaceName
                )
                .id(data.id)

                if data.id != parsedEntries.last?.id {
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
        let book = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000
        let bookName = (try? BundledModuleDatabase.shared.getBook(id: book))?.name ?? "Book \(book)"
        return "\(bookName) \(chapter):\(verse)"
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
    @Published var cachedParsedData: [String: [ParsedLexiconEntryData]] = [:]
    @Published var cachedTotalCounts: [String: Int] = [:]
    @Published var isLoading: Bool = true
    @Published var strongsHitCounts: [String: Int] = [:]  // Hit counts per Strong's number
    /// Where each lexicon's page opens, by the word's lettered numbers.
    @Published var subMeaningTargets: [String: LexiconSubMeaningPick.Target] = [:]
    private var loadGeneration = 0

    func load(
        strongs: [String],
        restrictToLexicon: String?,
        hebrewLexiconOrder: String,
        greekLexiconOrder: String,
        hiddenHebrewLexicons: String = "",
        hiddenGreekLexicons: String = "",
        translationId: String? = nil,  // For counting hits (GRDB translation ID)
        subKeys: [String] = []  // The word's lettered numbers, which say where each page opens
    ) {
        loadGeneration &+= 1
        let generation = loadGeneration

        // Step 1 and 2, off the main thread: the lookups (every lexicon's
        // entry for every number, and each user dictionary's) and the parse of
        // their senses. On the main thread they held up the sheet as it opened.
        lexiconParsingQueue.async { [weak self] in
            let entriesByNumber = Dictionary(
                strongs.map { ($0, LexiconLookup.allEntries(for: $0)) },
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

            var parsedDataByLexicon: [String: [ParsedLexiconEntryData]] = [:]
            var totalCountsByLexicon: [String: Int] = [:]
            var targetsByLexicon: [String: LexiconSubMeaningPick.Target] = [:]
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
                    let senses = parseSensesForEntry(entry)
                    let hasSenses = !senses.isEmpty
                    parsedData.append(ParsedLexiconEntryData(
                        entry: entry,
                        senses: senses,
                        offset: runningOffset
                    ))
                    runningOffset += countPopoverItemsInEntryThreadSafe(entry, hasSenses: hasSenses, senses: senses)
                }
                parsedDataByLexicon[lexiconKey] = parsedData
                totalCountsByLexicon[lexiconKey] = runningOffset
                targetsByLexicon[lexiconKey] = LexiconSubMeaningPick.target(
                    subKeys: subKeys, entries: parsedData, letteredTargets: letteredTargets
                )
            }

            // Step 3: Update state on main thread, unless a later load began
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.cachedLexicons = lexicons
                self.cachedParsedData = parsedDataByLexicon
                self.cachedTotalCounts = totalCountsByLexicon
                self.subMeaningTargets = targetsByLexicon
                self.isLoading = false

                // Step 4: Load hit counts asynchronously (after UI update)
                if let translationId = translationId {
                    self.loadHitCounts(for: strongs, translationId: translationId)
                }
            }
        }
    }

    /// Loads Strong's hit counts using GRDB
    /// Called after initial UI update so loading state shows first
    /// Off the main thread, a verse's keys counted one after another: each
    /// count reads every verse that may tag its key.
    private func loadHitCounts(for strongs: [String], translationId: String) {
        lexiconParsingQueue.async { [weak self] in
            var counts: [String: Int] = [:]
            for strongsNum in strongs {
                counts[strongsNum] = (try? TranslationDatabase.shared.countStrongsOccurrences(
                    translationId: translationId,
                    strongsNum: strongsNum
                )) ?? 0
            }
            DispatchQueue.main.async { [weak self] in
                self?.strongsHitCounts = counts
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
            return [restricted]
        }

        let isHebrew = strongs.first?.hasPrefix("H") ?? false
        let hiddenString = isHebrew ? hiddenHebrewLexicons : hiddenGreekLexicons
        let hiddenKeys = parseHiddenLexiconKeys(hiddenString)

        var lexicons: Set<String> = []
        for num in strongs {
            for entry in entriesByNumber[num] ?? [] {
                // Skip hidden lexicons
                if !hiddenKeys.contains(entry.lexiconKey) {
                    lexicons.insert(entry.lexiconKey)
                }
            }
        }

        let orderString = isHebrew ? hebrewLexiconOrder : greekLexiconOrder
        return LampModuleSelection.ordered(
            lexicons.sorted(), preferredIDs: LexiconLookup.preferredKeys(in: orderString),
            id: { $0 }
        )
    }

    private nonisolated static func computeEntries(
        for lexiconKey: String,
        strongs: [String],
        entriesByNumber: [String: [LexiconEntry]]
    ) -> [LexiconEntry] {
        var result: [LexiconEntry] = []
        var seenIds = Set<String>()
        // A lexicon reached through a mapping, as BDB, may have several
        // entries for one number; the rest have one.
        for num in strongs {
            for entry in entriesByNumber[num] ?? [] where entry.lexiconKey == lexiconKey {
                if seenIds.insert(entry.id).inserted {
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
    let word: String
    let strongs: [String]
    let morphology: String?
    /// The word's English in this verse, where the text gives it.
    var gloss: String? = nil
    /// The word's lettered numbers (H1254A): where each page opens.
    var subKeys: [String] = []
    let translationId: String  // GRDB translation ID
    var onNavigateToVerse: ((Int) -> Void)? = nil
    /// The translation the reader `onNavigateToVerse` moves shows, where the
    /// host knows it differs from `translationId`: a verse from the
    /// analysis is mapped into it.
    var readerTranslationId: String? = nil
    var restrictToLexicon: String? = nil  // If set, only show this specific lexicon (no pagination)
    var searchQuery: String? = nil  // If set, highlight search terms and scroll to first match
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

    private var userSettings: UserSettings {
        UserDatabase.shared.getSettings()
    }

    private var greekLexiconOrder: String { userSettings.greekLexiconOrder }
    private var hebrewLexiconOrder: String { userSettings.hebrewLexiconOrder }
    private var hiddenGreekLexicons: String { userSettings.hiddenGreekLexicons }
    private var hiddenHebrewLexicons: String { userSettings.hiddenHebrewLexicons }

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
        dismiss()
        onNavigateToVerse?(verseId)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if loader.isLoading {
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
                                parsedEntries: loader.cachedParsedData[lexiconKey] ?? [],
                                totalPopoverCount: loader.cachedTotalCounts[lexiconKey] ?? 0,
                                morphology: morphology,
                                gloss: gloss,
                                subMeaningTarget: loader.subMeaningTargets[lexiconKey],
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
                    // Single lexicon - no pagination needed
                    if let lexiconKey = loader.cachedLexicons.first {
                        LexiconPageView(
                            parsedEntries: loader.cachedParsedData[lexiconKey] ?? [],
                            totalPopoverCount: loader.cachedTotalCounts[lexiconKey] ?? 0,
                            morphology: morphology,
                            gloss: gloss,
                            subMeaningTarget: loader.subMeaningTargets[lexiconKey],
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
            .navigationTitle(word)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .onAppear {
                loader.load(
                    strongs: strongs,
                    restrictToLexicon: restrictToLexicon,
                    hebrewLexiconOrder: hebrewLexiconOrder,
                    greekLexiconOrder: greekLexiconOrder,
                    hiddenHebrewLexicons: hiddenHebrewLexicons,
                    hiddenGreekLexicons: hiddenGreekLexicons,
                    translationId: translationId,
                    subKeys: subKeys
                )
            }
            .sheet(item: $searchItem) { item in
                LexiconSearchSheet(
                    strongsNum: item.strongsNum,
                    translationId: translationId,
                    fontSize: Int(LampToolText.current.size),
                    onNavigateToVerse: handleNavigateToVerse,
                    readerTranslationId: readerTranslationId
                )
            }
            .sheet(item: $analysisItem) { item in
                StrongsAnalysisSheet(
                    key: item.key,
                    translationId: translationId,
                    reader: onNavigateToVerse == nil ? nil : ReaderDestination(
                        translationID: readerTranslationId ?? translationId, open: handleNavigateToVerse
                    )
                )
            }
        }
    }
}

// MARK: - Lexicon Popover Content (simplified, single lexicon)

struct LexiconPopoverContent: View {
    let word: String
    let strongs: [String]
    let morphology: String?

    private var userSettings: UserSettings {
        UserDatabase.shared.getSettings()
    }

    private var greekLexiconOrder: String { userSettings.greekLexiconOrder }
    private var hebrewLexiconOrder: String { userSettings.hebrewLexiconOrder }
    private var hiddenGreekLexicons: String { userSettings.hiddenGreekLexicons }
    private var hiddenHebrewLexicons: String { userSettings.hiddenHebrewLexicons }

    /// Base font size at 90% of user's reader font size
    private var scaledBaseFontSize: CGFloat {
        CGFloat(userSettings.readerFontSize) * 0.92
    }

    // Scaled fonts
    private var headlineFont: Font { .system(size: scaledBaseFontSize * 1.1, design: LampToolText.current.design) }
    private var captionFont: Font { .system(size: scaledBaseFontSize * 0.76, design: LampToolText.current.design) }

    // Parse senses from JSON based on entry type
    private func parseSenses(for entry: LexiconEntry) -> [DictionarySense] {
        return parseSensesForEntry(entry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text(word)
                    .font(headlineFont)
                Spacer()
                Text(strongs.joined(separator: ", "))
                    .font(captionFont)
                    .foregroundStyle(.secondary)
            }
            .padding()

            Divider()

            // Entries (preferred lexicon only for popover)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(strongs, id: \.self) { num in
                        let isHebrew = num.hasPrefix("H")
                        let orderString = isHebrew ? hebrewLexiconOrder : greekLexiconOrder
                        let hiddenString = isHebrew ? hiddenHebrewLexicons : hiddenGreekLexicons
                        let entries = visibleLexiconEntries(for: num, orderString: orderString, hiddenString: hiddenString)
                        if let entry = entries.first {
                            LexiconEntryView(
                                entry: entry,
                                senses: parseSenses(for: entry),
                                baseFontSize: scaledBaseFontSize
                            )

                            if num != strongs.last {
                                Divider()
                            }
                        } else {
                            Text("Entry not found: \(num)")
                                .font(captionFont)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Morphology section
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
                .padding()
            }
        }
        .frame(minWidth: 280, maxWidth: 350)
        .frame(maxHeight: 400)
        .presentationCompactAdaptation(.popover)
    }
}

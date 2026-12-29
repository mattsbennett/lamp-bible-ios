//
//  ReaderView.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2023-12-29.
//

// A verse preview shows no text when its passage can’t be read, as in SearchView.

import Foundation
import SwiftUI
import NaturalLanguage
import UIKit
import GRDB
import LampCore
import LampModuleKit
import CoreText

// MARK: - Custom Layout Manager for Compact Backgrounds

/// Custom NSLayoutManager that draws background colors with reduced height
/// and rounded corners to match text height rather than full line height
class CompactBackgroundLayoutManager: NSLayoutManager {

    /// Space to leave clear between consecutive highlight bands.
    var lineSpacingTrim: CGFloat = 0

    /// How much of the trim comes off the top rather than the bottom: the
    /// font's own line height carries a little room above the capitals, so a
    /// highlight sits best a touch below the line's top.
    var trimTopFraction: CGFloat = 1.0 / 3.0

    /// Corner radius for highlight backgrounds (0 = square corners)
    var cornerRadius: CGFloat = 4

    /// Where the container is being drawn, for mapping the background rects
    /// back into container coordinates.
    private var drawingOrigin: CGPoint = .zero

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        drawingOrigin = origin
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    /// TextKit can coalesce several full-width lines into one background rect.
    func bandRects(for rect: CGRect, characterRange charRange: NSRange) -> [CGRect] {
        guard let container = textContainers.first, let storage = textStorage else { return [] }
        let origin = drawingOrigin
        let local = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let marked = glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let covered = NSIntersectionRange(glyphRange(forBoundingRect: local, in: container), marked)
        guard covered.length > 0 else { return [] }

        let text = storage.string as NSString
        var bands: [CGRect] = []
        enumerateLineFragments(forGlyphRange: covered) { [self] fragment, used, _, line, _ in
            guard used.maxY > local.minY, used.minY < local.maxY else { return }
            let glyphs = NSIntersectionRange(line, marked)
            let range = NSIntersectionRange(charRange, characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            guard let chars = inkedRange(in: range, text: text) else { return }

            let inked = glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
            let ink = boundingRect(forGlyphRange: inked, in: container)
            let left = max(local.minX, ink.minX - 2)
            let right = min(local.maxX, ink.maxX + 2)
            guard right > left else { return }

            // A raised marker can enlarge the fragment or be its first glyph.
            // Reconstruct the ordinary line at the body baseline before trimming.
            var body: (font: UIFont, index: Int)?
            storage.enumerateAttributes(in: chars) { attributes, range, _ in
                guard (attributes[.baselineOffset] as? NSNumber)?.doubleValue ?? 0 == 0,
                      let font = attributes[.font] as? UIFont else { return }
                if let current = body?.font,
                   (font.lineHeight, font.ascender) <= (current.lineHeight, current.ascender) { return }
                body = (font, range.location)
            }
            var band = CGRect(x: left, y: fragment.minY, width: right - left, height: fragment.height)
            if let (font, character) = body {
                let glyph = glyphIndexForCharacter(at: character)
                let baseline = fragment.minY + location(forGlyphAt: glyph).y
                let style = storage.attribute(.paragraphStyle, at: chars.location, effectiveRange: nil) as? NSParagraphStyle
                band.origin.y = baseline - font.ascender
                band.size.height = font.lineHeight + (style?.lineSpacing ?? 0)
            }
            if lineSpacingTrim > 0 && band.height > lineSpacingTrim {
                band.origin.y += lineSpacingTrim * trimTopFraction
                band.size.height -= lineSpacingTrim
            }
            bands.append(band.offsetBy(dx: origin.x, dy: origin.y))
        }
        return bands
    }

    private static let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted

    /// Leave poetry indents and spaces at a line wrap unpainted.
    private func inkedRange(in range: NSRange, text: NSString) -> NSRange? {
        guard range.length > 0 else { return nil }
        let first = text.rangeOfCharacter(from: Self.nonWhitespace, options: [], range: range)
        guard first.location != NSNotFound else { return nil }
        let last = text.rangeOfCharacter(from: Self.nonWhitespace, options: .backwards, range: range)
        return NSUnionRange(first, last)
    }

    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<CGRect>, count rectCount: Int, forCharacterRange charRange: NSRange, color: UIColor) {
        guard let context = UIGraphicsGetCurrentContext() else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        context.saveGState()
        context.setFillColor(color.cgColor)

        for i in 0..<rectCount {
            for band in bandRects(for: rectArray[i], characterRange: charRange) {
                let path = UIBezierPath(roundedRect: band, cornerRadius: min(cornerRadius, band.height / 2))
                context.addPath(path.cgPath)
            }
        }

        context.fillPath()
        context.restoreGState()
    }
}

// MARK: - Custom Text View with Compact Selection

/// Custom UITextView that adjusts selection highlight height to match text (excluding line spacing).
/// The trim is computed dynamically per-rect from the paragraph style's lineSpacing so that
/// body text (which has lineSpacing) gets trimmed while headings (which don't) keep full height.
class CompactSelectionTextView: UITextView {
    #if DEBUG && targetEnvironment(simulator)
    override func didMoveToWindow() {
        super.didMoveToWindow()
        StudyUITestLibrary.current?.exposeWords(in: self)
    }
    #endif


    /// Copies the words without the footnote and cross-reference markers
    /// drawn among them; a selection holding none copies as UIKit does.
    override func copy(_ sender: Any?) {
        let range = selectedRange
        guard range.length > 0, ReaderVerseBody.containsMarker(attributedText, range: range) else {
            super.copy(sender)
            return
        }
        ReaderVerseBody.copyWords(of: attributedText, range: range, to: .general)
    }

    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        let originalRects = super.selectionRects(for: range)
        let renderedRects = originalRects.map(\.rect).filter { !$0.isNull && !$0.isEmpty }
        let spansMultipleLines = Set(renderedRects.map { Int($0.midY.rounded()) }).count > 1

        // UIKit's full-height rects look more consistent for multi-line selections,
        // especially when the first or last line is only partially selected.
        guard !spansMultipleLines else { return originalRects }

        return originalRects.map { original in
            // Find character at this rect's position to read the paragraph style's lineSpacing
            let adjustedPoint = CGPoint(
                x: original.rect.midX - textContainerInset.left,
                y: original.rect.midY - textContainerInset.top
            )
            var fraction: CGFloat = 0
            let charIndex = layoutManager.characterIndex(
                for: adjustedPoint,
                in: textContainer,
                fractionOfDistanceBetweenInsertionPoints: &fraction
            )

            var trim: CGFloat = 0
            if charIndex < textStorage.length,
               let style = textStorage.attribute(.paragraphStyle, at: charIndex, effectiveRange: nil) as? NSParagraphStyle {
                trim = style.lineSpacing
            }

            guard trim > 0 else { return original }
            return CompactSelectionRect(original: original, heightTrim: trim)
        }
    }
}

/// Custom UITextSelectionRect that reduces height to exclude line spacing
private class CompactSelectionRect: UITextSelectionRect {
    private let original: UITextSelectionRect
    private let heightTrim: CGFloat

    init(original: UITextSelectionRect, heightTrim: CGFloat) {
        self.original = original
        self.heightTrim = heightTrim
        super.init()
    }

    override var rect: CGRect {
        var r = original.rect
        if r.height > heightTrim {
            r.origin.y += heightTrim / 3  // Shift down to center
            r.size.height -= heightTrim
        }
        return r
    }

    override var writingDirection: NSWritingDirection { original.writingDirection }
    override var containsStart: Bool { original.containsStart }
    override var containsEnd: Bool { original.containsEnd }
    override var isVertical: Bool { original.isVertical }
}

// MARK: - Chapter Navigation Button

enum ChapterNavigationDirection {
    case previous
    case next
}

/// Minimal arrow button for navigating between chapters with circular progress indicator
struct ChapterNavigationButton: View {
    let direction: ChapterNavigationDirection
    let progress: CGFloat  // 0 = no pull, 1 = threshold reached, can exceed 1
    /// Destination shown when the threshold is reached — a chapter ("Genesis 49")
    /// or, in plan mode, a reading ("Genesis 1-2")
    let label: String?
    let action: () -> Void

    private let circleSize: CGFloat = 30

    private var iconName: String {
        switch direction {
        case .previous:
            return "arrow.up"
        case .next:
            return "arrow.down"
        }
    }

    // Clamp progress to 0...1 for visual calculations
    private var clampedProgress: CGFloat {
        min(1.0, max(0, progress))
    }

    // Whether threshold has been reached
    private var isThresholdReached: Bool {
        progress >= 1.0
    }

    // Stroke color
    private var strokeColor: Color {
        Color.secondary.opacity(0.4 + clampedProgress * 0.3)
    }

    // Fill color when threshold reached
    private var fillColor: Color {
        Color.secondary
    }

    // Arrow color - inverts when threshold reached
    private var arrowColor: Color {
        if isThresholdReached {
            return LampTheme.readerBackground
        } else {
            return Color.secondary.opacity(0.4 + clampedProgress * 0.3)
        }
    }

    /// The arrow alone at rest, as the pull draws it, and the destination
    /// named once the pull reaches it. A resting "⌃ 2 Chronicles 35" gave
    /// way to the arrow as the pull began and came back at its end, which
    /// read as the control changing its mind.
    var body: some View {
        Button(action: action) {
            pullIndicator
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .accessibilityLabel(label.map { direction == .previous ? "Previous: \($0)" : "Next: \($0)" } ?? (direction == .previous ? "Previous" : "Next"))
    }

    private var pullIndicator: some View {
            ZStack {
                if isThresholdReached {
                    // Filled circle when threshold reached
                    Circle()
                        .fill(fillColor)
                        .frame(width: circleSize, height: circleSize)
                } else {
                    // Progress stroke - draws clockwise from top
                    Circle()
                        .trim(from: 0, to: clampedProgress)
                        .stroke(strokeColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .frame(width: circleSize, height: circleSize)
                        .rotationEffect(.degrees(-90))  // Start from top (12 o'clock)
                }

                // Arrow icon
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(arrowColor)
            }
            .overlay {
                // Chapter label as overlay so it doesn't affect layout
                if isThresholdReached, let label {
                    Text(label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                        .fixedSize()
                        .offset(y: direction == .previous ? -30 : 30)
                }
            }
            .animation(.easeOut(duration: 0.15), value: isThresholdReached)
    }
}

/// How far past each end of the reading the reader is pulling, 0 at rest and
/// 1 at the point a release goes on. Kept out of the reader's own state: it
/// changes every frame of a pull, and of a flick's bounce off the top, and
/// each change of the reader's state rebuilt and laid out the whole reading,
/// which stuttered the end of an upward flick on the phone.
@Observable
final class ReaderPullProgress {
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    func reset() {
        if top != 0 { top = 0 }
        if bottom != 0 { bottom = 0 }
    }
}

/// A pull arrow that reads the pull itself, so only it redraws as the pull goes.
struct PulledNavigationButton: View {
    let direction: ChapterNavigationDirection
    let pull: ReaderPullProgress
    let label: String?
    let action: () -> Void
    /// Unseen at rest: a sticky copy, or the plan's stepper, stands in for it.
    var hiddenAtRest = false
    /// Unseen during a pull too, while the copy held at the screen's bottom
    /// draws the pull.
    var hiddenWhilePulled = false

    var body: some View {
        let progress = direction == .previous ? pull.top : pull.bottom
        ChapterNavigationButton(direction: direction, progress: progress, label: label, action: action)
            .opacity(hiddenAtRest || (hiddenWhilePulled && progress > 0) ? 0 : 1)
    }
}

/// The next arrow held at the bottom of the screen while the reader pulls past
/// the end, and nothing otherwise.
private struct BottomPullOverlay: View {
    let pull: ReaderPullProgress
    let label: String?
    let action: () -> Void

    var body: some View {
        if pull.bottom > 0 {
            VStack {
                Spacer()
                ChapterNavigationButton(direction: .next, progress: pull.bottom, label: label, action: action)
                    .background(LampTheme.readerBackground)
            }
        }
    }
}

// MARK: - Bottom Button Position Tracking

/// PreferenceKey to track the bottom button's vertical position
struct BottomButtonMinYKey: PreferenceKey {
    static var defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

// MARK: - Verse Position Tracker

class VersePositionTracker: ObservableObject {
    // Use non-published property to avoid "Publishing changes from within view updates" warning
    // while still allowing synchronous access
    private var _positions: [Int: CGFloat] = [:]
    private let lock = NSLock()
    /// The text the positions are measured in.
    weak var textView: UIView?

    var positions: [Int: CGFloat] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _positions
        }
        set {
            lock.lock()
            _positions = newValue
            lock.unlock()
        }
    }

    func verseAtOffset(_ offset: CGFloat, verses: [TranslationVerse]) -> Int? {
        let currentPositions = positions
        guard !currentPositions.isEmpty else { return nil }

        var result: Int? = nil
        // Iterate through verses in order to find the one at this offset
        for verse in verses {
            if let yPos = currentPositions[verse.ref] {
                if yPos <= offset + 50 {
                    result = verse.ref
                } else {
                    break
                }
            }
        }
        return result
    }
}

// MARK: - Chapter Text View

struct ChapterTextView: UIViewRepresentable {
    let verses: [TranslationVerse]
    let headings: [TranslationHeading]
    let fontSize: CGFloat
    /// Serif (the default, as the Mac reader's) or sans.
    var typeface: LampProseTypeface = .serif
    /// The space between lines the reader has chosen, in points.
    var lineSpacingChoice: CGFloat? = nil
    let bookName: String
    /// Whose names a later chapter's heading gives its book by.
    var translationId: String? = nil
    let chapter: Int
    let showBookTitle: Bool
    let showStrongsHints: Bool
    let highlightsByVerse: [Int: [HighlightEntry]]  // Highlights keyed by verse ref
    /// The reader's, which new marks and changed ones go through.
    var highlightManager: HighlightManager? = nil
    let onAddNote: (TranslationVerse) -> Void
    let onShowStrongs: (PhoneWordLookup) -> Void
    var onSearchText: ((String) -> Void)?
    /// Names a colour and style as a theme of the set given.
    var onEditTheme: ((_ setId: String, HighlightColor, HighlightStyle) -> Void)? = nil
    @Binding var scrollToVerseId: Int?
    let positionTracker: VersePositionTracker
    let onScrollToPosition: ((CGFloat) -> Void)?
    let onPositionsCalculated: (([Int: CGFloat]) -> Void)?
    // True while scrolling (drag OR deceleration)
    var isUserScrolling: Bool
    /// Verse currently being read aloud, highlighted so you can follow along.
    /// Deliberately absent from `buildKey()` — see `applySpokenVerse`.
    var spokenVerseId: Int? = nil
    /// A replacement can keep every verse reference and marker position.
    var contentGeneration = 0
    /// Core's insertions in each verse, by verse ref.
    var markers: [Int: [LampReaderFootnoteMarks.Insertion]] = [:]
    /// Draws cross-reference markers; footnotes are drawn either way.
    var showsCrossReferenceMarkers = ReaderMarkerSettings.showsCrossReferencesByDefault
    /// A marker tapped: true when its note opened, which marks the marker
    /// until `.lampLookedUpWordDismissed`.
    var onShowNote: ((LampReaderNoteLink) -> Bool)? = nil
    var onSelectVerse: ((Int) -> Void)? = nil
    var onPlainTap: (() -> Void)? = nil

    // Debug/perf toggle: render as simplified plain text to isolate TextKit/interaction overhead.
    // Enable by setting: UserDefaults.standard.set(true, forKey: "readerSimplifiedText")
    private var isSimplifiedText: Bool {
        UserDefaults.standard.bool(forKey: "readerSimplifiedText")
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    /// How the chapter is set at this size: leading, spacing, the verse
    /// numbers' size. Shared with anything else that sets scripture.
    private var scripture: LampTheme.Scripture {
        LampTheme.Scripture(bodySize: fontSize, chosenLineSpacing: lineSpacingChoice)
    }

    /// Extra space under each body line.
    private var lineSpacing: CGFloat { scripture.lineSpacing }

    /// The body face at a size, in the chosen typeface.
    private func bodyFont(_ size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false) -> UIFont {
        switch typeface {
        case .serif:
            return LampTheme.serif(size: size, weight: weight, italic: italic)
        case .sansSerif:
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            guard italic, let slanted = base.fontDescriptor.withSymbolicTraits(.traitItalic) else { return base }
            return UIFont(descriptor: slanted, size: size)
        }
    }

    /// The same face with capitals drawn as small capitals.
    private func smallCapitals(_ font: UIFont) -> UIFont {
        let descriptor = font.fontDescriptor.addingAttributes([
            .featureSettings: [
                [UIFontDescriptor.FeatureKey.type: kUpperCaseType,
                 UIFontDescriptor.FeatureKey.selector: kUpperCaseSmallCapsSelector],
                [UIFontDescriptor.FeatureKey.type: kLowerCaseType,
                 UIFontDescriptor.FeatureKey.selector: kLowerCaseSmallCapsSelector],
            ],
        ])
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    /// How a heading of each kind is set, all in the grey of the book's
    /// name over each chapter, so none competes with the text. A section's
    /// is the body face, semibold and a touch larger: their weight and size
    /// keep them clear of the verse numbers. A division of a book, as a
    /// book of the Psalms, is larger and centred in small capitals; a
    /// psalm's title italic at the body's size, as a verse 0 title is; an
    /// acrostic letter and a speaker small capitals, the letter firmer; an
    /// editors' note small. Small capitals without tracking, as the owner
    /// wants caps labels. The ones that belong to the verse below them, a
    /// title, a speaker and a note, sit closer to it than a section does.
    private func headingAttributes(for kind: LampHeadingKind) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.paragraphSpacingBefore = scripture.headingSpacingBefore
        style.paragraphSpacing = scripture.headingSpacingAfter
        let font: UIFont
        switch kind {
        case .section:
            font = bodyFont(scripture.headingSize, weight: .semibold)
        case .division:
            font = smallCapitals(bodyFont(fontSize * 1.2, weight: .semibold))
            style.alignment = .center
            style.paragraphSpacingBefore = scripture.headingSpacingBefore * 1.5
            style.paragraphSpacing = scripture.headingSpacingAfter + fontSize * 0.3
        case .superscription:
            font = bodyFont(fontSize, italic: true)
            style.paragraphSpacingBefore = scripture.paragraphSpacing
        case .acrostic:
            font = smallCapitals(bodyFont(fontSize * 0.95, weight: .semibold))
        case .speaker:
            font = smallCapitals(bodyFont(fontSize * 0.9))
            style.paragraphSpacingBefore = scripture.paragraphSpacing
        case .note:
            font = bodyFont(fontSize * 0.85)
            style.paragraphSpacingBefore = scripture.paragraphSpacing
        }
        return [.font: font, .paragraphStyle: style, .foregroundColor: UIColor.lampCaption]
    }

    /// Leave the line spacing and a little of the font’s own leading clear.
    private func configureHighlightBands(_ layoutManager: CompactBackgroundLayoutManager) {
        layoutManager.lineSpacingTrim = lineSpacing + fontSize * 0.04
        layoutManager.trimTopFraction = 0.25
    }

    /// Move the read-aloud cursor. Cheap by design: it repositions one sibling view
    /// in the gutter, leaving the attributed string and verse positions untouched,
    /// so advancing a verse costs nothing near the text rendering path.
    private func applySpokenVerse(_ textView: UITextView, coordinator: Coordinator, afterRebuild: Bool) {
        // A rebuild replaces the ranges the cursor was resolved against, and a width
        // change moves the gutter, so re-resolve on both even if the verse hasn't
        // moved.
        let width = textView.bounds.width
        guard afterRebuild
                || coordinator.appliedSpokenVerseId != spokenVerseId
                || coordinator.appliedSpokenIndicatorWidth != width else { return }
        coordinator.appliedSpokenVerseId = spokenVerseId
        coordinator.appliedSpokenIndicatorWidth = width

        coordinator.updateSpokenVerseCursor(verseId: spokenVerseId, animated: !afterRebuild)
    }

    func makeUIView(context: Context) -> UITextView {
        // Use TextKit 1 explicitly for layoutManager access
        let textContainer = NSTextContainer()
        let layoutManager = CompactBackgroundLayoutManager()
        // Trim line spacing from highlight backgrounds so they fit the text height
        configureHighlightBands(layoutManager)
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)

        let textView = CompactSelectionTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        // Apple's Writing Tools only with the AI features on.
        AIFeatures.shared.govern(textView)
        textView.isSelectable = !isSimplifiedText
        textView.isScrollEnabled = false
        // Keep the measured wrapping width and unlimited height even
        // when SwiftUI rounds the frame to screen pixels.
        textView.textContainer.widthTracksTextView = false
        textView.textContainer.heightTracksTextView = false
        // Big scrolling text: keep it opaque to avoid expensive blending/compositing while scrolling.
        textView.backgroundColor = UIColor.lampReaderBackground
        textView.isOpaque = true
        let margin = LampTheme.Scripture.margin
        textView.textContainerInset = UIEdgeInsets(top: 0, left: margin, bottom: 20, right: margin)
        // Performance optimization: Draw on background thread
        textView.layer.drawsAsynchronously = true
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        if !isSimplifiedText {
            textView.delegate = context.coordinator

            // Add tap gesture for verse numbers - configure to not interfere with selection
            let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
            tapGesture.delegate = context.coordinator
            textView.addGestureRecognizer(tapGesture)

            // Create edit menu interaction upfront to avoid "_UIReparentingView" warning
            let editMenuInteraction = UIEditMenuInteraction(delegate: context.coordinator)
            textView.addInteraction(editMenuInteraction)
            context.coordinator.editMenuInteraction = editMenuInteraction
        } else {
            // Extra simplification: avoid text interactions entirely.
            textView.delegate = nil
            textView.isUserInteractionEnabled = false
        }

        context.coordinator.textView = textView
        positionTracker.textView = textView
        return textView
    }

    /// The highlight panel is presented by the window, not by this view, so
    /// a link that puts another reader here would leave it open over that
    /// one's words, with a Remove that did nothing.
    static func dismantleUIView(_ textView: UITextView, coordinator: Coordinator) {
        coordinator.panel?.dismiss(nil)
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        // Update parent reference (struct may have been recreated)
        context.coordinator.parent = self

        // Only rebuild if content actually changed
        let currentKey = context.coordinator.buildKey()
        let effectiveKey = isSimplifiedText ? (currentKey + "-simplified") : currentKey
        let didRebuild = context.coordinator.lastBuildKey != effectiveKey
        if didRebuild {
            context.coordinator.lastBuildKey = effectiveKey

            // Preserve selection during rebuild
            let savedSelection = textView.selectedRange
            let savedText = textView.attributedText.string

            // The size may have changed, and the bands with it.
            if let layoutManager = textView.layoutManager as? CompactBackgroundLayoutManager {
                configureHighlightBands(layoutManager)
            }

            if isSimplifiedText {
                textView.attributedText = buildSimplifiedAttributedString()
            } else {
                let attributedString = buildAttributedString(coordinator: context.coordinator)
                textView.attributedText = attributedString
            }

            // Restore selection if it still covers the same words
            if let kept = Self.keptSelection(savedSelection, from: savedText, to: textView.attributedText.string) {
                textView.selectedRange = kept
            }

            context.coordinator.cachedFit = nil
            textView.invalidateIntrinsicContentSize()
        }

        applySpokenVerse(textView, coordinator: context.coordinator, afterRebuild: didRebuild)

        // Note: Scroll-to-verse is handled by onChange(of: versePositions) in ReaderView
        // This ensures scrolling happens after positions are calculated

        // Keep text view always selectable - only disable user interaction during active scrolling
        // to reduce overhead, but this doesn't affect selectability
        if !isSimplifiedText {
            // Always keep selectable
            if !textView.isSelectable {
                textView.isSelectable = true
            }
            // Always keep user interaction enabled (removing scroll optimization that was causing issues)
            if !textView.isUserInteractionEnabled {
                textView.isUserInteractionEnabled = true
            }
        }
    }

    /// The selection to restore after a rebuild: the same range while the
    /// text drawn is the same, as a new font or highlight leaves it, and none
    /// once it changed, as a marker added or hidden shifts the words after
    /// it (found by Codex).
    static func keptSelection(_ saved: NSRange, from old: String, to new: String) -> NSRange? {
        guard saved.length > 0, NSMaxRange(saved) <= (new as NSString).length, old == new else { return nil }
        return saved
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        measuredSize(for: proposal, uiView: uiView, coordinator: context.coordinator)
    }

    struct FitInputs: Equatable {
        let width: CGFloat
        let insets: UIEdgeInsets
        let scale: CGFloat

        var containerWidth: CGFloat { width - insets.left - insets.right }

        func apply(to container: NSTextContainer) {
            let size = CGSize(width: containerWidth, height: .greatestFiniteMagnitude)
            if container.size != size { container.size = size }
        }
    }

    func measuredSize(for proposal: ProposedViewSize, uiView: UITextView, coordinator: Coordinator) -> CGSize? {
        guard let offeredWidth = proposal.width, offeredWidth.isFinite, offeredWidth > 0 else { return nil }
        coordinator.parent = self

        // Split panels can offer a fraction of a pixel. Use the same whole
        // pixels for wrapping, the cache and the frame SwiftUI receives.
        let scale = uiView.contentScaleFactor
        // Allow for floating-point error just below a pixel boundary.
        let width = floor(offeredWidth * scale + 0.001) / scale
        let insets = uiView.textContainerInset
        let container = uiView.textContainer
        let inputs = FitInputs(width: width, insets: insets, scale: scale)
        // UIKit can change the live container between identical proposals.
        // Restore the wrapping area even when we already know the height.
        inputs.apply(to: container)
        if let fit = coordinator.cachedFit, fit.inputs == inputs {
            #if DEBUG
            coordinator.sizeCacheHits += 1
            #endif
            return fit.size
        }

        #if DEBUG
        coordinator.sizeCacheMisses += 1
        #endif
        // UIKit's fitted width can be narrower than the proposal. Returning
        // it on a cache hit rewraps the text at the old height.
        let layout = uiView.layoutManager
        layout.ensureLayout(for: container)
        let height = insets.top + layout.usedRect(for: container).maxY + insets.bottom
        let size = CGSize(width: width, height: ceil(height * scale) / scale)
        coordinator.cachedFit = (inputs, size)

        // Schedule one verse-position pass per cache miss. Misses in the
        // same run-loop turn share a single pass using the latest fit.
        if !isSimplifiedText {
            coordinator.scheduleVersePositionCalculation()
        }

        return size
    }

    private func buildSimplifiedAttributedString() -> NSAttributedString {
        let result = NSMutableAttributedString()

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont(fontSize),
            .paragraphStyle: paragraphStyle,
            .foregroundColor: UIColor.lampReaderText
        ]

        // Keep headings minimal and consistent.
        if showBookTitle && chapter == 1 {
            result.append(NSAttributedString(string: "\(bookName)\n", attributes: textAttributes))
        }
        result.append(NSAttributedString(string: "\(bookName) \(chapter)\n", attributes: textAttributes))

        for (index, verse) in verses.enumerated() {
            result.append(NSAttributedString(string: "\(verse.verse) ", attributes: textAttributes))
            result.append(NSAttributedString(string: verse.text, attributes: textAttributes))
            if index < verses.count - 1 {
                result.append(NSAttributedString(string: " ", attributes: textAttributes))
            }
        }

        return result
    }

    /// The chapter's opening: the book's name as a small-capital overline over
    /// a large chapter numeral, or, at a book's first chapter, the book's name
    /// as the title over a "Chapter 1" overline. One large element either way,
    /// so the opening is quiet and the text starts high on the screen. Each
    /// chapter of a reading opens so, with `spaceBefore` above it.
    private func chapterOpening(bookName: String, chapter: Int, showsBookTitle: Bool, spaceBefore: CGFloat = 0) -> NSAttributedString {
        let result = NSMutableAttributedString()

        let overlineStyle = NSMutableParagraphStyle()
        overlineStyle.alignment = .center
        overlineStyle.paragraphSpacingBefore = 0
        overlineStyle.paragraphSpacing = 0

        let titleStyle = NSMutableParagraphStyle()
        titleStyle.alignment = .center
        titleStyle.paragraphSpacingBefore = 0
        titleStyle.paragraphSpacing = fontSize * 0.2

        let overlineAttributes: [NSAttributedString.Key: Any] = [
            .font: LampTheme.overline(size: max(12, fontSize * 0.78)),
            .kern: 1.6,
            .foregroundColor: UIColor.lampCaption,
            .paragraphStyle: overlineStyle
        ]

        if showsBookTitle {
            // Book title, then a quiet "Chapter 1" under it.
            let titleAttributes: [NSAttributedString.Key: Any] = [
                .font: bodyFont(fontSize * 1.75, weight: .semibold),
                .foregroundColor: UIColor.lampReaderText,
                .paragraphStyle: {
                    let style = titleStyle.mutableCopy() as! NSMutableParagraphStyle
                    style.paragraphSpacing = 2
                    style.paragraphSpacingBefore = 8 + spaceBefore
                    return style
                }()
            ]
            result.append(NSAttributedString(string: "\(bookName)\n", attributes: titleAttributes))
            var chapterAttributes = overlineAttributes
            let chapterStyle = overlineStyle.mutableCopy() as! NSMutableParagraphStyle
            chapterStyle.paragraphSpacingBefore = 2
            chapterStyle.paragraphSpacing = fontSize * 0.45
            chapterAttributes[.paragraphStyle] = chapterStyle
            result.append(NSAttributedString(string: "Chapter \(chapter)\n", attributes: chapterAttributes))
        } else {
            var bookAttributes = overlineAttributes
            let bookStyle = overlineStyle.mutableCopy() as! NSMutableParagraphStyle
            bookStyle.paragraphSpacingBefore = spaceBefore
            bookAttributes[.paragraphStyle] = bookStyle
            result.append(NSAttributedString(string: "\(bookName)\n", attributes: bookAttributes))
            let numeralAttributes: [NSAttributedString.Key: Any] = [
                .font: bodyFont(fontSize * 2.2, weight: .regular),
                .foregroundColor: UIColor.lampReaderText,
                .paragraphStyle: titleStyle
            ]
            result.append(NSAttributedString(string: "\(chapter)\n", attributes: numeralAttributes))
        }
        return result
    }

    /// Style the verse in place. Core supplies both the range a tap hits
    /// and the whole word it opens, which can differ where tags overlap.
    func annotatedText(
        _ text: String, annotations: [VerseAnnotation], attributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: attributes)
        let offsets = LampVerseOffsets(text)
        let tags = LampVerseOffsetUnits.inCodePoints(annotations.map(\.readerAnnotation), in: offsets)
        for tag in tags where tag.kind != "strongs" && tag.startOffset < tag.endOffset {
            guard let range = offsets.utf16Range(fromScalar: tag.startOffset, to: tag.endOffset) else { continue }
            switch VerseAnnotationType(rawValue: tag.kind) {
            case .redLetter:
                result.addAttribute(.foregroundColor, value: UIColor.lampWordsOfChrist, range: range)
            case .added:
                result.addAttribute(.font, value: bodyFont(fontSize, italic: true), range: range)
            case .divineName:
                // Leave the first letter full size, including its points.
                let first = result.mutableString.rangeOfComposedCharacterSequence(at: range.location)
                let rest = NSRange(location: NSMaxRange(first), length: NSMaxRange(range) - NSMaxRange(first))
                if rest.length > 0 {
                    result.addAttribute(.font, value: smallCapitals(bodyFont(fontSize)), range: rest)
                    result.addAttribute(.kern, value: fontSize * 0.03, range: rest)
                }
            default:
                break
            }
        }

        for (hit, covering, word) in offsets.strongsSegments(tags) {
            guard let range = offsets.utf16Range(fromScalar: hit.lowerBound, to: hit.upperBound),
                  let whole = offsets.utf16Range(fromScalar: word.lowerBound, to: word.upperBound) else { continue }
            let keys = LampStrongsKey.readerLookupKeys(covering.compactMap(\.strongs))
            var seen = Set<String>()
            let subKeys = covering.flatMap { tag in
                keys.compactMap { LampSubMeaning.key(for: $0, strongs: tag.strongs, subKey: tag.subKey) }
            }.filter { seen.insert($0).inserted }
            let tapped = AnnotatedWord(
                text: result.mutableString.substring(with: whole), strongs: keys,
                morphology: covering.first?.morphology, isAnnotated: true,
                gloss: covering.lazy.compactMap(\.gloss).first, subKeys: subKeys, verseRange: whole
            )
            result.addAttribute(.strongsWord, value: tapped, range: range)
            if showStrongsHints {
                result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                result.addAttribute(.underlineColor, value: UIColor.secondaryLabel.withAlphaComponent(0.4), range: range)
            }
        }
        return result
    }

    private func buildAttributedString(coordinator: Coordinator) -> NSAttributedString {
        let result = NSMutableAttributedString()
        coordinator.verseRanges.removeAll()
        coordinator.verseNumberRanges.removeAll()
        coordinator.verseTextRanges.removeAll()

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont(fontSize),
            .paragraphStyle: paragraphStyle,
            .foregroundColor: UIColor.lampReaderText
        ]

        // Superscription (verse 0) uses muted italic text like headings
        let superscriptionAttributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont(fontSize, italic: true),
            .paragraphStyle: paragraphStyle,
            .foregroundColor: UIColor.lampCaption
        ]

        result.append(chapterOpening(bookName: bookName, chapter: chapter, showsBookTitle: showBookTitle && chapter == 1))

        // Headings, each as its kind is set (`headingAttributes(for:)`).
        let headingAttributesByKind = Dictionary(uniqueKeysWithValues: LampHeadingKind.allCases.map {
            ($0, headingAttributes(for: $0))
        })

        // Build heading lookup by full verse reference (book*1000000 + chapter*1000 + verse)
        var headingsByRef: [Int: [TranslationHeading]] = [:]
        for heading in headings {
            let ref = heading.book * 1000000 + heading.chapter * 1000 + heading.beforeVerse
            headingsByRef[ref, default: []].append(heading)
        }

        // A small title over a verse range that starts mid-chapter
        let midChapterTitleParagraphStyle = NSMutableParagraphStyle()
        midChapterTitleParagraphStyle.paragraphSpacingBefore = fontSize * 2
        midChapterTitleParagraphStyle.paragraphSpacing = fontSize * 0.4
        midChapterTitleParagraphStyle.alignment = .center

        let midChapterTitleAttributes: [NSAttributedString.Key: Any] = [
            .font: LampTheme.overline(size: max(12, fontSize * 0.85)),
            .kern: 1.6,
            .paragraphStyle: midChapterTitleParagraphStyle,
            .foregroundColor: UIColor.lampCaption
        ]

        // Track current chapter for multi-chapter readings
        var currentChapter: Int? = nil

        // Each verse set by its poetry lines, where it has lines to draw and
        // its text is drawn as it reads: not a verse in the old {word|H1234}
        // form, whose text holds its tags.
        let lineLayouts: [LampReaderVerseLayout?] = verses.map { verse in
            let isLegacyTagged = (verse.annotations ?? []).isEmpty && hasStrongsAnnotations(verse.text)
            return isLegacyTagged ? nil : verse.readerLineLayout
        }
        // A line indented as a verse's first line is, by spaces before its
        // number: a line inside a verse is indented by its paragraph instead,
        // which keeps the drawn verse as long as its text.
        let indentWidth = ("    " as NSString).size(withAttributes: [.font: bodyFont(fontSize)]).width
        /// Where a poetry line at `indent` goes on when it wraps: a step past
        /// its start, as poetry is set; a flush line (`indent` 0, prose such
        /// as USFM's `\m`) at the margin; and never past the deepest indent,
        /// which leaves a narrow pane room for the words.
        func hangingIndent(_ indent: Int) -> CGFloat {
            guard indent > 0 else { return 0 }
            return indentWidth * CGFloat(min(indent + 1, LampReaderVerseLayout.deepestIndent))
        }

        // Add verses
        for (index, verse) in verses.enumerated() {
            // Where the titles and headings leading into this verse begin. The
            // first verse takes in the chapter's opening too, so a chapter
            // opened at its start shows its title rather than tucking it
            // under the header.
            let leadInStart = index == 0 ? 0 : result.length

            // Detect chapter change and insert chapter heading
            var opensChapter = false
            if verse.chapter != currentChapter {
                // Get book name for this chapter
                let chapterBookName = TranslationDatabase.shared.bookName(verse.book, translationId: translationId) ?? bookName
                if currentChapter != nil {
                    // A later chapter of the reading opens as the first did.
                    result.append(chapterOpening(
                        bookName: chapterBookName,
                        chapter: verse.chapter,
                        showsBookTitle: verse.chapter == 1,
                        spaceBefore: fontSize * 2
                    ))
                    opensChapter = true
                } else if index == 0 && verse.verse > 1 {
                    // A verse range that starts mid-chapter
                    let midChapterTitle = NSAttributedString(string: "\(chapterBookName) \(verse.chapter)\n", attributes: midChapterTitleAttributes)
                    result.append(midChapterTitle)
                }
                currentChapter = verse.chapter
            }

            // Render any section headings before this verse
            let verseRef = verse.book * 1000000 + verse.chapter * 1000 + verse.verse
            var hadHeadingsBeforeVerse = false
            if let verseHeadings = headingsByRef[verseRef] {
                hadHeadingsBeforeVerse = true
                for heading in verseHeadings {
                    let headingText = NSAttributedString(
                        string: "\(heading.text)\n", attributes: headingAttributesByKind[heading.kind] ?? [:]
                    )
                    result.append(headingText)
                }
            }

            let lineLayout = lineLayouts[index]
            let verseParagraphStyle = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
            if lineLayout?.stanzaBreak ?? (verse.poetry?.stanzaBreak == true) {
                verseParagraphStyle.paragraphSpacingBefore = scripture.paragraphSpacing * 1.4
            } else if hadHeadingsBeforeVerse {
                verseParagraphStyle.paragraphSpacingBefore = 0
            } else if verse.paragraph && index > 0 && !opensChapter {
                verseParagraphStyle.paragraphSpacingBefore = scripture.paragraphSpacing
            }

            // Poetry indentation: the first line's, where the verse has lines
            // and its first words start one
            let poetryIndent = lineLayout?.indent ?? LampReaderVerseLayout.drawnIndent(verse.poetry?.indent ?? 0)
            let indentString = poetryIndent > 0 ? String(repeating: "    ", count: poetryIndent) : ""
            // A poetry verse's first line wraps under itself a step in, as its
            // other lines do; prose before a verse's first line doesn't.
            if lineLayout?.beginsLine ?? (verse.poetry != nil) {
                verseParagraphStyle.headIndent = hangingIndent(poetryIndent)
            }

            // Verse number: small sans figures raised above the line, firm
            // enough to find when scanning but quieter than the text.
            let verseNumberAttributes: [NSAttributedString.Key: Any] = [
                // Proportional figures: tabular ones pad a "1" to the width of
                // an "8", and "11" stood apart.
                .font: UIFont.systemFont(ofSize: scripture.verseNumberSize, weight: .semibold),
                .foregroundColor: UIColor.lampVerseNumber,
                .baselineOffset: scripture.verseNumberBaselineOffset,
                .paragraphStyle: verseParagraphStyle,
                .verseId: verse.ref
            ]

            // Use muted styling for superscriptions (verse 0)
            let isSuperscription = verse.verse == 0
            var verseTextAttributes = isSuperscription ? superscriptionAttributes : textAttributes
            verseTextAttributes[.paragraphStyle] = verseParagraphStyle

            // Add poetry indentation before verse number (skip for superscriptions)
            if !indentString.isEmpty && !isSuperscription {
                var indentAttributes = textAttributes
                indentAttributes[.paragraphStyle] = verseParagraphStyle
                result.append(NSAttributedString(string: indentString, attributes: indentAttributes))
            }
            // Skip verse number for superscriptions (verse 0)
            if !isSuperscription {
                // A no-break space ties the number to the verse's first word, so a
                // number is never left alone at the end of a line.
                let verseNumber = NSMutableAttributedString(string: "\(verse.verse)\u{00A0}", attributes: verseNumberAttributes)
                // A little air between the number and its verse, so it stays
                // clear of a highlight that starts with the text: after the
                // space only, not between the number's own figures.
                verseNumber.addAttribute(.kern, value: fontSize * 0.07, range: NSRange(location: verseNumber.length - 1, length: 1))
                result.append(verseNumber)
                // The number itself, after any indent: a menu opened from it
                // points at it.
                coordinator.verseNumberRanges[verse.ref] = NSRange(location: result.length - verseNumber.length, length: verseNumber.length)
            }

            // Track where verse text content starts (for highlight positioning)
            let verseTextStart = result.length

            // Verse text - check for Strong's annotations
            if let annotations = verse.annotations, !annotations.isEmpty {
                result.append(annotatedText(verse.text, annotations: annotations, attributes: verseTextAttributes))
            } else if hasStrongsAnnotations(verse.text) {
                // Legacy regex format for old translations with {word|H1234} syntax
                let annotatedWords = parseAnnotatedVerse(verse.text)
                for word in annotatedWords {
                    if word.isAnnotated {
                        var strongsAttributes = verseTextAttributes
                        strongsAttributes[.strongsWord] = word

                        if showStrongsHints {
                            strongsAttributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                            strongsAttributes[.underlineColor] = UIColor.secondaryLabel.withAlphaComponent(0.4)
                        }

                        let wordText = NSAttributedString(string: word.text, attributes: strongsAttributes)
                        result.append(wordText)
                    } else {
                        let plainText = NSAttributedString(string: word.text, attributes: verseTextAttributes)
                        result.append(plainText)
                    }
                }
            } else {
                // No annotations - render plain text
                let verseText = NSAttributedString(string: verse.text, attributes: verseTextAttributes)
                result.append(verseText)
            }

            // Each line inside the verse on a paragraph of its own: its
            // joining space drawn as a newline, one character for one.
            if let lineLayout {
                for (lineIndex, line) in lineLayout.lines.enumerated() {
                    if line.replacesJoiningSpace {
                        result.replaceCharacters(in: NSRange(location: verseTextStart + line.start - 1, length: 1), with: "\n")
                    }
                    let lineEnd = lineIndex + 1 < lineLayout.lines.count
                        ? verseTextStart + lineLayout.lines[lineIndex + 1].start
                        : result.length
                    let lineStyle = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
                    lineStyle.firstLineHeadIndent = indentWidth * CGFloat(line.indent)
                    // A line too long for the column wraps under itself, a
                    // step in, as poetry is set: back at the margin it read
                    // as prose.
                    lineStyle.headIndent = hangingIndent(line.indent)
                    if line.stanzaBreak {
                        lineStyle.paragraphSpacingBefore = scripture.paragraphSpacing * 1.4
                    }
                    let lineRange = NSRange(location: verseTextStart + line.start, length: lineEnd - verseTextStart - line.start)
                    result.addAttribute(.paragraphStyle, value: lineStyle, range: lineRange)
                }
            }

            // Its footnote and cross-reference markers, after the lines, which
            // count the verse's own text: only where the verse is drawn
            // character for character as stored.
            if let verseMarkers = markers[verse.ref], !verseMarkers.isEmpty,
               !((verse.annotations ?? []).isEmpty && hasStrongsAnnotations(verse.text)),
               result.length - verseTextStart == verse.text.utf16.count {
                ReaderMarkerDrawing.insert(
                    ReaderMarkerDrawing.visible(verseMarkers, showsCrossReferences: showsCrossReferenceMarkers),
                    into: result, verseStart: verseTextStart, ref: verse.ref, fallbackStyle: verseParagraphStyle,
                    rightToLeft: ReaderMarkerDrawing.isRightToLeft(verse.text),
                    attributes: markerAttributes
                )
            }

            // Store verse text range (for highlight positioning - text content only, no verse number)
            let verseTextLength = result.length - verseTextStart
            coordinator.verseTextRanges[verse.ref] = NSRange(location: verseTextStart, length: verseTextLength)

            // Store verse range for scrolling. It takes in the headings above the
            // verse: a heading at the top of the screen opens the verse below it,
            // and a jump to the verse should show the heading too.
            coordinator.verseRanges[verse.ref] = NSRange(location: leadInStart, length: result.length - leadInStart)

            // Add appropriate spacing between verses
            if index < verses.count - 1 {
                let nextVerse = verses[index + 1]
                let nextLayout = lineLayouts[index + 1]
                // Poetry verses get newlines; check if current or next verse is
                // poetry. By its lines, a verse's own: one ending in a flush
                // line carries on into prose, and one whose first words come
                // before its first line carries on the line before.
                let endsInPoetry = lineLayout?.endsInPoetryLine ?? (verse.poetry != nil)
                let nextBeginsLine = nextLayout?.beginsLine ?? (nextVerse.poetry != nil)
                let isPoetry = nextLayout?.beginsLine == false ? false : (endsInPoetry || nextBeginsLine)
                let nextIsParagraph = nextVerse.paragraph
                let nextIsStanzaBreak = nextLayout?.stanzaBreak ?? (nextVerse.poetry?.stanzaBreak == true)
                let nextVerseRef = nextVerse.book * 1000000 + nextVerse.chapter * 1000 + nextVerse.verse
                let nextHasHeading = headingsByRef[nextVerseRef] != nil
                let nextHasChapterTitle = nextVerse.chapter != verse.chapter

                if isPoetry || nextIsParagraph || nextIsStanzaBreak || nextHasHeading || nextHasChapterTitle {
                    result.append(NSAttributedString(string: "\n", attributes: textAttributes))
                } else {
                    result.append(NSAttributedString(string: " ", attributes: textAttributes))
                }
            }
        }

        // Apply highlights from HighlightManager
        applyHighlights(to: result, coordinator: coordinator)

        return result
    }

    /// A marker's look: a footnote's numeral raised in the link colour, as
    /// it opens the note; a cross-reference's label raised, italic, in the
    /// caption colour, quieter than the words.
    private func markerAttributes(_ marker: LampReaderFootnoteMarks.Insertion) -> [NSAttributedString.Key: Any] {
        let size = max(fontSize * 0.64, 11)
        switch marker.kind {
        case .footnote:
            return [
                .font: UIFont.systemFont(ofSize: size, weight: .semibold),
                .foregroundColor: UIColor.lampLink,
                .baselineOffset: max(fontSize * 0.32, 5),
            ]
        case .crossReference:
            return [
                .font: bodyFont(size, italic: true),
                .foregroundColor: UIColor.lampCaption,
                .baselineOffset: max(fontSize * 0.32, 5),
            ]
        }
    }

    /// Apply highlights to the attributed string based on passed-in highlights
    private func applyHighlights(to result: NSMutableAttributedString, coordinator: Coordinator) {
        // Get highlights for each verse from the passed-in dictionary
        for verse in verses {
            guard let highlights = highlightsByVerse[verse.ref], !highlights.isEmpty else { continue }

            // Get the text range for this verse
            guard let verseTextRange = coordinator.verseTextRanges[verse.ref],
                  NSMaxRange(verseTextRange) <= result.length else { continue }
            // Counted in the verse's words, its markers left out
            let body = ReaderVerseBody(result, range: verseTextRange)

            for highlight in highlights {
                // highlight.sc and highlight.ec count Characters into the verse text
                guard let inVerse = VerseTextOffsets.utf16Range(characters: highlight.sc, highlight.ec, in: body.text) else { continue }
                let drawn = body.drawnRange(text: inVerse)
                let highlightRange = NSRange(location: verseTextRange.location + drawn.location, length: drawn.length)
                // An underline under the words only, not a raised marker among them
                let wordRanges = body.drawnWordRanges(text: inVerse).map {
                    NSRange(location: verseTextRange.location + $0.location, length: $0.length)
                }
                func underline(_ style: Int) {
                    for range in wordRanges {
                        result.addAttribute(.underlineStyle, value: style, range: range)
                        result.addAttribute(.underlineColor, value: highlight.highlightColor.uiColor, range: range)
                    }
                }

                // Apply styling based on highlight style
                switch highlight.highlightStyle {
                case .highlight:
                    // Background color fill with alpha: one band, over a
                    // marker inside it too
                    let backgroundColor = UIColor.lampHighlightFill(highlight.highlightColor.uiColor)
                    result.addAttribute(.backgroundColor, value: backgroundColor, range: highlightRange)

                // Thick, as the Mac draws them: a thin one read as a link.
                case .underlineSolid:
                    underline(NSUnderlineStyle.thick.rawValue)

                case .underlineDashed:
                    underline(NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDash.rawValue)

                case .underlineDotted:
                    underline(NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue)
                }
            }
        }
    }

    class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate, UIPopoverPresentationControllerDelegate {
        var parent: ChapterTextView
        weak var textView: UITextView?
        /// The highlight panel opened on these words, while it's up.
        fileprivate weak var panel: HighlightPanelModel?
        /// The words it points at, and all the text as it was drawn then.
        private var panelWords: (range: NSRange, text: String)?
        var verseRanges: [Int: NSRange] = [:]
        var verseNumberRanges: [Int: NSRange] = [:]
        var verseTextRanges: [Int: NSRange] = [:]  // Verse text content ranges (excluding verse number)
        var verseYPositions: [Int: CGFloat] = [:]
        var lastBuildKey: String = ""
        var appliedSpokenVerseId: Int?
        var appliedSpokenIndicatorWidth: CGFloat = 0

        /// Cursor in the left gutter marking the verse being read aloud.
        ///
        /// A sibling view rather than a text attribute or a custom draw pass: it
        /// can't disturb text layout or the user's own highlights, and it can slide
        /// from one verse to the next.
        private var spokenCursor: UIView?

        func updateSpokenVerseCursor(verseId: Int?, animated: Bool) {
            guard let textView else { return }

            guard let verseId,
                  let range = verseTextRanges[verseId],
                  range.location + range.length <= textView.attributedText.length,
                  let layoutManager = textView.layoutManager as? CompactBackgroundLayoutManager
            else {
                hideSpokenCursor()
                return
            }

            let container = textView.textContainer
            layoutManager.ensureLayout(for: container)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var verseRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
            guard !verseRect.isNull, verseRect.height > 0 else {
                hideSpokenCursor()
                return
            }

            verseRect.origin.y += textView.textContainerInset.top
            // The bounding rect carries the line spacing added below the final line;
            // drop it so the cursor spans the verse's visible height.
            if layoutManager.lineSpacingTrim > 0, verseRect.height > layoutManager.lineSpacingTrim {
                verseRect.size.height -= layoutManager.lineSpacingTrim * 0.66
            }

            let cursorWidth: CGFloat = 4
            // Sit in the left gutter, 4pt clear of the text's leading edge.
            let gutter = textView.textContainerInset.left
            let frame = CGRect(
                x: max(0, gutter - 4 - cursorWidth),
                y: verseRect.minY,
                width: cursorWidth,
                height: verseRect.height
            )

            let cursor = spokenCursor ?? makeSpokenCursor(in: textView, width: cursorWidth)
            cursor.backgroundColor = .label

            if cursor.isHidden || !animated {
                cursor.frame = frame
                if cursor.isHidden {
                    cursor.isHidden = false
                    cursor.alpha = 0
                    UIView.animate(withDuration: 0.15) { cursor.alpha = 1 }
                }
            } else {
                UIView.animate(
                    withDuration: 0.25,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState]
                ) {
                    cursor.frame = frame
                }
            }
        }

        private func makeSpokenCursor(in textView: UITextView, width: CGFloat) -> UIView {
            let cursor = UIView()
            cursor.layer.cornerRadius = width / 2
            cursor.isUserInteractionEnabled = false
            cursor.isHidden = true
            textView.addSubview(cursor)
            spokenCursor = cursor
            return cursor
        }

        private func hideSpokenCursor() {
            guard let cursor = spokenCursor, !cursor.isHidden else { return }
            UIView.animate(withDuration: 0.15, animations: {
                cursor.alpha = 0
            }, completion: { _ in
                cursor.isHidden = true
            })
        }

        /// The word whose lexicon entry is open, marked in the text so the
        /// dimmed page behind the sheet still shows which word it is: in the
        /// original-language purple, as the Mac marks it, since the words
        /// are what the lexicon answers and the accent among scripture's
        /// words reads as part of the words of Christ (ColorRules.md).
        private var lookedUpWordRange: NSRange?
        private var markedLookupID: UUID?
        private var clearLookedUpObserver: NSObjectProtocol?

        /// The word's attributes before it was marked, put back afterwards.
        private var lookedUpWordOriginal: NSAttributedString?

        func markLookedUpWord(_ range: NSRange, lookupID: UUID? = nil) {
            guard let textView, range.location != NSNotFound, range.length > 0,
                  range.location + range.length <= textView.textStorage.length else { return }
            clearLookedUpWord()
            let storage = textView.textStorage
            lookedUpWordOriginal = storage.attributedSubstring(from: range)
            storage.addAttributes([
                .backgroundColor: UIColor.lampOriginalLanguage.withAlphaComponent(0.30),
                .underlineStyle: NSUnderlineStyle.thick.rawValue,
                .underlineColor: UIColor.lampOriginalLanguage,
            ], range: range)
            lookedUpWordRange = range
            markedLookupID = lookupID
            if clearLookedUpObserver == nil {
                clearLookedUpObserver = NotificationCenter.default.addObserver(
                    forName: .lampLookedUpWordDismissed, object: nil, queue: .main
                ) { [weak self] note in
                    // Changing the host of the same lookup keeps its original range.
                    if let retained = note.object as? UUID, retained == self?.markedLookupID { return }
                    self?.clearLookedUpWord()
                }
            }
        }

        func clearLookedUpWord() {
            guard let textView, let range = lookedUpWordRange, let original = lookedUpWordOriginal else { return }
            lookedUpWordRange = nil
            markedLookupID = nil
            lookedUpWordOriginal = nil
            let storage = textView.textStorage
            // Only if the text is still the one marked: a rebuild replaces it.
            guard range.location + range.length <= storage.length,
                  storage.attributedSubstring(from: range).string == original.string else { return }
            storage.replaceCharacters(in: range, with: original)
        }

        deinit {
            if let clearLookedUpObserver {
                NotificationCenter.default.removeObserver(clearLookedUpObserver)
            }
        }

        private var versePositionsScheduled = false

        // Cache size to prevent repeated calculations during scrolling
        var cachedFit: (inputs: FitInputs, size: CGSize)?
        #if DEBUG
        var sizeCacheHits = 0
        var sizeCacheMisses = 0
        #endif

        init(_ parent: ChapterTextView) {
            self.parent = parent
        }

        func buildKey() -> String {
            // Create a key that uniquely identifies the content (including highlights)
            let verseIds = parent.verses.map { $0.ref }.description
            // Every highlight's place and look: a shrunk highlight, or another
            // set with as many, redraws as much as a new one does.
            var highlights = Hasher()
            for ref in parent.highlightsByVerse.keys.sorted() {
                for highlight in parent.highlightsByVerse[ref] ?? [] {
                    highlights.combine(highlight.id)
                    highlights.combine(ref)
                    highlights.combine(highlight.sc)
                    highlights.combine(highlight.ec)
                    highlights.combine(highlight.style)
                    highlights.combine(highlight.color)
                }
            }
            // Each heading's place, words and kind: a reinstall that changes
            // them under the same verses redraws, not only a new chapter
            // (found by Codex).
            var headings = Hasher()
            for heading in parent.headings {
                // Its whole place: a reading of several chapters places a
                // heading by book and chapter as well (found by Codex).
                headings.combine(heading.book)
                headings.combine(heading.chapter)
                headings.combine(heading.beforeVerse)
                headings.combine(heading.text)
                headings.combine(heading.rawKind)
            }
            // Every marker drawn, and whether cross-references are
            var markers = Hasher()
            markers.combine(parent.showsCrossReferenceMarkers)
            for ref in parent.markers.keys.sorted() {
                markers.combine(ref)
                for marker in parent.markers[ref] ?? [] {
                    markers.combine(marker.location)
                    markers.combine(marker.kind)
                    markers.combine(marker.index)
                    markers.combine(marker.label)
                }
            }
            return "\(parent.contentGeneration)-\(verseIds)-\(parent.fontSize)-\(parent.lineSpacingChoice ?? -1)-\(parent.typeface.rawValue)-\(parent.chapter)-\(parent.showStrongsHints)-\(highlights.finalize())-\(headings.finalize())-\(markers.finalize())"
        }

        func scheduleVersePositionCalculation() {
            guard !versePositionsScheduled else { return }
            versePositionsScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.versePositionsScheduled = false
                // Several proposals can share this turn. Use the latest fit
                // and restore its wrapping area before reading glyph positions.
                guard let textView = self.textView, !self.verseRanges.isEmpty,
                      let fit = self.cachedFit, fit.inputs.containerWidth > 0 else { return }
                fit.inputs.apply(to: textView.textContainer)
                textView.layoutManager.ensureLayout(for: textView.textContainer)
                self.calculateVersePositions()
            }
        }

        func calculateVersePositionsLocal() {
            guard let textView = textView else { return }
            guard textView.textContainer.size.width > 0 else { return }
            guard !verseRanges.isEmpty else { return }

            verseYPositions.removeAll()

            for (verseId, range) in verseRanges {
                let glyphRange = textView.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let rect = textView.layoutManager.boundingRect(forGlyphRange: glyphRange, in: textView.textContainer)
                verseYPositions[verseId] = rect.origin.y + textView.textContainerInset.top
            }
        }

        func updatePositionTracker() {
            guard !verseYPositions.isEmpty else { return }

            // The positions are relative to the text view's content
            var adjustedPositions: [Int: CGFloat] = [:]
            for (verseId, yPos) in verseYPositions {
                adjustedPositions[verseId] = yPos
            }
            // Update the position tracker (synchronous, thread-safe)
            parent.positionTracker.positions = adjustedPositions
            // Notify via callback asynchronously to avoid "Modifying state during view update" warning
            let callback = parent.onPositionsCalculated
            DispatchQueue.main.async {
                callback?(adjustedPositions)
            }
        }

        func hasPositions() -> Bool {
            return !verseYPositions.isEmpty
        }

        func calculateVersePositions() {
            calculateVersePositionsLocal()
            // Update synchronously - VersePositionTracker no longer uses @Published
            updatePositionTracker()
        }

        // MARK: - Tap Gesture

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView = textView else { return }

            let point = gesture.location(in: textView)
            let adjustedPoint = CGPoint(
                x: point.x - textView.textContainerInset.left,
                y: point.y - textView.textContainerInset.top
            )

            let characterIndex = textView.layoutManager.characterIndex(
                tappedAt: adjustedPoint,
                in: textView.textContainer
            )

            // A tap away from selected text ends the selection, and nothing
            // more: it opens no word or verse. A tap on it is left to UIKit.
            let selected = textView.selectedRange
            if selected.length > 0 {
                if !NSLocationInRange(characterIndex, selected) {
                    endSelection(in: textView)
                }
                return
            }

            guard adjustedPoint.x >= 0, point.x < textView.bounds.width - textView.textContainerInset.right,
                  characterIndex < textView.attributedText.length else {
                parent.onPlainTap?()
                return
            }

            var wordRange = NSRange(location: NSNotFound, length: 0)
            let attributes = textView.attributedText.attributes(at: characterIndex, effectiveRange: &wordRange)

            // A footnote's or cross-reference's marker opens its note, over a
            // highlight too
            if let note = attributes[.readerMarker] as? LampReaderNoteLink {
                if parent.onShowNote?(note) == true {
                    markLookedUpWord(wordRange)
                }
                return
            }

            // A highlight tapped opens its panel, which can still look the
            // word up (More)
            if let highlight = highlight(at: characterIndex) {
                showHighlightPanel(on: highlight, lookUp: attributes[.strongsWord] as? AnnotatedWord)
                return
            }

            // Check if tapped on a Strong's annotated word
            if let annotatedWord = attributes[.strongsWord] as? AnnotatedWord {
                let lookup = PhoneWordLookup(word: annotatedWord)
                parent.onShowStrongs(lookup)
                markLookedUpWord(wholeWord(annotatedWord, around: wordRange, in: textView.attributedText),
                                 lookupID: lookup.id)
                return
            }

            // Check if tapped on a verse number
            if let verseRef = attributes[.verseId] as? Int {
                if let verse = parent.verses.first(where: { $0.ref == verseRef }) {
                    // Get the verse number's actual rect from layout
                    if let verseRange = verseNumberRanges[verseRef] {
                        let glyphRange = textView.layoutManager.glyphRange(forCharacterRange: verseRange, actualCharacterRange: nil)
                        var rect = textView.layoutManager.boundingRect(forGlyphRange: glyphRange, in: textView.textContainer)
                        // Adjust for text container inset
                        rect.origin.x += textView.textContainerInset.left
                        rect.origin.y += textView.textContainerInset.top

                        // Show menu at the verse location
                        showVerseMenu(for: verse, at: rect, in: textView)
                    }
                }
                return
            }
            parent.onPlainTap?()
        }

        /// Overlapping tags split a word into distinct tap targets. Map the
        /// tapped target's whole word through any markers inserted in the verse.
        func wholeWord(_ word: AnnotatedWord, around range: NSRange, in text: NSAttributedString) -> NSRange {
            guard let whole = word.verseRange else {
                // Legacy inline words have no markers, but styling can split a run.
                var run = NSRange()
                _ = text.attribute(.strongsWord, at: range.location, longestEffectiveRange: &run,
                                   in: NSRange(location: 0, length: text.length))
                return run
            }
            guard let verse = verseTextRanges.values.first(where: { NSLocationInRange(range.location, $0) }),
                  NSMaxRange(verse) <= text.length else { return range }
            let drawn = ReaderVerseBody(text, range: verse).drawnRange(text: whole)
            return NSRange(location: verse.location + drawn.location, length: drawn.length)
        }

        /// Close the selection's menu where it stands, then clear the
        /// selection. Left to UIKit, the selection went a third of a second
        /// after the tap, once the tap could no longer be a double tap, and
        /// went before the menu, which then flew to the top of the text as
        /// it faded, having nothing selected left to point at.
        private func endSelection(in textView: UITextView) {
            for case let menu as UIEditMenuInteraction in textView.interactions {
                menu.dismissMenu()
            }
            textView.selectedTextRange = nil
        }

        private func showVerseMenu(for verse: TranslationVerse, at rect: CGRect, in textView: UITextView) {
            // Store for the delegate callback
            currentVerse = verse
            parent.onSelectVerse?(verse.ref)

            // Use UIEditMenuInteraction to show menu at the verse location
            let menuConfig = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.midY))
            editMenuInteraction?.presentEditMenu(with: menuConfig)
        }

        // Store state for menu presentation
        var editMenuInteraction: UIEditMenuInteraction?
        var currentVerse: TranslationVerse?

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Don't recognize tap simultaneously with long press
            if otherGestureRecognizer is UILongPressGestureRecognizer {
                return false
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Tap should wait for long press to fail
            if gestureRecognizer is UITapGestureRecognizer && otherGestureRecognizer is UILongPressGestureRecognizer {
                return true
            }
            return false
        }

        // MARK: - UIEditMenuInteractionDelegate

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let verse = currentVerse else { return nil }

            let actions: [UIAction] = [
                UIAction(title: "Highlight", image: UIImage(systemName: "highlighter")) { [weak self] _ in
                    guard let range = self?.verseTextRanges[verse.ref] else { return }
                    self?.showHighlightPanel(for: range)
                },
                UIAction(title: "Add Note", image: UIImage(systemName: "note.text.badge.plus")) { [weak self] _ in
                    self?.parent.onAddNote(verse)
                }
            ]

            return UIMenu(children: actions)
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
            // Return the rect where the menu should point to
            if let verse = currentVerse,
               let range = verseNumberRanges[verse.ref],
               let textView = textView {
                let glyphRange = textView.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                var rect = textView.layoutManager.boundingRect(forGlyphRange: glyphRange, in: textView.textContainer)
                rect.origin.x += textView.textContainerInset.left
                rect.origin.y += textView.textContainerInset.top
                // Shrink rect to approximate the superscript verse number position
                // The superscript is in the upper portion of the line
                rect.size.height = rect.size.height * 0.75
                return rect
            }
            return CGRect(origin: configuration.sourcePoint, size: CGSize(width: 1, height: 1))
        }

        // MARK: - UITextViewDelegate (Text Selection Menu)

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0 else {
                return UIMenu(children: suggestedActions)
            }

            var actions = suggestedActions
            // A selection of markers alone holds no words to highlight or
            // look for (found by Codex)
            let selectedWords = searchText(for: range)
            guard !selectedWords.isEmpty else { return UIMenu(children: actions) }

            // Only show highlight actions when selection overlaps actual verse text
            let selectionOverlapsVerseText = verseTextRanges.values.contains { verseRange in
                range.location < verseRange.location + verseRange.length &&
                range.location + range.length > verseRange.location
            }

            if selectionOverlapsVerseText {
                // The highlight panel, for the set shown: its styles, colours
                // and themes, and Remove where the words have a highlight
                // already
                let highlightAction = UIAction(title: "Highlight", image: UIImage(systemName: "highlighter")) { [weak self] _ in
                    self?.showHighlightPanel(for: range)
                }
                actions.insert(highlightAction, at: 0)
            }

            // Add Search action
            if let onSearch = parent.onSearchText {
                let searchAction = UIAction(title: "Search", image: UIImage(systemName: "magnifyingglass")) { _ in
                    onSearch(selectedWords)
                }
                let insertIndex = min(1, actions.count)
                actions.insert(searchAction, at: insertIndex)
            }

            return UIMenu(children: actions)
        }

        /// What Search looks for from a selection: its words alone, without
        /// a marker's numeral or label.
        func searchText(for range: NSRange) -> String {
            guard let text = textView?.attributedText else { return "" }
            return ReaderVerseBody.words(in: text, range: range)
        }

        /// The part of each verse a text range covers, in verse order, as
        /// Characters into the verse's text: what highlights count, where the
        /// text view counts UTF-16 (see `VerseTextOffsets`).
        func verseSelections(_ range: NSRange) -> [(ref: Int, text: [Character], sc: Int, ec: Int)] {
            guard let storage = textView?.textStorage else { return [] }
            var selections: [(ref: Int, text: [Character], sc: Int, ec: Int)] = []
            for (ref, verseRange) in verseTextRanges.sorted(by: { $0.key < $1.key }) {
                let start = max(range.location, verseRange.location)
                let end = min(NSMaxRange(range), NSMaxRange(verseRange))
                guard start < end, NSMaxRange(verseRange) <= storage.length else { continue }
                // The verse's words, its markers left out (`ReaderVerseBody`)
                let body = ReaderVerseBody(storage, range: verseRange)
                let text = body.text
                selections.append((
                    ref: ref,
                    text: Array(text),
                    sc: VerseTextOffsets.characterOffset(utf16: body.textOffset(drawn: start - verseRange.location), in: text),
                    ec: VerseTextOffsets.characterOffset(utf16: body.textOffset(drawn: end - verseRange.location), in: text, roundingUp: true)
                ))
            }
            return selections
        }

        /// Find highlights that overlap with the given text range
        private func findHighlightsInRange(_ range: NSRange) -> [(verseRef: Int, highlight: HighlightEntry)] {
            verseSelections(range).flatMap { selection in
                (parent.highlightsByVerse[selection.ref] ?? [])
                    .filter { selection.sc < $0.ec && selection.ec > $0.sc }
                    .map { (verseRef: selection.ref, highlight: $0) }
            }
        }

        /// Remove `shown` where they overlap the parts of verses given
        /// (supports partial removal with whitespace trimming): the highlights
        /// the panel showed, and no other beneath or beside them, whichever
        /// set the reader shows by now. One that another window or a sync has
        /// changed since is left as it is.
        private func removeHighlights(in selections: [(ref: Int, text: [Character], sc: Int, ec: Int)], of shown: [HighlightEntry], since: Int) {
            guard let manager = parent.highlightManager else { return }
            Task { @MainActor in
                var changed = false
                for selection in selections {
                    let verseText = selection.text
                    let selScInVerse = selection.sc
                    let selEcInVerse = selection.ec

                    for shown in shown where shown.ref == selection.ref {
                        // Check if selection overlaps with this highlight
                        guard selScInVerse < shown.ec && selEcInVerse > shown.sc else { continue }
                        guard let highlight = manager.asItIs(shown) else {
                            changed = true
                            continue
                        }

                        guard let highlightId = highlight.id else {
                            print("[Highlight] WARNING: Highlight has no ID - reloading...")
                            await manager.reloadAfterExternalChange()
                            return
                        }

                        do {
                            // Determine removal type based on overlap
                            let coversStart = selScInVerse <= highlight.sc
                            let coversEnd = selEcInVerse >= highlight.ec
                            // What is left either side of the selection, without
                            // the whitespace next to it
                            let before = VerseTextOffsets.trimmed(highlight.sc, selScInVerse, in: verseText)
                            let after = VerseTextOffsets.trimmed(selEcInVerse, highlight.ec, in: verseText)

                            if coversStart && coversEnd {
                                // Selection covers entire highlight → remove
                                print("[Highlight] Removing entire highlight id=\(highlightId)")
                                try manager.removeHighlight(highlight, since: since)
                            } else if coversStart {
                                // Selection covers start → shrink highlight to start after selection
                                if let after {
                                    try manager.updateHighlight(highlight, newSc: after.start, newEc: highlight.ec, since: since)
                                } else {
                                    // Nothing left after trimming
                                    try manager.removeHighlight(highlight, since: since)
                                }
                            } else if coversEnd {
                                // Selection covers end → shrink highlight to end before selection
                                if let before {
                                    try manager.updateHighlight(highlight, newSc: highlight.sc, newEc: before.end, since: since)
                                } else {
                                    // Nothing left after trimming
                                    try manager.removeHighlight(highlight, since: since)
                                }
                            } else {
                                // Selection in middle → split into two highlights
                                print("[Highlight] Splitting highlight id=\(highlightId) at \(selScInVerse)-\(selEcInVerse)")

                                // Update or remove the "before" part
                                if let before {
                                    try manager.updateHighlight(highlight, newSc: highlight.sc, newEc: before.end, since: since)
                                } else {
                                    try manager.removeHighlight(highlight, since: since)
                                }

                                // Create the "after" part, in the highlight's own set
                                if let after {
                                    try manager.addHighlight(
                                        ref: selection.ref,
                                        startChar: after.start,
                                        endChar: highlight.ec,
                                        style: highlight.highlightStyle,
                                        color: highlight.highlightColor,
                                        to: HighlightManager.Target(setId: highlight.setId, translationId: nil, since: since)
                                    )
                                }
                            }
                        } catch {
                            print("[Highlight] Error modifying highlight: \(error)")
                            manager.report(error)
                        }
                    }
                }
                if changed { await manager.reloadShownChapters() }
            }

            // Clear selection
            textView?.selectedRange = NSRange(location: 0, length: 0)
        }

        // MARK: - Highlight Panel

        /// The highlight drawn at a character of the text: the last made,
        /// which is drawn on top.
        func highlight(at index: Int) -> HighlightEntry? {
            guard let (ref, range) = verseTextRanges.first(where: { NSLocationInRange(index, $0.value) }),
                  let highlights = parent.highlightsByVerse[ref], !highlights.isEmpty,
                  let storage = textView?.textStorage, NSMaxRange(range) <= storage.length else { return nil }
            // In the verse's words, past the markers before the index
            let body = ReaderVerseBody(storage, range: range)
            let offset = VerseTextOffsets.characterOffset(utf16: body.textOffset(drawn: index - range.location), in: body.text)
            return highlights.last { $0.sc <= offset && offset < $0.ec }
        }

        /// Where a highlight of the words drawn goes. Nil while the reader is
        /// on its way to other words, whose sets and marks aren't these.
        private var shownTarget: HighlightManager.Target? {
            guard let manager = parent.highlightManager else { return nil }
            guard let translation = parent.translationId else { return manager.target }
            return manager.target(in: translation, chapters: HighlightManager.chapters(of: parent.verses))
        }

        /// Opens the panel by the words of `range`, each verse's part trimmed
        /// of the space at its ends, for the set shown. The words, the marks
        /// on them and the set are all taken in this turn.
        private func showHighlightPanel(for range: NSRange) {
            guard let target = shownTarget else { return }
            let selections = verseSelections(range)
            let spans = selections.compactMap { selection -> HighlightSpan? in
                guard let trimmed = VerseTextOffsets.trimmed(selection.sc, selection.ec, in: selection.text) else { return nil }
                return HighlightSpan(ref: selection.ref, sc: trimmed.start, ec: trimmed.end)
            }
            showHighlightPanel(
                spans: spans,
                texts: Dictionary(selections.map { ($0.ref, $0.text) }, uniquingKeysWith: { first, _ in first }),
                target: target,
                current: findHighlightsInRange(range).map(\.highlight),
                removing: selections,
                at: range
            )
        }

        /// Opens the panel on a highlight tapped: its mark ticked, and Remove.
        private func showHighlightPanel(on highlight: HighlightEntry, lookUp word: AnnotatedWord?) {
            guard let shown = shownTarget, let verseRange = verseTextRanges[highlight.ref],
                  let storage = textView?.textStorage, NSMaxRange(verseRange) <= storage.length,
                  let verse = verseSelections(verseRange).first
            else { return }
            let body = ReaderVerseBody(storage, range: verseRange)
            guard let words = VerseTextOffsets.utf16Range(characters: highlight.sc, highlight.ec, in: body.text) else { return }
            let inVerse = body.drawnRange(text: words)
            showHighlightPanel(
                spans: [HighlightSpan(ref: highlight.ref, sc: highlight.sc, ec: highlight.ec)],
                texts: [highlight.ref: verse.text],
                // Its own set, which a change of mark stays in
                target: HighlightManager.Target(
                    setId: highlight.setId, translationId: parent.translationId ?? shown.translationId, since: shown.since
                ),
                current: [highlight],
                removing: [(ref: highlight.ref, text: verse.text, sc: highlight.sc, ec: highlight.ec)],
                lookUp: word,
                at: NSRange(location: verseRange.location + inVerse.location, length: inVerse.length)
            )
        }

        private func showHighlightPanel(
            spans: [HighlightSpan],
            texts: [Int: [Character]],
            target: HighlightManager.Target,
            current: [HighlightEntry],
            removing: [(ref: Int, text: [Character], sc: Int, ec: Int)],
            lookUp word: AnnotatedWord? = nil,
            at range: NSRange
        ) {
            guard !spans.isEmpty, let textView, let manager = parent.highlightManager else { return }
            let words = spans.compactMap { span -> String? in
                guard let text = texts[span.ref], span.ec <= text.count else { return nil }
                return String(text[span.sc..<span.ec])
            }.joined(separator: " ")
            let model = HighlightPanelModel(
                manager: manager,
                spans: spans,
                target: target,
                text: words,
                citation: Self.citation(of: spans, words: words, translationId: target.translationId),
                current: current
            )
            let firstRef = spans[0].ref
            model.onAddNote = { [weak self] in
                guard let self, let verse = self.parent.verses.first(where: { $0.ref == firstRef }) else { return }
                self.parent.onAddNote(verse)
            }
            if let search = parent.onSearchText {
                model.onSearch = { search(words) }
            }
            if let word {
                let lookUp = parent.onShowStrongs
                model.onLookUp = { lookUp(PhoneWordLookup(word: word)) }
            }
            model.onRemove = { [weak self] shown in self?.removeHighlights(in: removing, of: shown, since: target.since) }
            model.onNameTheme = parent.onEditTheme
            present(HighlightPanel(model: model), for: range, in: textView, model: model)
        }

        /// The panel as a popover by the words, on a phone too.
        private func present(_ panel: HighlightPanel, for range: NSRange, in textView: UITextView, model: HighlightPanelModel) {
            guard var presenter = textView.window?.rootViewController else { return }
            while let presented = presenter.presentedViewController { presenter = presented }
            let host = UIHostingController(rootView: panel)
            host.sizingOptions = .preferredContentSize
            host.modalPresentationStyle = .popover
            if let popover = host.popoverPresentationController {
                popover.sourceView = textView
                popover.sourceRect = rect(for: range, in: textView)
                popover.permittedArrowDirections = [.up, .down]
                popover.delegate = self
            }
            // Weakly: the panel's model lives as long as the panel does.
            model.dismiss = { [weak host, weak self, weak textView] then in
                if let textView { self?.endSelection(in: textView) }
                // Through what presented it: the panel's own color picker,
                // if open, goes too, not instead.
                guard let host, let presenter = host.presentingViewController else { then?(); return }
                // Asked again while the panel closes, it would close itself
                // too: the book the reader is in.
                guard !host.isBeingDismissed else {
                    guard let closing = host.transitionCoordinator else { then?(); return }
                    closing.animate(alongsideTransition: nil) { _ in then?() }
                    return
                }
                presenter.dismiss(animated: true) { then?() }
            }
            self.panel = model
            panelWords = (range, textView.attributedText.string)
            presenter.present(host, animated: true)
        }

        func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle {
            .none
        }

        /// Turning an iPad, or resizing its window, sets the text again and
        /// moves the words. This comes before the text has its new width.
        func popoverPresentationController(
            _ popover: UIPopoverPresentationController, willRepositionPopoverTo rect: UnsafeMutablePointer<CGRect>,
            in view: AutoreleasingUnsafeMutablePointer<UIView>
        ) {
            guard let textView, let panelWords else { return }
            popover.presentingViewController.view.layoutIfNeeded()
            guard let range = ChapterTextView.keptSelection(
                panelWords.range, from: panelWords.text, to: textView.attributedText.string
            ) else { panel?.dismiss(nil); return }
            rect.pointee = self.rect(for: range, in: textView)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if let textView { endSelection(in: textView) }
        }

        /// Where the words of `range` are drawn, in the text view.
        private func rect(for range: NSRange, in textView: UITextView) -> CGRect {
            guard let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
                  let end = textView.position(from: start, offset: range.length),
                  let textRange = textView.textRange(from: start, to: end) else { return .zero }
            let rects = textView.selectionRects(for: textRange).map(\.rect).filter { !$0.isEmpty }
            return rects.dropFirst().reduce(rects.first ?? .zero) { $0.union($1) }
        }

        /// The words with their reference, as the Mac copies them
        /// (`ReaderCitationFormatter`): "(John 3:16-17 ESV)", then the words
        /// in straight quotes, their spaces made single.
        static func citation(of spans: [HighlightSpan], words: String, translationId: String?) -> String {
            guard let first = spans.first?.ref, let last = spans.last?.ref else { return words }
            let (_, chapter, book) = splitVerseId(first)
            let (_, endChapter, endBook) = splitVerseId(last)
            let bookName = BookOsisCache.shared.displayName(for: book)
            var reference = "\(bookName) \(chapter):\(first % 1000)"
            if endBook != book {
                reference += "-\(BookOsisCache.shared.displayName(for: endBook)) \(endChapter):\(last % 1000)"
            } else if endChapter != chapter {
                // The whole end reference, not one in the first chapter
                reference += "-\(endChapter):\(last % 1000)"
            } else if last != first {
                reference += "-\(last % 1000)"
            }
            let translation = translationId.flatMap { try? TranslationDatabase.shared.getTranslation(id: $0) }
            // The abbreviation, without a Strong's "s" an old one had
            let abbreviation = translation.map { LampTranslationID.renamed[$0.abbreviation] ?? $0.abbreviation }
                ?? translation?.name
            if let abbreviation, !abbreviation.isEmpty { reference += " \(abbreviation)" }
            let passage = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return "(\(reference))\n\"\(passage)\""
        }
    }
}

/// Highlights count Characters into a verse's text, as the Mac and core do;
/// UIKit counts UTF-16. A letter with combining marks (pointed Hebrew,
/// accented Greek) is one Character and several UTF-16 units.
enum VerseTextOffsets {
    /// The Character offset of a UTF-16 offset in `text`: one inside a
    /// Character goes to its start, or past it when `roundingUp`.
    static func characterOffset(utf16 offset: Int, in text: String, roundingUp: Bool = false) -> Int {
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if next.utf16Offset(in: text) > offset {
                return roundingUp && index.utf16Offset(in: text) < offset ? count + 1 : count
            }
            count += 1
            index = next
        }
        return count
    }

    /// The UTF-16 range of Characters `start..<end` of `text`, clamped to it.
    static func utf16Range(characters start: Int, _ end: Int, in text: String) -> NSRange? {
        let lower = text.index(text.startIndex, offsetBy: max(0, start), limitedBy: text.endIndex) ?? text.endIndex
        let upper = text.index(text.startIndex, offsetBy: max(0, end), limitedBy: text.endIndex) ?? text.endIndex
        guard lower < upper else { return nil }
        return NSRange(lower..<upper, in: text)
    }

    /// `start..<end` of `text` without whitespace at either end, or nil
    /// when there is nothing else in it.
    static func trimmed(_ start: Int, _ end: Int, in text: [Character]) -> (start: Int, end: Int)? {
        var start = max(0, start)
        var end = min(end, text.count)
        while start < end, text[start].isWhitespace { start += 1 }
        while end > start, text[end - 1].isWhitespace { end -= 1 }
        return end > start ? (start, end) : nil
    }
}

// Custom attribute keys for verse IDs and Strong's annotations
extension Notification.Name {
    /// Clear marks except the lookup still showing, if its UUID is supplied.
    static let lampLookedUpWordDismissed = Notification.Name("LampLookedUpWordDismissed")
}

extension NSAttributedString.Key {
    static let verseId = NSAttributedString.Key("verseId")
    static let strongsWord = NSAttributedString.Key("strongsWord")  // Stores AnnotatedWord
}


// Lightweight scroll debouncer that avoids Task creation overhead
private class ScrollDebouncer {
    private var workItem: DispatchWorkItem?

    func debounce(delay: TimeInterval, action: @escaping () -> Void) {
        workItem?.cancel()
        let item = DispatchWorkItem(block: action)
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        workItem?.cancel()
    }
}

/// Everything that changes the words read-aloud would speak. Scroll position,
/// pull progress and highlight changes deliberately aren't in here.
private struct PlanSpeechInputs: Equatable {
    let readingId: String
    let readingDescription: String
    let translationId: String
    let firstRef: Int
    let lastRef: Int
    let verseCount: Int

    var speechId: String {
        "plan-reading-\(readingId)-\(translationId)-\(firstRef)-\(lastRef)-\(verseCount)"
    }
}

private let LOADING_NEXT_CHAPTER = "next_chapter"
private let LOADING_PREV_CHAPTER = "prev_chapter"
private let LOADING_NEXT_BOOK = "next_book"
private let LOADING_PREV_BOOK = "prev_book"
private let LOADING_CURRENT = "current"
private let LOADING_TRANSLATION = "translation"
private let LOADING_READING = "reading"
private let LOADING_HISTORY = "history"

/// A retained reader resumes exactly what Back names. Only a new reader
/// consumes opening arguments. Changing the day refreshes its plan instead.
enum ReaderAppearance {
    case opening, resume, changedDay

    static func action(openedFor: Date?, date: Date) -> Self {
        guard let openedFor else { return .opening }
        return openedFor == date ? .resume : .changedDay
    }
}

struct ReaderView: View {
    /// A new scene starts with the saved ID. A restored scene only needs a
    /// write when the catalog has established a different installed spelling.
    nonisolated static func sceneTranslationUpdate(
        restored: String, preferred: String, database: TranslationDatabase
    ) -> String? {
        let held = database.held(restored.isEmpty ? preferred : restored)
        return LampExactID.same(held, restored) ? nil : held
    }

    /// The translation a window's reader shows, and the one it is waiting
    /// for: its own choice, kept while that is an offered module nobody has
    /// downloaded and the app's default is read in its place.
    struct SceneTranslation: Equatable {
        var shown: String
        var waiting = ""
    }

    /// `opening`: the translation asked for as the reader opens, if any. One
    /// other than the reader would show ends its wait.
    nonisolated static func sceneTranslation(
        restored: SceneTranslation, preferred: String, opening: String? = nil, database: TranslationDatabase
    ) -> SceneTranslation {
        let choice = [restored.waiting, restored.shown, preferred].first { !$0.isEmpty } ?? ""
        var scene = SceneTranslation(shown: database.held(choice))
        if LampOfferedModule.named(choice) != nil {
            let isWaiting = !restored.waiting.isEmpty && !restored.shown.isEmpty
            do {
                if try database.resolvedID(choice) == nil {
                    scene = .init(shown: isWaiting ? database.held(restored.shown) : database.reading(choice), waiting: choice)
                }
            } catch where isWaiting {
                // The library isn't listed yet: carry on, and ask again once it is.
                scene = restored
            } catch {}
        }
        if let opening {
            let shown = database.reading(opening)
            if !LampExactID.same(shown, scene.shown) { scene = .init(shown: shown) }
        }
        return scene
    }

    /// What a reader opens in. A translation that certainly isn't here, as
    /// one deleted since the window showed it, gives way as it would under an
    /// open reader. One that can't be looked up yet stays the choice. Looks
    /// translations up, so off the main thread.
    nonisolated static func openingTranslation(
        restored: SceneTranslation, preferred: String, opening: String? = nil, database: TranslationDatabase
    ) -> SceneTranslation {
        // A renamed translation can be the one the choice was made of, and that
        // installed since it was found missing.
        let choice = [restored.waiting, restored.shown, preferred].first { !$0.isEmpty }
        if [choice, opening].contains(where: { $0.map { !LampExactID.same(database.held($0), $0) } ?? false }) {
            database.forgetAbsences()
        }
        let scene = sceneTranslation(restored: restored, preferred: preferred, opening: opening, database: database)
        guard LampOfferedModule.named(scene.shown) == nil,
              let fallback = fallback(preferred: preferred, database: database, change: {
                  VerseFetch.translationAfterChange(
                      of: scene.shown, preferred: database.reading(preferred),
                      defaultID: database.reading(UserSettings().readerTranslationId), lookup: database.getTranslation(id:)
                  )
              }) else { return scene }
        return .init(shown: fallback.translation.id, waiting: fallback.waiting)
    }

    /// The translation `change` switches a window to, if it still does once
    /// the missing one is looked for again: the window keeps the answer. And
    /// what the window then waits for, as a new one does: a default still to
    /// be downloaded.
    nonisolated static func fallback(
        preferred: String, database: TranslationDatabase, change: () -> VerseFetch.TranslationChange
    ) -> (translation: TranslationModule, waiting: String)? {
        guard case .switchTo = change() else { return nil }
        database.forgetAbsences()
        guard case .switchTo(let translation) = change() else { return nil }
        let saved = sceneTranslation(restored: .init(shown: ""), preferred: preferred, database: database)
        return (translation, LampExactID.same(saved.shown, translation.id) ? saved.waiting : "")
    }

    /// What an open reader shows once the translation it waits for has come,
    /// or the one it shows has gone. No passage while it is still opening.
    struct SceneReplacement {
        let scene: SceneTranslation
        let translation: TranslationModule
        let passage: (fetch: VerseFetch, landing: Navigation)?
    }

    static func sceneReplacement(
        of current: SceneTranslation, preferred: String, state: LoadState, verse: Int, onScreen: Int? = nil,
        database: TranslationDatabase
    ) -> SceneReplacement? {
        let scene = sceneTranslation(restored: current, preferred: preferred, database: database)
        guard !LampTranslationID.sameTranslation(scene.shown, current.shown),
              let translation = try? database.getTranslation(id: scene.shown) else { return nil }
        return SceneReplacement(scene: scene, translation: translation, passage: state.passage(
            in: translation.id, verse: verse, onScreen: onScreen, database: database
        ))
    }

    /// The window's translation, where this reader still holds another's text:
    /// a reader over or under this one, or the window itself, changed it.
    static func sceneMismatch(
        shown: String, state: LoadState, verse: Int, onScreen: Int?, database: TranslationDatabase
    ) -> SceneReplacement? {
        guard let fetch = state.currentFetch, !LampExactID.same(fetch.place.translationId, shown),
              let translation = try? database.getTranslation(id: shown) else { return nil }
        return SceneReplacement(scene: .init(shown: shown), translation: translation, passage: state.passage(
            in: translation.id, verse: verse, onScreen: onScreen, inPlace: true, database: database
        ))
    }

    /// Serif or sans for scripture, under the key the Mac reader uses.
    @AppStorage("reader.typeface") private var readerTypeface = LampProseTypeface.serif.rawValue
    @AppStorage(LampTextScale.readerLineSpacingKey) private var readerLineSpacing = LampTextScale.readerLineSpacing.defaultValue
    /// Cross-reference markers drawn in the text; footnotes always are.
    @AppStorage(ReaderMarkerSettings.showsCrossReferencesKey)
    private var showsCrossReferenceMarkers = ReaderMarkerSettings.showsCrossReferencesByDefault
    @Environment(\.dismiss) var dismiss
    @State private var userSettings = UserSettings()
    @ObservedObject private var highlightManager: HighlightManager

    private var showStrongsHints: Bool { userSettings.showStrongsHints }

    @Binding var date: Date
    @State private var readingMetaData: [ReadingMetaData]? = nil
    @State private var currentReadingIndex: Int = 0
    @State private var isLoading: Bool = false
    @State private var showingBookPicker: Bool = false
    @State private var showingOptionsMenu: Bool = false
    @State private var showingSearch: Bool = false
    @State private var bottomSearchText: String = ""
    /// Reader width, captured for toolbar items that must be sized explicitly.
    @State private var readerWidth: CGFloat = 0
    @State private var loadState = LoadState()
    private var passage: LoadedVerses { loadState.passage(for: translationId) }
    private var verses: [TranslationVerse] { passage.verses }
    @State private var initialScrollItem: String? = nil
    @SceneStorage("readerTranslationId") private var translationId: String = ""  // GRDB translation ID (session)
    /// What this window goes back to once it is downloaded (`SceneTranslation`).
    @SceneStorage("readerWaitingTranslationId") private var waitingTranslationId: String = ""
    @State private var translationAbbreviation: String = ""  // For display
    @State private var translationName: String = ""  // For display
    /// A book the last load found the translation lacks — a link from a
    /// note into Matthew while reading the Brenton Septuagint — which the
    /// page says rather than showing nothing.
    @State private var uncoveredBook: Int? = nil
    /// Whether that load was the plan's reading, which "Read in" reloads,
    /// rather than a chapter a link or search asked for, which it reopens.
    @State private var uncoveredBookIsPlanReading = false
    @SceneStorage("readerCurrentVerseId") var currentVerseId: Int = 1001001
    @Binding var visibleVerseId: Int
    @Binding var scrollOrigin: ScrollOrigin
    private let scrollDebouncer = ScrollDebouncer()
    private let verseCommitDebouncer = ScrollDebouncer()
    @Binding var requestScrollToVerseId: Int?
    @Binding var requestScrollAnimated: Bool
    @State private var internalScrollToVerseId: Int? = nil
    @State private var animateScroll: Bool = true
    @StateObject private var positionTracker = VersePositionTracker()
    @State private var positionsVersion: Int = 0  // Incremented when positions are calculated
    @State private var scrollCleanupId: UUID = UUID() // To prevent race conditions in scroll cleanup
    @State private var scrollContainerId: UUID = UUID() // Forces ScrollView recreation when needed
    @State private var isProgrammaticScroll: Bool = false  // Ignore scroll detection during programmatic scrolls
    @State private var isUserDragging: Bool = false // Track active user interaction
    @State private var isScrolling: Bool = false // True during drag AND deceleration

    @Bindable var verseSource: PhoneVerseSource
    @Environment(\.readerLexicon) private var readerLexicon
    @State private var sheetWord: PhoneWordLookup?
    @Binding var toolbarsHidden: Bool  // Hide/show toolbars on tap
    @State private var toolbarMode: BottomToolbarMode = .search
    @State private var plansWithReadings: [PlanWithReadings] = []  // Plans with their readings for plan mode
    @State private var selectedPlanIndex: Int = 0  // Which plan is currently selected
    @State private var planReadingIndex: Int = 0  // Index within the selected plan's readings
    /// The day's readings already read, for the title's list of them.
    @State private var planReadIDs: Set<String> = []
    /// Where "keep reading" goes from the end of the day's last reading, and
    /// what it says; nil at the end of the Bible.
    @State private var planContinuation: (label: String, verseId: Int)? = nil
    private let requestedToolbarMode: BottomToolbarMode?

    // Quiz state for plan mode
    @State private var quizModule: QuizModule? = nil
    @State private var quizQuestions: [QuizQuestion] = []
    @State private var showingQuizSheet: Bool = false

    // Read aloud state for plan mode
    @State private var planSpeech = TextSpeechController()
    @State private var planSpeechRequest: TextSpeechRequest?
    @State private var planSpeechUnavailableMessage: String?
    @State private var showingSpeechTransport = false
    /// Scroll-driven toolbar collapse, distinct from the tap-driven `toolbarsHidden`
    /// immersive mode — this one leaves the status bar alone. A binding so split
    /// view can share it with the tool panel and collapse both headers together.
    @Binding var toolbarsCollapsed: Bool
    @AppStorage("readAloudFollowsText") private var readAloudFollowsText: Bool = true

    // Theme editing state
    @State private var themeEdit: HighlightManager.ThemeEdit?

    @State private var isHistoryNavigation: Bool = false
    /// Bumped by each read of the day's plan readings and of a reading's
    /// quiz, so a slower earlier one can't overwrite a newer one.
    @State private var planReadingsGeneration: Int = 0
    @State private var quizGeneration: Int = 0
    /// The plan and reading the quiz shown is for, so moving to another
    /// reading clears it at once rather than when the new one is read.
    @State private var quizReadingKey: String?
    @State private var openedFor: Date?
    /// The day's plan readings are being read. The ones held are the last
    /// day's until then, so moving among them waits: a reading opened is
    /// marked read.
    @State private var isPlanReadingsPending = false
    // Pull-to-refresh progress (0.0 to 1.0+) for arrow scaling
    /// How far past either end the reading is being pulled. Read only by the
    /// pull arrows, so a pull, or a flick bouncing off the top, redraws them
    /// and not the whole reading each frame.
    @State private var pull = ReaderPullProgress()
    // Track when bottom button should stick at top (scrolled above visible area)
    @State private var bottomButtonAboveViewport: Bool = false

    /// Called with the verse's whole reference: a plan's reading can span
    /// chapters and books.
    var onVerseAction: ((Int, VerseAction) -> Void)?

    // Initial verse to scroll to on load (handled internally with proper timing)
    private let initialVerseId: Int?
    /// The plan and the reading `initialVerseId` was chosen from, in plan
    /// mode, where they are known.
    private let initialReading: PlanReadingLink?

    // Initial translation to use on load (overrides SceneStorage)
    private let initialTranslationId: String?

    // Horizontal split toolbar integration
    private let isHorizontalSplit: Bool
    private let toolDisplayName: String
    @Binding private var isScrollLinked: Bool
    @Binding private var toolFontSize: Int
    private let onHideToolPanel: (() -> Void)?
    private let onToggleSplitOrientation: (() -> Void)?
    private let notesModules: [Module]
    private let commentarySeries: [String]
    /// The width of a tool panel laid beside the reader, over its trailing
    /// side: the passage keeps clear of it, and the header spans both.
    private let trailingPanelWidth: CGFloat
    /// Beside a panel, the bar is the reader's own and the split ignores the
    /// keyboard, so it rises over the keyboard itself while its search has it.
    @State private var bottomSearchFocused = false
    /// How far the keyboard reaches up over the bar's resting place in the
    /// reader's column: none for a floating keyboard over the panel.
    @State private var keyboardHeight: CGFloat = 0
    /// The reader's column, in the window, to weigh the keyboard against.
    @State private var columnFrame: CGRect = .zero

    init(
        verseSource: PhoneVerseSource,
        highlightManager: HighlightManager,
        date: Binding<Date>,
        readingMetaData: [ReadingMetaData]? = nil,
        translationId: String? = nil,
        initialVerseId: Int? = nil,
        initialReading: PlanReadingLink?,
        onVerseAction: ((Int, VerseAction) -> Void)? = nil,
        requestScrollToVerseId: Binding<Int?> = .constant(nil),
        requestScrollAnimated: Binding<Bool> = .constant(true),
        visibleVerseId: Binding<Int> = .constant(1001001),
        scrollOrigin: Binding<ScrollOrigin> = .constant(.none),
        toolbarsHidden: Binding<Bool> = .constant(false),
        toolbarsCollapsed: Binding<Bool> = .constant(false),
        initialToolbarMode: BottomToolbarMode? = nil,
        // Horizontal split toolbar integration
        isHorizontalSplit: Bool = false,
        toolDisplayName: String = "",
        isScrollLinked: Binding<Bool> = .constant(true),
        toolFontSize: Binding<Int> = .constant(16),
        onHideToolPanel: (() -> Void)? = nil,
        onToggleSplitOrientation: (() -> Void)? = nil,
        notesModules: [Module] = [],
        commentarySeries: [String] = [],
        trailingPanelWidth: CGFloat = 0
    ) {
        self.verseSource = verseSource
        self.highlightManager = highlightManager
        self.isHorizontalSplit = isHorizontalSplit
        self.trailingPanelWidth = trailingPanelWidth
        self.toolDisplayName = toolDisplayName
        _isScrollLinked = isScrollLinked
        _toolFontSize = toolFontSize
        self.onHideToolPanel = onHideToolPanel
        self.onToggleSplitOrientation = onToggleSplitOrientation
        self.notesModules = notesModules
        self.commentarySeries = commentarySeries

        self.initialVerseId = initialVerseId
        self.initialReading = initialReading
        self.initialTranslationId = translationId
        _date = date
        _readingMetaData = State(initialValue: readingMetaData)
        requestedToolbarMode = initialToolbarMode
        _visibleVerseId = visibleVerseId
        _scrollOrigin = scrollOrigin
        self.onVerseAction = onVerseAction
        _requestScrollToVerseId = requestScrollToVerseId
        _requestScrollAnimated = requestScrollAnimated
        _toolbarsHidden = toolbarsHidden
        _toolbarsCollapsed = toolbarsCollapsed
    }

    private var bookName: String {
        guard let firstVerse = verses.first else { return "" }
        return passage.bookNames[firstVerse.book] ?? ""
    }

    private var chapterNumber: Int {
        verses.first?.chapter ?? 1
    }

    private var showBookTitle: Bool {
        verses.first?.chapter == 1
    }

    /// Said in place of an empty page when the translation lacks the book.
    @ViewBuilder
    private var uncoveredBookNotice: some View {
        if let book = uncoveredBook, verses.isEmpty, !loadState.isNavigating,
           TranslationDatabase.shared.covers(book, translationId: translationId) == false {
            // The interface's English name: the translation has none for it.
            let bookName = BundledModuleDatabase.shared.englishBookNames[book] ?? "this book"
            ContentUnavailableView {
                Label("Not in \(translationAbbreviation)", systemImage: "book.closed")
            } description: {
                Text("\(translationName.isEmpty ? translationAbbreviation : translationName) doesn’t include \(bookName).")
            } actions: {
                if let other = translationCovering(book) {
                    Button("Read in \(other.abbreviation)") {
                        translationAbbreviation = other.abbreviation
                        translationName = other.name
                        translationId = other.id
                        waitingTranslationId = ""
                        if uncoveredBookIsPlanReading && planReadingIndex >= 0 {
                            loadPlanReading(at: planReadingIndex)
                        } else {
                            // The verse the link or search asked for, not its
                            // chapter's first.
                            animateScroll = false
                            loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: currentVerseId)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .background(LampTheme.readerBackground)
        }
    }

    /// A shown translation that has the book, in the current one's language
    /// where one does.
    private func translationCovering(_ book: Int) -> TranslationModule? {
        let hidden = userSettings.hiddenTranslationIDs
        let candidates = ((try? TranslationDatabase.shared.getAllTranslations()) ?? [])
            .filter { $0.id != translationId && !hidden.contains($0.id) }
        let language = (try? TranslationDatabase.shared.getTranslation(id: translationId))?.language
        return LampTranslationCoverage.alternative(
            having: book,
            near: language,
            among: candidates,
            language: { $0.language },
            covers: { TranslationDatabase.shared.covers(book, translationId: $0.id) == true }
        )
    }

    @ViewBuilder
    private var bookPickerSheet: some View {
        BookListView(
            currentVerseId: $currentVerseId,
            showingBookPicker: $showingBookPicker,
            translationId: $translationId,
            translationAbbreviation: $translationAbbreviation,
            loadVersesClosure: {
                // A passage chosen in plan mode is outside the plan: the
                // reader leaves the mode for it, rather than drawing the
                // plan's controls around a chapter the plan doesn't have.
                if isPlanReadingMode {
                    exitPlanMode()
                } else {
                    loadVerses(loadingCase: LOADING_CURRENT)
                }
            },
            onPickVerse: { verseId in
                if isPlanReadingMode {
                    exitPlanMode(at: verseId)
                    return
                }
                // As the lexicon's verse links do: another chapter loads
                // and scrolls to the verse, and this one only scrolls.
                requestScrollAnimated = false
                requestScrollToVerseId = verseId
            },
            onTranslationChange: { switchTranslation(to: $0) }
        )
    }

    @Environment(\.studyNavigator) private var studyNavigator
    @Environment(\.positions) private var positions

    private func applyPendingBible() {
        guard let navigator = studyNavigator, let choice = navigator.pendingBible else { return }
        navigator.pendingBible = nil
        switchTranslation(to: choice.translation, counts: choice.counts)
    }

    private func switchTranslation(to translation: TranslationModule, counts: [Int: Int]? = nil) {
        translationId = translation.id
        waitingTranslationId = ""
        translationAbbreviation = translation.abbreviation
        translationName = translation.name
        let fetch = VerseFetch.translationChange(to: translation.id, chapterCounts: counts,
                                                  current: loadState.currentFetch, planMode: toolbarMode == .plan,
                                                  verse: currentVerseId)
        if case let .planReading(_, start, _) = fetch {
            planSpeech.stop()
            scrollContainerId = UUID()
            currentVerseId = start
            visibleVerseId = start
            load(fetch, navigation: .plan(scrollToEnd: false))
        } else {
            if !isHistoryNavigation { NavigationHistory.shared.updateCurrentPosition(to: currentVerseId) }
            load(fetch, navigation: .chapterOrRange(LOADING_TRANSLATION, nil))
        }
    }

    @ViewBuilder
    private var searchSheet: some View {
        SearchView(
            isPresented: $showingSearch,
            translationId: translationId,
            requestScrollToVerseId: $requestScrollToVerseId,
            requestScrollAnimated: $requestScrollAnimated,
            initialSearchText: bottomSearchText,
            fontSize: Int(userSettings.readerFontSize)
        )
    }

    /// The toolbars are collapsed down to the title alone, in a split as in
    /// one column.
    private var isNavigationBarCompact: Bool {
        toolbarsHidden || toolbarsCollapsed
    }

    private func hideToolbars() {
        withAnimation(.easeInOut(duration: 0.2)) { toolbarsHidden = true }
    }

    private var readerHeader: some View {
        ReaderNavigationToolbarView(
            highlightManager: highlightManager,
            userSettings: $userSettings,
            readingMetaData: $readingMetaData,
            translationId: $translationId,
            translationAbbreviation: $translationAbbreviation,
            currentVerseId: $currentVerseId,
            showingBookPicker: $showingBookPicker,
            showingOptionsMenu: $showingOptionsMenu,
            onHideToolbars: hideToolbars,
            isCompact: isNavigationBarCompact,
            onExpand: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    toolbarsHidden = false
                    toolbarsCollapsed = false
                }
            },
            // Same glyph as the quiz sheet's control, so the two read-aloud
            // surfaces look like one feature. Present for the whole of plan
            // mode — disabled while the text is still building — so the
            // ellipsis beside it never moves.
            trailingAccessory: toolbarMode == .plan
                ? AnyView(SpeechToolbarButton(
                    request: planSpeechRequest,
                    unavailableMessage: planSpeechUnavailableMessage,
                    controller: planSpeech,
                    onOpenTransport: { showingSpeechTransport = true }
                ))
                : nil,
            // Horizontal split integration
            isHorizontalSplit: isHorizontalSplit,
            toolDisplayName: toolDisplayName,
            isScrollLinked: $isScrollLinked,
            toolFontSize: $toolFontSize,
            onHideToolPanel: onHideToolPanel,
            onToggleSplitOrientation: onToggleSplitOrientation,
            notesModules: notesModules,
            commentarySeries: commentarySeries,
            planContext: planHeaderContext
        )
    }

    /// The plan and its readings for the title, in plan mode.
    private var planHeaderContext: PlanHeaderContext? {
        guard isPlanReadingMode, let current = currentPlanReading else { return nil }
        let plan = plansWithReadings[selectedPlanIndex]
        return PlanHeaderContext(
            planName: plan.name,
            date: date,
            readings: plan.readings.enumerated().map { index, reading in
                PlanHeaderContext.Reading(
                    id: index,
                    title: reading.description,
                    isRead: planReadIDs.contains(reading.id),
                    meta: reading
                )
            },
            currentIndex: planReadingIndex,
            current: current,
            plans: plansWithReadings.enumerated().map { index, plan in
                PlanHeaderContext.Plan(id: index, name: plan.name, readingCount: plan.readings.count)
            },
            selectedPlanIndex: selectedPlanIndex,
            onSelectReading: { goToPlanReading(at: $0, scrollToEnd: false) },
            onSelectPlan: { planIndex in
                selectedPlanIndex = planIndex
                planReadingIndex = 0
                loadPlanReading(at: 0)
            },
            // Whenever the reading has a quiz, as the plan bar offered it:
            // the quiz sheet lets a reader pick an age group that has
            // questions when the saved one has none.
            onQuiz: quizModule != nil ? { openQuizSheet() } : nil,
            onExit: { exitPlanMode() }
        )
    }

    private func openReference(_ verseId: Int) {
        requestScrollAnimated = false
        requestScrollToVerseId = verseId
    }

    /// Leaves plan reading mode for the ordinary reader, at `verseId` if
    /// given, else where the reading had got to. The reader's own change of
    /// mode loads the chapter.
    private func exitPlanMode(at verseId: Int? = nil) {
        if let verseId { currentVerseId = verseId }
        toolbarMode = .navigation
    }

    /// What to read for a given navigation. Resolving this is cheap; running it
    /// is not, so the read happens off the main thread.
    enum VerseFetch {
        case chapter(translationId: String, book: Int, chapter: Int)
        case range(translationId: String, startRef: Int, endRef: Int)
        case planReading(translationId: String, startRef: Int, endRef: Int)

        var place: (translationId: String, book: Int) {
            switch self {
            case let .chapter(translationId, book, _): (translationId, book)
            case let .range(translationId, startRef, _), let .planReading(translationId, startRef, _):
                (translationId, startRef / 1_000_000)
            }
        }

        /// Whether `verse` is a place in what this reads.
        func takesIn(_ verse: Int) -> Bool {
            switch self {
            case let .chapter(_, book, chapter): verse / 1_000 == book * 1_000 + chapter
            case let .range(_, start, end), let .planReading(_, start, end): verse >= start && verse <= end
            }
        }

        /// The reader can be open while sync replaces its translation.
        func shouldReload(for noticeObject: Any?, translationId: String) -> Bool {
            guard place.translationId.utf8.elementsEqual(translationId.utf8) else { return false }
            guard let changedID = noticeObject as? String else { return true }
            return LampTranslationID.equivalents(of: place.translationId).contains { $0.utf8.elementsEqual(changedID.utf8) }
        }

        @concurrent nonisolated func run(database: TranslationDatabase = .shared) async throws -> LoadedVerses {
            do {
                return try await verses(in: database)
            } catch is TranslationIsAbsent {
                return .absent
            }
        }

        private nonisolated func verses(in database: TranslationDatabase) async throws -> LoadedVerses {
            func names(for verses: [TranslationVerse], translationId: String) -> [Int: String] {
                var names: [Int: String] = [:]
                for book in Set(verses.map(\.book)) {
                    names[book] = database.bookName(book, translationId: translationId)
                }
                return names
            }
            switch self {
            case let .chapter(translationId, book, chapter):
                var content = try database.getChapter(
                    translationId: translationId, book: book, chapter: chapter, tellsAbsence: true
                )
                #if DEBUG && targetEnvironment(simulator)
                StudyUITestLibrary.current?.addVerseAnnotations(to: &content)
                #endif
                return try await LoadedVerses(
                    content.verses, headings: content.headings, translationId: translationId,
                    bookNames: names(for: content.verses, translationId: translationId)
                )
            case let .range(translationId, startRef, endRef), let .planReading(translationId, startRef, endRef):
                let verses = try database.getVerseRange(
                    translationId: translationId, startRef: startRef, endRef: endRef, tellsAbsence: true
                )
                var headings: [TranslationHeading] = []
                if case .planReading = self {
                    // Only the chapters the reading actually takes in.
                    var seen = Set<LampReaderApparatusLoader.Chapter>()
                    for verse in verses where seen.insert(.init(book: verse.book, number: verse.chapter)).inserted {
                        headings += (try? database.getHeadingsForChapter(
                            translationId: translationId, book: verse.book, chapter: verse.chapter
                        )) ?? []
                    }
                }
                return try await LoadedVerses(
                    verses, headings: headings, translationId: translationId,
                    bookNames: names(for: verses, translationId: translationId)
                )
            }
        }

        enum Read {
            case unavailable
            case passage(LoadedVerses, missingBook: Int?, translation: TranslationModule?)
            case removed(fallback: TranslationModule, waiting: String, fetch: VerseFetch)
        }

        enum TranslationChange {
            case reload(TranslationModule?)
            case switchTo(TranslationModule)
        }

        /// A reset can remove both the selection and the saved default.
        /// Only a confirmed absence warrants trying the next translation.
        func translationAfterChange(
            preferred: @autoclosure () -> String, defaultID: @autoclosure () -> String,
            lookup: (String) throws -> TranslationModule?
        ) -> TranslationChange {
            Self.translationAfterChange(of: place.translationId, preferred: preferred(), defaultID: defaultID(), lookup: lookup)
        }

        static func translationAfterChange(
            of id: String, preferred: @autoclosure () -> String, defaultID: @autoclosure () -> String,
            lookup: (String) throws -> TranslationModule?
        ) -> TranslationChange {
            func resolve() throws -> TranslationChange {
                if let selected = try lookup(id) { return .reload(selected) }
                if let fallback = try lookup(preferred()) ?? lookup(defaultID()) { return .switchTo(fallback) }
                return .reload(nil)
            }
            // A metadata error at any step leaves the passage readable.
            return (try? resolve()) ?? .reload(nil)
        }

        @concurrent nonisolated func read(
            refreshTranslation: Bool, database: TranslationDatabase = .shared,
            lookup: (@Sendable (String) throws -> TranslationModule?)? = nil,
            saved: @Sendable () -> String = { UserDatabase.shared.getSettings().readerTranslationId }
        ) async -> Read {
            let lookup = lookup ?? database.getTranslation(id:)
            func change() -> TranslationChange {
                translationAfterChange(
                    preferred: database.reading(saved()),
                    defaultID: database.reading(UserSettings().readerTranslationId), lookup: lookup
                )
            }
            func removed() -> Read? {
                ReaderView.fallback(preferred: saved(), database: database, change: change).map {
                    .removed(fallback: $0.translation, waiting: $0.waiting, fetch: switching(to: $0.translation.id))
                }
            }
            var translation: TranslationModule?
            if refreshTranslation {
                if let removed = removed() { return removed }
                if case .reload(let selected) = change() { translation = selected }
            }
            var loaded: LoadedVerses
            do {
                loaded = try await run(database: database)
                // The library can be listed after the reader opened, and only
                // then show that the translation isn't here. One can also
                // have come since it was found missing, so look again.
                if loaded.translationIsAbsent {
                    database.forgetAbsences()
                    loaded = try await run(database: database)
                }
            } catch {
                // On its way in, or not listed yet: read again once it is.
                print("ReaderView: Error loading verses: \(error)")
                return .unavailable
            }
            // The reader waits for one Lamp offers itself (`sceneReplacement`).
            if loaded.translationIsAbsent, LampOfferedModule.named(place.translationId) == nil, let removed = removed() {
                return removed
            }
            let missing = loaded.verses.isEmpty && database.covers(place.book, translationId: place.translationId) == false
            return .passage(loaded, missingBook: missing ? place.book : nil, translation: translation)
        }

        /// The window keeps one place for all its readers. One that isn't in
        /// this reader's passage is another's, and is left as it is.
        private func navigationInPlace(pending: Navigation, currentVerseId: Int, onScreen: Int?) -> Navigation? {
            if case .inPlace = pending { return pending }
            return pending.isRefresh && !takesIn(currentVerseId) ? .inPlace(verse: onScreen) : nil
        }

        /// Keep a pending scroll only when the new translation can land there.
        func navigationAfterRemoval(
            to next: VerseFetch, pending: Navigation, currentVerseId: Int, onScreen: Int? = nil
        ) -> Navigation {
            if let inPlace = navigationInPlace(pending: pending, currentVerseId: currentVerseId, onScreen: onScreen) {
                return inPlace
            }
            switch (self, next) {
            case let (.chapter(_, book, chapter), .chapter(_, newBook, newChapter)):
                guard book == newBook, chapter == newChapter else { return .chapterOrRange(LOADING_TRANSLATION, nil) }
                return pending.isRefresh ? .chapterOrRange(LOADING_HISTORY, currentVerseId) : pending
            case (_, .planReading):
                return pending.isRefresh ? .plan(scrollToEnd: false) : pending
            default:
                return .chapterOrRange(LOADING_READING, nil)
            }
        }

        /// The one waited for has come, so the reader stays where they are,
        /// in a plan reading too.
        func navigationOnReturn(
            to next: VerseFetch, pending: Navigation, currentVerseId: Int, onScreen: Int? = nil
        ) -> Navigation {
            if let inPlace = navigationInPlace(pending: pending, currentVerseId: currentVerseId, onScreen: onScreen) {
                return inPlace
            }
            if case .planReading = self, pending.isRefresh { return .plan(scrollToEnd: false, verse: currentVerseId) }
            return navigationAfterRemoval(to: next, pending: pending, currentVerseId: currentVerseId)
        }

        /// A rename changes only the ID, never the requested passage.
        func renamed(to id: String) -> VerseFetch {
            switch self {
            case let .chapter(_, book, chapter): .chapter(translationId: id, book: book, chapter: chapter)
            case let .range(_, start, end): .range(translationId: id, startRef: start, endRef: end)
            case let .planReading(_, start, end): .planReading(translationId: id, startRef: start, endRef: end)
            }
        }

        static func translationChange(
            to id: String, chapterCounts: [Int: Int]?, current: VerseFetch?, planMode: Bool, verse: Int
        ) -> VerseFetch {
            if planMode, let current, case .planReading = current {
                return current.switching(to: id)
            }
            let (_, chapter, book) = splitVerseId(verse)
            return VerseFetch.chapter(translationId: id, book: book, chapter: chapter)
                .switching(to: id, chapterCounts: chapterCounts)
        }

        /// The same reading, in this translation or another.
        func isSameReading(as other: VerseFetch) -> Bool {
            switch (self, other) {
            case let (.range(_, start, end), .range(_, otherStart, otherEnd)),
                 let (.planReading(_, start, end), .planReading(_, otherStart, otherEnd)):
                start == otherStart && end == otherEnd
            default: false
            }
        }

        /// Keep a reading's exact bounds. A chapter uses the usual landing
        /// rule when the new translation doesn't cover the book.
        func switching(to id: String, chapterCounts: [Int: Int]? = nil) -> VerseFetch {
            switch self {
            case let .chapter(_, book, chapter):
                let counts = chapterCounts ?? TranslationDatabase.shared.chapterCounts(translationId: id)
                let place = LampTranslationCoverage.landing(book: book, chapter: chapter, chapterCounts: counts)
                    ?? (book, chapter)
                return .chapter(translationId: id, book: place.book, chapter: place.chapter)
            case let .range(_, start, end):
                return .range(translationId: id, startRef: start, endRef: end)
            case let .planReading(_, start, end):
                return .planReading(translationId: id, startRef: start, endRef: end)
            }
        }
    }

    /// A single read supplies both text and apparatus on the phone. Even in
    /// a partial chapter the loader sees only rows in the requested range.
    struct LoadedVerses {
        let bookNames: [Int: String]
        let verses: [TranslationVerse]
        let headings: [TranslationHeading]
        let apparatus: [Int: LampVerseApparatus]
        let markers: [Int: [LampReaderFootnoteMarks.Insertion]]
        /// Empty because the translation isn't here, and not because it
        /// lacks the passage.
        var translationIsAbsent = false

        static let empty = LoadedVerses()
        static let absent = {
            var none = LoadedVerses()
            none.translationIsAbsent = true
            return none
        }()

        private init() {
            bookNames = [:]
            verses = []
            headings = []
            apparatus = [:]
            markers = [:]
        }

        init(
            _ verses: [TranslationVerse], headings: [TranslationHeading] = [], translationId: String,
            bookNames: [Int: String] = [:]
        ) async throws {
            self.bookNames = bookNames
            self.verses = verses
            self.headings = headings
            typealias Chapter = LampReaderApparatusLoader.Chapter
            let rows = Dictionary(grouping: verses) { Chapter(book: $0.book, number: $0.chapter) }
            let notes = try await LampReaderApparatusLoader.apparatus(in: Array(rows.keys)) { chapter in
                (rows[chapter] ?? []).compactMap { row in
                    guard row.footnotesJson != nil || row.footnoteRefsJson != nil || row.crossReferencesJson != nil
                    else { return nil }
                    return LampVerseApparatus.decode(
                        footnotesJSON: row.footnotesJson, footnoteRefsJSON: row.footnoteRefsJson,
                        crossReferencesJSON: row.crossReferencesJson, verseText: row.text,
                        translationID: translationId, reference: row.ref
                    )
                }
            }
            apparatus = notes
            var insertions: [Int: [LampReaderFootnoteMarks.Insertion]] = [:]
            for row in verses {
                guard let data = notes[row.ref] else { continue }
                let drawn = Self.layout(row, data, showsCrossReferences: true).insertions()
                if !drawn.isEmpty { insertions[row.ref] = drawn }
            }
            markers = insertions
        }

        private static func layout(
            _ row: TranslationVerse, _ data: LampVerseApparatus, showsCrossReferences: Bool
        ) -> LampReaderVerseLayout {
            let verse = LampVerse(
                id: row.ref, number: row.verse, text: row.text, beginsParagraph: row.paragraph,
                annotations: (row.annotations ?? []).map(\.readerAnnotation), poetry: row.readerLinePoetry
            )
            return LampReaderVerseLayout(verse: verse, apparatus: data, showsCrossReferences: showsCrossReferences)
        }

        /// Use the setting at the tap, which can change without a reload.
        func openedNote(_ link: LampReaderNoteLink, showsCrossReferences: Bool) -> ReaderNoteSheet.Item? {
            guard let data = apparatus[link.verse], let row = verses.first(where: { $0.ref == link.verse }),
                  let note = LampReaderOpenedNote(
                    link, apparatus: data, layout: Self.layout(row, data, showsCrossReferences: showsCrossReferences)
                  ) else { return nil }
            return ReaderNoteSheet.Item(id: link, content: note, translationID: data.translationID)
        }
    }

    enum Navigation: Equatable {
        case chapterOrRange(String, Int?)
        case plan(scrollToEnd: Bool, verse: Int? = nil)
        /// The same passage in another translation, at `verse`. The window's
        /// place, which can be another reader's by now, is left as it is.
        case inPlace(verse: Int?)
        case refresh

        var isRefresh: Bool {
            if case .refresh = self { return true }
            return false
        }

        var isInPlace: Bool {
            if case .inPlace = self { return true }
            return false
        }
    }

    struct LoadState {
        private(set) var currentFetch: VerseFetch?
        private var pendingNavigation: Navigation?
        private var loadGeneration = 0
        /// The plan's reading being opened, to be marked read once its
        /// verses are in.
        private(set) var openingReading: String?
        private var loadedPassage = LoadedVerses.empty
        /// The text stays on screen during a refresh, but its taps expire immediately.
        private(set) var contentGeneration = 0
        var shownNote: ReaderNoteSheet.Item?
        var scrollTargetY: CGFloat? { didSet { scrollVerseId = nil } }
        /// The verse of the same passage that scroll was asked to go to.
        private(set) var scrollVerseId: Int?
        var pendingScrollVerseId: Int?

        var isNavigating: Bool { pendingNavigation?.isRefresh == false }
        /// Whether a scroll that came to rest at `verse` is a place in the
        /// passage on screen, and one to keep.
        func isPlace(_ verse: Int, translationId: String) -> Bool {
            !isNavigating && passage(for: translationId).verses.contains { $0.ref == verse }
        }

        /// The same passage in translation `id`, and where to land in it: the
        /// verse a scroll was on its way to, else the window's `verse` if it
        /// is in this passage, else the one `onScreen`. `inPlace` leaves the
        /// window's place alone, whoever's it is.
        func passage(
            in id: String, verse: Int, onScreen: Int?, inPlace: Bool = false, database: TranslationDatabase
        ) -> (fetch: VerseFetch, landing: Navigation)? {
            guard let currentFetch else { return nil }
            let next = currentFetch.switching(to: id, chapterCounts: database.chapterCounts(translationId: id))
            let target = pendingScrollVerseId ?? scrollVerseId
            if inPlace, reloadNavigation.isRefresh {
                return (next, .inPlace(verse: target ?? (currentFetch.takesIn(verse) ? verse : onScreen)))
            }
            return (next, currentFetch.navigationOnReturn(
                to: next, pending: reloadNavigation,
                currentVerseId: currentFetch.takesIn(verse) ? target ?? verse : verse, onScreen: target ?? onScreen
            ))
        }

        /// A replacement during a read repeats its navigation, including any pending scroll.
        var reloadNavigation: Navigation { pendingNavigation ?? .refresh }

        mutating func scroll(to verse: Int, at y: CGFloat) {
            scrollTargetY = y
            scrollVerseId = verse
        }

        /// The verse the scroll that has ended went to, if it was to one.
        mutating func finishScroll() -> Int? {
            defer { scrollTargetY = nil }
            return scrollVerseId
        }

        func passage(for translationId: String) -> LoadedVerses {
            guard let currentFetch, currentFetch.place.translationId.utf8.elementsEqual(translationId.utf8) else { return .empty }
            return loadedPassage
        }

        enum Start {
            case ignore
            case finish(String, Int?)
            case read(VerseFetch, generation: Int)
        }

        mutating func begin(_ fetch: VerseFetch?, navigation: Navigation, opening reading: String? = nil) -> Start {
            guard let fetch else {
                // An action without a destination can't supersede a pending read.
                guard pendingNavigation == nil, case let .chapterOrRange(action, target) = navigation
                else { return .ignore }
                return .finish(action, target)
            }
            loadGeneration &+= 1
            // Another try at a reading, or the same one in another
            // translation, is still opening it.
            if reading != nil || currentFetch?.isSameReading(as: fetch) != true { openingReading = reading }
            currentFetch = fetch
            pendingNavigation = navigation
            shownNote = nil
            if !navigation.isRefresh {
                loadedPassage = .empty
                scrollTargetY = nil
                pendingScrollVerseId = nil
            }
            return .read(fetch, generation: loadGeneration)
        }

        func isCurrent(_ generation: Int) -> Bool { generation == loadGeneration }

        mutating func finish(_ result: VerseFetch.Read, generation: Int, translationId: String) -> Bool {
            guard generation == loadGeneration else { return false }
            guard let currentFetch, currentFetch.place.translationId.utf8.elementsEqual(translationId.utf8) else {
                pendingNavigation = nil
                return false
            }
            // The next catalog publication retries the same landing and scroll.
            if case .unavailable = result { return true }
            pendingNavigation = nil
            if case .passage(let loaded, _, _) = result {
                loadedPassage = loaded
                contentGeneration = generation
                if !loaded.translationIsAbsent { openingReading = nil }
            }
            return true
        }

        mutating func showNote(
            _ id: LampReaderNoteLink, generation: Int, translationId: String, showsCrossReferences: Bool
        ) -> Bool {
            guard generation == loadGeneration,
                  let note = passage(for: translationId).openedNote(id, showsCrossReferences: showsCrossReferences)
            else { return false }
            shownNote = note
            return true
        }
    }

    /// Keep the live state and translation across the suspension. A newer
    /// navigation can retire this result while its marks are being read.
    /// `markRead` gets the plan's reading whose verses are now in, empty or
    /// not; a read that failed, or found the translation gone, leaves it to
    /// the next try.
    static func publish(
        _ result: VerseFetch.Read, generation: Int, navigation: Navigation,
        state: Binding<LoadState>, translationId: @autoclosure () -> String,
        currentVerseId: Int, highlightManager: HighlightManager,
        markRead: (String) -> Void = { _ in }
    ) async -> Bool {
        guard state.wrappedValue.isCurrent(generation), let fetch = state.wrappedValue.currentFetch else { return false }
        // The first frame of a passage includes its marks. Wait here,
        // before finish makes the new text visible, never in onAppear.
        if case let .passage(loaded, _, _) = result {
            var chapters: [HighlightManager.Chapter] = []
            switch navigation {
            case .plan, .inPlace:
                chapters = HighlightManager.chapters(of: loaded.verses)
            case .chapterOrRange where !loaded.verses.isEmpty:
                chapters = HighlightManager.chapters(of: loaded.verses)
            case let .chapterOrRange(action, target):
                let ref = action == LOADING_HISTORY ? target : nil
                let (_, chapter, book) = splitVerseId(ref ?? currentVerseId)
                chapters = [.init(book: book, chapter: chapter)]
            case .refresh:
                chapters = HighlightManager.chapters(of: loaded.verses)
            }
            let id = fetch.place.translationId
            // A refresh keeps the marks it has, unless the translation was
            // renamed, which retired them.
            if !navigation.isRefresh || !highlightManager.isShowing(id, chapters) {
                await highlightManager.loadHighlights(forChapters: chapters, translation: id) {
                    state.wrappedValue.isCurrent(generation) && LampExactID.same(translationId(), id)
                }
            }
        }
        let reading = state.wrappedValue.openingReading
        guard state.wrappedValue.finish(result, generation: generation, translationId: translationId()) else { return false }
        if case .passage(let loaded, _, _) = result, !loaded.translationIsAbsent, let reading { markRead(reading) }
        return true
    }

    private func markRead(_ reading: String) {
        if !UserDatabase.shared.isReadingCompleted(reading) {
            try? UserDatabase.shared.addCompletedReading(reading)
        }
        planReadIDs.insert(reading)
    }

    private func load(_ destination: VerseFetch?, navigation: Navigation, opening reading: String? = nil,
                      refreshTranslation: Bool = false) {
        let start = loadState.begin(destination, navigation: navigation, opening: reading)
        guard case let .read(fetch, generation) = start else {
            if case let .finish(action, target) = start {
                finishNavigation(loadingCase: action, targetVerseId: target)
            }
            return
        }
        if loadState.isNavigating { positionTracker.positions = [:] }
        verseSource.begin(translationID: fetch.place.translationId, refreshing: navigation.isRefresh)
        highlightManager.beginTranslation(fetch.place.translationId)
        Task {
            let result = await fetch.read(refreshTranslation: refreshTranslation)
            guard await Self.publish(result, generation: generation, navigation: navigation,
                                     state: $loadState, translationId: translationId,
                                     currentVerseId: currentVerseId, highlightManager: highlightManager,
                                     markRead: markRead) else { return }
            switch result {
            case .unavailable:
                verseSource.failed()
                uncoveredBook = nil
                return
            case let .removed(fallback, waiting, next):
                replaceTranslation(with: fallback, waitingFor: waiting, next: next, landing: fetch.navigationAfterRemoval(
                    to: next, pending: navigation, currentVerseId: currentVerseId, onScreen: verseOnScreen
                ), refreshing: navigation.isRefresh)
                return
            case let .passage(loaded, missing, translation):
                verseSource.publish(loaded, translationID: translationId)
                if let translation {
                    translationAbbreviation = translation.abbreviation
                    translationName = translation.name
                }
                uncoveredBook = missing
            }
            switch navigation {
            case .chapterOrRange(let loadingCase, let target):
                uncoveredBookIsPlanReading = false
                finishNavigation(loadingCase: loadingCase, targetVerseId: target)
            case .plan(let scrollToEnd, let verse):
                uncoveredBookIsPlanReading = true
                finishPlanReading(scrollToEnd: scrollToEnd, verse: verse)
            case .inPlace(let verse):
                if case .planReading = fetch { uncoveredBookIsPlanReading = true } else { uncoveredBookIsPlanReading = false }
                loadState.pendingScrollVerseId = verse.flatMap { fetch.takesIn($0) ? $0 : nil }
                isLoading = true
            case .refresh:
                break
            }
        }
    }

    /// Reads the same place in another translation, when the one shown has
    /// gone or the one waited for has arrived. `waiting`: what the window
    /// waits for from here on, if anything.
    private func replaceTranslation(
        with translation: TranslationModule, waitingFor waiting: String,
        next: VerseFetch, landing: Navigation, refreshing: Bool
    ) {
        if case .planReading = next {
            planSpeech.stop()
            scrollContainerId = UUID()
            switch landing {
            case .plan(_, .some), .inPlace: animateScroll = false
            default: break
            }
        } else if landing.isInPlace {
            animateScroll = false
        } else if refreshing, case .chapterOrRange(LOADING_HISTORY, _) = landing {
            animateScroll = false
        }
        translationAbbreviation = translation.abbreviation
        translationName = translation.name
        translationId = translation.id
        waitingTranslationId = waiting
        load(next, navigation: landing)
    }

    /// Reads this reader's passage again where the window's translation has
    /// changed around it. True if it had.
    @discardableResult private func showSceneTranslation() -> Bool {
        guard let replacement = Self.sceneMismatch(
            shown: translationId, state: loadState, verse: currentVerseId, onScreen: verseOnScreen, database: .shared
        ), let passage = replacement.passage else { return false }
        replaceTranslation(with: replacement.translation, waitingFor: waitingTranslationId,
                           next: passage.fetch, landing: passage.landing,
                           refreshing: loadState.reloadNavigation.isRefresh)
        return true
    }

    func loadVerses(loadingCase: String, targetVerseId: Int? = nil) {
        let (_, currentChapter, currentBook) = splitVerseId(currentVerseId)

        // Save current scroll position to history before navigating away
        // (skip for reading plan and history navigation)
        if !isHistoryNavigation && loadingCase != LOADING_READING {
            NavigationHistory.shared.updateCurrentPosition(to: currentVerseId)
        }

        // Resolve what to read. These are cheap metadata lookups; the verse text
        // itself is fetched on a background queue below.
        var fetch: VerseFetch?
        var opening: String?

        switch loadingCase {
        case LOADING_PREV_CHAPTER:
            let (newBook, newChapter) = getPreviousChapter(book: currentBook, chapter: currentChapter)
            fetch = .chapter(translationId: translationId, book: newBook, chapter: newChapter)

        case LOADING_NEXT_CHAPTER:
            let (newBook, newChapter) = getNextChapter(book: currentBook, chapter: currentChapter, translationId: translationId)
            fetch = .chapter(translationId: translationId, book: newBook, chapter: newChapter)

        case LOADING_PREV_BOOK:
            if let book = previousCoveredBook(before: currentBook, translationId: translationId) {
                fetch = .chapter(translationId: translationId, book: book, chapter: 1)
            }

        case LOADING_NEXT_BOOK:
            if let book = nextCoveredBook(after: currentBook, translationId: translationId) {
                fetch = .chapter(translationId: translationId, book: book, chapter: 1)
            }

        case LOADING_READING:
            // The index can outrun the readings when a plan or date changes
            if let readings = readingMetaData, readings.indices.contains(currentReadingIndex) {
                let reading = readings[currentReadingIndex]
                fetch = .range(translationId: translationId, startRef: reading.sv, endRef: reading.ev)
                opening = reading.id
            }

        case LOADING_HISTORY:
            if let targetId = targetVerseId {
                let (_, targetChapter, targetBook) = splitVerseId(targetId)
                fetch = .chapter(translationId: translationId, book: targetBook, chapter: targetChapter)
            }

        case LOADING_CURRENT:
            fetch = .chapter(translationId: translationId, book: currentBook, chapter: currentChapter)

        default:
            break
        }

        load(fetch, navigation: .chapterOrRange(loadingCase, targetVerseId), opening: opening)
    }

    private func finishNavigation(loadingCase: String, targetVerseId: Int?) {
        // For history navigation, use the target verse (preserving scroll position)
        // Otherwise use the first verse of the new chapter
        if loadingCase == LOADING_HISTORY, let targetId = targetVerseId {
            currentVerseId = targetId
            // animateScroll is set by caller (onChange handler)
            // Set loadState.pendingScrollVerseId - the onPositionsCalculated callback will
            // trigger the scroll when verse positions are ready
            loadState.pendingScrollVerseId = targetId
        } else if let firstVerse = verses.first {
            currentVerseId = firstVerse.ref
            loadState.pendingScrollVerseId = nil
        }

        // Record navigation in history (skip for reading plan and history navigation)
        if !isHistoryNavigation && loadingCase != LOADING_READING {
            NavigationHistory.shared.recordNavigation(to: currentVerseId, isHistoryNavigation: false)
        }

        isLoading = true
        isHistoryNavigation = false
    }

    /// The book before this one that the translation has, if any. Steps
    /// skip what it lacks, as the Brenton Septuagint's New Testament.
    private func previousCoveredBook(before book: Int, translationId: String) -> Int? {
        TranslationDatabase.shared.coveredBooks(translationId: translationId).last { $0 < book }
    }

    /// The book after this one that the translation has, if any.
    private func nextCoveredBook(after book: Int, translationId: String) -> Int? {
        TranslationDatabase.shared.coveredBooks(translationId: translationId).first { $0 > book }
    }

    /// Get the previous chapter (handles book boundaries)
    private func getPreviousChapter(book: Int, chapter: Int) -> (book: Int, chapter: Int) {
        if chapter > 1 {
            return (book, chapter - 1)
        } else if let prevBook = previousCoveredBook(before: book, translationId: translationId) {
            // Go to last chapter of previous book
            let lastChapter = TranslationDatabase.shared.chapterCounts(translationId: translationId)[prevBook] ?? 1
            return (prevBook, lastChapter)
        }
        return (book, chapter)  // Already at beginning
    }

    /// Get the next chapter (handles book boundaries)
    private func getNextChapter(book: Int, chapter: Int, translationId: String) -> (book: Int, chapter: Int) {
        let chapterCount = TranslationDatabase.shared.chapterCounts(translationId: translationId)[book] ?? 0
        if chapter < chapterCount {
            return (book, chapter + 1)
        } else if let nextBook = nextCoveredBook(after: book, translationId: translationId) {
            // Go to first chapter of next book
            return (nextBook, 1)
        }
        return (book, chapter)  // Already at end
    }

    /// Check if there's a previous chapter available
    private func hasPreviousChapter(book: Int, chapter: Int) -> Bool {
        chapter > 1 || previousCoveredBook(before: book, translationId: translationId) != nil
    }

    /// Check if there's a next chapter available
    private func hasNextChapter(book: Int, chapter: Int) -> Bool {
        let chapterCount = TranslationDatabase.shared.chapterCounts(translationId: translationId)[book] ?? 0
        return chapter < chapterCount || nextCoveredBook(after: book, translationId: translationId) != nil
    }

    /// Get the label for the previous chapter (e.g., "Genesis 49")
    private var previousChapterLabel: String? {
        guard let firstVerse = verses.first,
              hasPreviousChapter(book: firstVerse.book, chapter: firstVerse.chapter) else {
            return nil
        }
        let (prevBook, prevChapter) = getPreviousChapter(book: firstVerse.book, chapter: firstVerse.chapter)
        let bookName = TranslationDatabase.shared.bookName(prevBook, translationId: translationId) ?? "Book \(prevBook)"
        return "\(bookName) \(prevChapter)"
    }

    /// Get the label for the next chapter (e.g., "Exodus 1")
    private var nextChapterLabel: String? {
        guard let firstVerse = verses.first,
              hasNextChapter(book: firstVerse.book, chapter: firstVerse.chapter) else {
            return nil
        }
        let (nextBook, nextChapter) = getNextChapter(book: firstVerse.book, chapter: firstVerse.chapter, translationId: translationId)
        let bookName = TranslationDatabase.shared.bookName(nextBook, translationId: translationId) ?? "Book \(nextBook)"
        return "\(bookName) \(nextChapter)"
    }

    /// Navigate to the previous chapter, scrolling to the end
    private func goToPreviousChapter() {
        // Reset pull progress immediately to hide sticky buttons
        pull.reset()

        guard let firstVerse = verses.first else { return }
        let (prevBook, prevChapter) = getPreviousChapter(book: firstVerse.book, chapter: firstVerse.chapter)

        // Don't navigate if already at beginning
        if prevBook == firstVerse.book && prevChapter == firstVerse.chapter {
            return
        }

        // Get the last verse of the previous chapter to scroll there
        let lastVerseRef = (try? TranslationDatabase.shared.getLastVerseRef(translationId: translationId, book: prevBook, chapter: prevChapter)) ?? (prevBook * 1000000 + prevChapter * 1000 + 1)

        // Use LOADING_HISTORY with targetVerseId to scroll to the last verse
        animateScroll = false
        loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: lastVerseRef)
    }

    /// Navigate to the next chapter, scrolling to the beginning
    private func goToNextChapter() {
        // Reset pull progress immediately to hide sticky buttons
        pull.reset()

        // Simply load next chapter - it scrolls to first verse by default
        loadVerses(loadingCase: LOADING_NEXT_CHAPTER)
    }

    // MARK: - Scroll-Trigger Navigation

    /// True when the reader is showing a plan's readings rather than free chapters.
    private var isPlanReadingMode: Bool {
        toolbarMode == .plan && plansWithReadings.indices.contains(selectedPlanIndex)
    }

    /// On the selected plan's last reading for the day, in plan mode.
    private var isOnLastPlanReading: Bool {
        isPlanReadingMode && planReadingIndex == currentPlanReadings.count - 1
    }

    /// Where reading on goes from a plan reading's last verse: the rest of
    /// its chapter, else the next chapter the translation has. With what the
    /// button says. Reads the database, so off the main thread.
    nonisolated static func continuation(after endVerseId: Int, translationId: String) -> (label: String, verseId: Int)? {
        let (verse, chapter, book) = splitVerseId(endVerseId)
        let database = TranslationDatabase.shared
        // By the verses the translation has, not their count: some leave
        // numbers out, so the count can stop short of the last verse.
        let verses = (try? database.getVerseNumbers(translationId: translationId, book: book, chapter: chapter)) ?? []
        if let nextVerse = verses.first(where: { $0 > verse }) {
            let name = database.bookName(book, translationId: translationId) ?? "Book \(book)"
            return ("Keep Reading from \(name) \(chapter):\(nextVerse)", book * 1_000_000 + chapter * 1000 + nextVerse)
        }
        let counts = database.chapterCounts(translationId: translationId)
        let next: (book: Int, chapter: Int)?
        if chapter < counts[book] ?? 0 {
            next = (book, chapter + 1)
        } else if let nextBook = counts.keys.filter({ $0 > book && (counts[$0] ?? 0) > 0 }).min() {
            next = (nextBook, 1)
        } else {
            next = nil
        }
        guard let next else { return nil }
        let name = database.bookName(next.book, translationId: translationId) ?? "Book \(next.book)"
        let firstVerse = ((try? database.getVerseNumbers(
            translationId: translationId, book: next.book, chapter: next.chapter
        )) ?? []).first ?? 1
        return ("Keep Reading in \(name) \(next.chapter)", next.book * 1_000_000 + next.chapter * 1000 + firstVerse)
    }

    /// Readings of the currently selected plan, empty outside plan mode.
    private var currentPlanReadings: [ReadingMetaData] {
        guard isPlanReadingMode else { return [] }
        return plansWithReadings[selectedPlanIndex].readings
    }

    private var currentPlanReading: ReadingMetaData? {
        guard isPlanReadingMode,
              currentPlanReadings.indices.contains(planReadingIndex) else { return nil }
        return currentPlanReadings[planReadingIndex]
    }

    /// Identity of the passage read-aloud speaks. Cheap enough for the body to
    /// compute every pass; the spoken text itself is not — see
    /// `rebuildPlanSpeechRequest`.
    private var planSpeechInputs: PlanSpeechInputs? {
        guard toolbarMode == .plan, let reading = currentPlanReading, !verses.isEmpty else { return nil }
        return PlanSpeechInputs(
            readingId: reading.id,
            readingDescription: reading.description,
            translationId: translationId,
            firstRef: verses.first?.ref ?? 0,
            lastRef: verses.last?.ref ?? 0,
            verseCount: verses.count
        )
    }

    /// Rebuild the spoken text off the main thread whenever the passage changes.
    ///
    /// This walks every verse and queries the bundled database for book names, so
    /// it can't live in a computed property the body reads: anything the reader
    /// redraws for would rebuild the entire reading.
    private func rebuildPlanSpeechRequest(for inputs: PlanSpeechInputs?) {
        guard let inputs else {
            // Never leave audio running for a passage that's gone — the transport is
            // keyed to the request and would vanish with it.
            planSpeech.stop()
            planSpeechRequest = nil
            return
        }

        let verses = self.verses
        let wpm = userSettings.planWpm
        DispatchQueue.global(qos: .userInitiated).async {
            let translation = try? TranslationDatabase.shared.getTranslation(id: inputs.translationId)
            let language = translation?.language
            let segments = ReaderSpeechTextBuilder.planReadingSegments(
                readingDescription: inputs.readingDescription,
                verses: verses,
                translationId: inputs.translationId,
                languageCode: language
            )
            let hasVoice = SpeechVoiceCatalog.hasVoice(for: language)
            let request = TextSpeechRequest(
                id: inputs.speechId,
                title: inputs.readingDescription,
                // The translation, not the plan: which words are being read matters
                // here, and the plan name is already on the reader's bottom bar.
                subtitle: translation?.abbreviation,
                segments: segments,
                languageCode: language,
                wordsPerMinute: wpm
            )
            DispatchQueue.main.async {
                // Drop the result if a newer passage has superseded this one
                guard inputs == planSpeechInputs else { return }
                guard !request.isEmpty else {
                    planSpeechRequest = nil
                    planSpeechUnavailableMessage = nil
                    return
                }
                guard hasVoice else {
                    // Better to say why than to read Greek with an English voice.
                    planSpeechRequest = nil
                    planSpeechUnavailableMessage = Self.noVoiceMessage(for: language)
                    return
                }
                planSpeechRequest = request
                planSpeechUnavailableMessage = nil
            }
        }
    }

    /// Verse to highlight as read-aloud speaks it, scoped to the request actually
    /// playing so a stale controller state can't light up the wrong verse.
    private var spokenVerseId: Int? {
        guard let planSpeechRequest, planSpeech.isActive(for: planSpeechRequest.id) else { return nil }
        return planSpeech.currentVerseId
    }

    /// Clearance from the bottom of the window to the top of the floating bottom
    /// bar. The bar is drawn by the navigation controller outside SwiftUI's safe
    /// area accounting — a `GeometryReader` here reports a bottom inset of zero —
    /// so the lift has to be stated rather than derived. Measured against the
    /// standard bottom bar; a taller one would need this raised.
    /// The bottom bar's contents: in the system's bottom toolbar, or beside a
    /// tool panel at the foot of the reader's own column.
    private var bottomBar: ReaderBottomBar {
        ReaderBottomBar(
            readingMetaData: $readingMetaData,
            date: $date,
            translationId: $translationId,
            translationAbbreviation: $translationAbbreviation,
            currentVerseId: $currentVerseId,
            showingSearch: $showingSearch,
            searchText: $bottomSearchText,
            toolbarMode: $toolbarMode,
            plansWithReadings: plansWithReadings,
            availableWidth: readerWidth,
            loadPrev: {
                loadVerses(loadingCase: LOADING_PREV_CHAPTER)
            },
            loadNext: {
                loadVerses(loadingCase: LOADING_NEXT_CHAPTER)
            },
            loadPrevBook: {
                loadVerses(loadingCase: LOADING_PREV_BOOK)
            },
            loadNextBook: {
                loadVerses(loadingCase: LOADING_NEXT_BOOK)
            },
            navigateToVerseId: { verseId in
                isHistoryNavigation = true
                animateScroll = false  // No animation for history navigation
                loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: verseId)
            }
        )
    }

    /// The bottom bar is put away in immersive mode, while the bars are
    /// collapsed by scrolling, and in plan mode, whose controls are in the
    /// title's sheet.
    private var bottomBarPutAway: Bool {
        toolbarsHidden || toolbarsCollapsed || toolbarMode == .plan
    }

    /// The bottom bar beside a tool panel. The system's bottom toolbar spans
    /// the window, panel and all, so there it sat off the reader's centre
    /// and over the panel's own controls, the writing editor's among them.
    /// Here it keeps to the reader's column, in the toolbar's glass.
    @ViewBuilder
    private var columnBottomBar: some View {
        if trailingPanelWidth > 0 && !bottomBarPutAway {
            ZStack(alignment: .bottom) {
                // The verses fade out under it, as the system's bar fades
                // what scrolls beneath it; without that they ran on through
                // the glass at full strength.
                LinearGradient(
                    stops: [
                        .init(color: LampTheme.readerBackground.opacity(0), location: 0),
                        .init(color: LampTheme.readerBackground.opacity(0.9), location: 0.55),
                        .init(color: LampTheme.readerBackground.opacity(0.95), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 110)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
                .opacity(columnBarLift > 21 ? 0 : 1)
                columnBottomBarCapsule
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// How far the column's bar rises: over the keyboard while its search has
    /// it, else to where the system's bar sits. The keyboard's frame reaches
    /// a margin above its keys, so the bar sits on the frame.
    private var columnBarLift: CGFloat {
        bottomSearchFocused && keyboardHeight > 0 ? keyboardHeight : 21
    }

    private var columnBottomBarCapsule: some View {
        Group {
            if #available(iOS 26.0, *) {
                columnBar
                    .padding(.horizontal, 8)
                    .frame(height: 44)
                    .glassEffect(.regular.interactive(), in: Capsule())
            } else {
                columnBar
                    .padding(.horizontal, 8)
                    .frame(height: 44)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            }
        }
        // Where the system's bar sits: the column ignores the bottom safe
        // area, so its inset is measured from the window's edge.
        .padding(.bottom, columnBarLift)
        .animation(.easeOut(duration: 0.25), value: columnBarLift)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = KeyboardFrame.inWindow(note) else { return }
            // Only a keyboard over where the bar rests lifts it, and only as
            // far as it reaches above the column's foot.
            let resting = CGRect(
                x: columnFrame.minX, y: columnFrame.maxY - 21 - 44,
                width: columnFrame.width, height: 21 + 44
            )
            keyboardHeight = frame.intersects(resting) ? max(0, columnFrame.maxY - frame.minY) : 0
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardHeight = 0
        }
    }

    /// The bar as laid out in the reader's column: as wide as the column
    /// allows, however narrow the panel leaves it.
    private var columnBar: ReaderBottomBar {
        var bar = bottomBar
        bar.minimumWidth = 0
        bar.searchFocused = $bottomSearchFocused
        return bar
    }

    private static let bottomBarClearance: CGFloat = 94

    /// How much of the passage the floating bottom bar covers. Measured from the
    /// view hierarchy: its container runs from y=788 to the bottom of an 874pt
    /// window. Unlike the navigation bar it contributes nothing to
    /// `adjustedContentInset`, so nothing can derive this. The tool panel, which
    /// runs on beneath the bar in a split, keeps its empty states clear of it.
    static let bottomBarObscuredHeight: CGFloat = 86

    /// Drops the button onto the row the bottom bar occupied, so collapsing moves
    /// it into the vacated space rather than leaving it hovering mid-page.
    /// Measured from the same layout as `bottomBarClearance`.
    private static let collapsedBarClearance: CGFloat = 36

    /// Kept out of the reader's body expression, which is already at the
    /// type-checker's limit — inlining even this much tips it over.
    @ViewBuilder
    private var floatingSpeechButton: some View {
        if isPlanSpeechActive && !toolbarsHidden {
            GeometryReader { proxy in
                SpeechFloatingButton(
                    controller: planSpeech,
                    onOpenTransport: { showingSpeechTransport = true }
                )
                // Measured from the window's bottom edge, deliberately ignoring
                // `safeAreaInsets.bottom`. This overlay spans the raw window and
                // reports a zero bottom inset while the bar is up, but once the bar
                // goes the home indicator becomes that inset — so including it made
                // the button drop on our animation and then hop back up on
                // SwiftUI's, which read as an overshoot. Both clearances already
                // account for the safe area.
                .position(
                    x: proxy.size.width / 2,
                    y: proxy.size.height - SpeechFloatingButton.diameter / 2
                        - (toolbarsHidden || toolbarsCollapsed
                           ? Self.collapsedBarClearance
                           : Self.bottomBarClearance)
                )
            }
            .transition(.scale.combined(with: .opacity))
        }
    }

    /// Whether this reading is the one being spoken — gates the floating transport
    /// so it can't linger over a passage the audio has moved on from.
    private var isPlanSpeechActive: Bool {
        guard let planSpeechRequest else { return false }
        return planSpeech.isActive(for: planSpeechRequest.id)
    }

    /// Keep the spoken verse on screen without fighting the reader: stay out of the
    /// way while they're scrolling, and only move when the verse has actually left
    /// the viewport.
    private func followSpokenVerse(_ verseId: Int) {
        guard readAloudFollowsText, !isScrolling, !isProgrammaticScroll else { return }
        guard let y = positionTracker.positions[verseId] else { return }
        guard let scrollView = verseSource.scrollView else { return }

        // The top bar is in `adjustedContentInset` (116pt, measured), but the
        // bottom bar floats over the content and contributes nothing to it — a
        // verse can sit well inside the scroll view's insets and still be entirely
        // hidden behind it. Its height has to be stated, and drops to zero once
        // the bar is collapsed.
        let bottomObscured = (toolbarsHidden || toolbarsCollapsed)
            ? scrollView.adjustedContentInset.bottom
            : max(scrollView.adjustedContentInset.bottom, Self.bottomBarObscuredHeight)

        let visibleTop = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height - bottomObscured

        // The whole verse has to be visible, not just the point it starts at.
        // Testing the start alone leaves a verse that begins just above the bottom
        // edge sitting there with its body off-screen, which is the state this is
        // supposed to prevent. The next verse's start is where this one ends.
        let verseTop = y + textTop
        let verseBottom = positionTracker.positions.values.filter { $0 > y }.min().map { $0 + textTop }

        let trigger: CGFloat = 24
        let needsScroll: Bool
        if let verseBottom, verseBottom - verseTop < visibleBottom - visibleTop {
            needsScroll = verseTop < visibleTop + trigger || verseBottom > visibleBottom - trigger
        } else {
            // Taller than the viewport, or the last verse with nothing after it to
            // measure against: keeping its start in view is the best available.
            needsScroll = verseTop < visibleTop + trigger || verseTop > visibleBottom - trigger
        }
        guard needsScroll else { return }

        animateScroll = true
        // `scrollTo(anchor: .top)` lands at the safe-area top, which already
        // accounts for the navigation bar; this is the reading lead below it.
        loadState.scrollTargetY = max(0, verseTop - 80)
    }

    /// The `loadState.scrollTargetY` that brings a verse to the top of the reader. Verse
    /// positions count from the top of the text, which sits below the
    /// previous-chapter button; and the top is where linked scrolling reads the
    /// current verse from, so the tool panel follows to the verse asked for
    /// rather than the one before it.
    private func scrollTarget(forVerseAt y: CGFloat) -> CGFloat {
        Self.scrollTarget(forVerseAt: y, textTop: textTop)
    }

    static func scrollTarget(forVerseAt y: CGFloat, textTop: CGFloat) -> CGFloat {
        // The first verse's lead-in is the chapter's start: go to the very top,
        // previous-chapter button and all, rather than leave that button
        // tucked under the header, where its label showed through the glass.
        guard y > 0 else { return 0 }
        return max(0, y + textTop)
    }

    /// Where this reader's own text starts in what it scrolls in.
    private var textTop: CGFloat {
        verseSource.scrollView.map { ScrollSyncCoordinator.textTop(of: positionTracker.textView, in: $0) } ?? 0
    }

    /// The verse at this reader's own reading line.
    private var verseOnScreen: Int? {
        verseSource.scrollView.flatMap {
            ReaderReadingLine(positions: positionTracker.positions).verse(in: $0, textTop: textTop)
        }
    }

    static func noVoiceMessage(for languageCode: String?) -> String {
        let howToFix = "Add one in \(SpeechVoiceCatalog.voicesSettingsPath)."
        guard let language = SpeechVoiceCatalog.languageName(for: languageCode) else {
            return "No speech voice is installed for this text. \(howToFix)"
        }
        return "No \(language) voice is installed, so this can't be read aloud. \(howToFix)"
    }

    /// Where the top/bottom scroll affordance goes. In plan mode it steps through
    /// the selected plan's readings; otherwise through chapters. `nil` means
    /// there's nowhere to go and the affordance is hidden.
    private struct ReaderNavTarget {
        let label: String?
        let action: () -> Void
    }

    private var previousNavTarget: ReaderNavTarget? {
        if isPlanReadingMode {
            // Deliberately not gated on loaded verses: if a reading fails to load,
            // navigation has to stay available or there's no way out.
            let target = planReadingIndex - 1
            guard currentPlanReadings.indices.contains(target) else { return nil }
            return ReaderNavTarget(
                label: currentPlanReadings[target].description,
                // Mirrors chapter navigation: pulling back lands at the end of
                // the previous unit, not its start.
                action: { goToPlanReading(at: target, scrollToEnd: true) }
            )
        }
        guard readingMetaData == nil, let firstVerse = verses.first,
              hasPreviousChapter(book: firstVerse.book, chapter: firstVerse.chapter) else {
            return nil
        }
        return ReaderNavTarget(label: previousChapterLabel, action: goToPreviousChapter)
    }

    private var nextNavTarget: ReaderNavTarget? {
        if isPlanReadingMode {
            let target = planReadingIndex + 1
            guard currentPlanReadings.indices.contains(target) else { return nil }
            return ReaderNavTarget(
                label: currentPlanReadings[target].description,
                action: { goToPlanReading(at: target, scrollToEnd: false) }
            )
        }
        guard readingMetaData == nil, let firstVerse = verses.first,
              hasNextChapter(book: firstVerse.book, chapter: firstVerse.chapter) else {
            return nil
        }
        return ReaderNavTarget(label: nextChapterLabel, action: goToNextChapter)
    }

    /// True when the verse already belongs to the plan reading on screen, meaning
    /// it's part of the loaded content and needs no fetch.
    private func isWithinCurrentPlanReading(_ verseId: Int) -> Bool {
        guard isPlanReadingMode,
              currentPlanReadings.indices.contains(planReadingIndex) else { return false }
        let reading = currentPlanReadings[planReadingIndex]
        return verseId >= reading.sv && verseId <= reading.ev
    }

    /// Plan-mode counterpart to `goToPreviousChapter` / `goToNextChapter`.
    private func goToPlanReading(at index: Int, scrollToEnd: Bool) {
        // Reset pull progress immediately to hide sticky buttons
        pull.reset()

        animateScroll = false
        loadPlanReading(at: index, scrollToEnd: scrollToEnd)
    }

    private func openQuizSheet() {
        planSpeech.stop()
        showingQuizSheet = true
    }

    var body: some View {
        // Always inside the screen that pushed it: Today's stack or a
        // book's. A NavigationStack of its own here would take that pushed
        // screen away as it appeared.
        Group {
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        ZStack(alignment: .topLeading) {
                            // UIKit scroll spy for real-time scroll sync
                            ReaderScrollSpy(
                            verseSource: verseSource,
                            versePositions: positionTracker.positions,
                            textView: positionTracker.textView,
                            onVerseIdChange: { (verseId: Int) -> Void in
                                // Avoid expensive SwiftUI scroll geometry tracking; instead update
                                // verse state on a trailing debounce.
                                guard !isProgrammaticScroll else { return }

                                // If the other panel is in control and we aren't being actively dragged, yield
                                if !isUserDragging && scrollOrigin == .toolPanel {
                                    return
                                }

                                // Enforce our claim
                                if scrollOrigin != .bible {
                                    scrollOrigin = .bible
                                }
                            },
                            onUserScrollEndedAtVerseId: { (verseId: Int) -> Void in
                                // Commit verse state only after user scrolling settles.
                                commitVisibleVerseIfNeeded(verseId)
                            },
                            onScrollFullyStopped: { () -> Void in
                                // Re-enable text interactions when scroll completely stops
                                isScrolling = false
                            },
                            onPullToLoadPrevious: {
                                // Pull at top - previous reading in plan mode, else previous chapter
                                previousNavTarget?.action()
                            },
                            onPullToLoadNext: {
                                // Pull at bottom - next reading in plan mode, else next chapter
                                nextNavTarget?.action()
                            },
                            onPullProgressTop: { progress in
                                if pull.top != progress { pull.top = progress }
                            },
                            onPullProgressBottom: { progress in
                                if pull.bottom != progress { pull.bottom = progress }
                            },
                            onToolbarCollapseChange: { collapsed in
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    toolbarsCollapsed = collapsed
                                }
                            },
                            toolbarsCollapsed: toolbarsCollapsed
                        )
                            .frame(width: 1, height: 1)

                        VStack(spacing: 0) {
                            Color.clear
                                .frame(height: 1)
                                .id("top")

                            // Previous button - previous reading in plan mode, else previous chapter
                            if let previousNavTarget {
                                PulledNavigationButton(
                                    direction: .previous,
                                    pull: pull,
                                    label: previousNavTarget.label,
                                    action: previousNavTarget.action
                                )
                                .padding(.bottom, 6)
                            }

                            ChapterTextView(
                                verses: Array(verses),
                                headings: passage.headings,
                                fontSize: CGFloat(userSettings.readerFontSize),
                                typeface: LampProseTypeface(rawValue: readerTypeface) ?? .serif,
                                lineSpacingChoice: CGFloat(LampTextScale.readerLineSpacing.clamped(readerLineSpacing)),
                                bookName: bookName,
                                translationId: translationId,
                                chapter: chapterNumber,
                                showBookTitle: showBookTitle,
                                showStrongsHints: showStrongsHints,
                                highlightsByVerse: highlightManager.highlightsHidden ? [:] : highlightManager.highlightsByVerse,
                                highlightManager: highlightManager,
                                onAddNote: { (verse: TranslationVerse) -> Void in
                                    onVerseAction?(verse.ref, .addNote)
                                },
                                onShowStrongs: { lookup in
                                    readerLexicon.open(lookup) { sheetWord = lookup }
                                },
                                onSearchText: { (text: String) -> Void in
                                    bottomSearchText = text
                                    showingSearch = true
                                },
                                onEditTheme: { setId, color, style in
                                    themeEdit = highlightManager.themeEdit(setId: setId, color: color, style: style)
                                },
                                scrollToVerseId: $internalScrollToVerseId,
                                positionTracker: positionTracker,
                                onScrollToPosition: { (yPosition: CGFloat) -> Void in
                                    loadState.scrollTargetY = yPosition
                                },
                                onPositionsCalculated: { (_: [Int: CGFloat]) -> Void in
                                    // Signal that positions were calculated - onChange handler will check loadState.pendingScrollVerseId
                                    positionsVersion += 1
                                },
                                isUserScrolling: isScrolling,
                                spokenVerseId: spokenVerseId,
                                contentGeneration: loadState.contentGeneration,
                                markers: passage.markers,
                                showsCrossReferenceMarkers: showsCrossReferenceMarkers,
                                onShowNote: { [generation = loadState.contentGeneration] id in
                                    loadState.showNote(id, generation: generation, translationId: translationId,
                                                       showsCrossReferences: showsCrossReferenceMarkers)
                                },
                                onSelectVerse: { verseSource.selected = $0 },
                                onPlainTap: {
                                    verseSource.selected = nil
                                    hideToolbars()
                                }
                            )
                            .id("chapter_\(chapterNumber)_\(translationId)")
                            .opacity(loadState.isNavigating ? 0 : 1)

                            // Quiz card - shown in plan mode when quiz questions exist for this reading
                            if toolbarMode == .plan, quizModule != nil, !quizQuestions.isEmpty {
                                QuizCardView(
                                    questionCount: quizQuestions.count,
                                    onStart: openQuizSheet
                                )
                                .padding(.horizontal)
                                .padding(.top, 24)
                            }

                            // The day's other readings, either side of this
                            // one, named: on from a reading by a tap rather
                            // than a pull past its end (owner, Nov 2026).
                            // Shown when a reading fails to load too, as the
                            // pull is, or there would be no way on from it.
                            if isPlanReadingMode, currentPlanReadings.count > 1 {
                                PlanReadingStepper(
                                    previous: currentPlanReadings.indices.contains(planReadingIndex - 1)
                                        ? currentPlanReadings[planReadingIndex - 1].description : nil,
                                    next: currentPlanReadings.indices.contains(planReadingIndex + 1)
                                        ? currentPlanReadings[planReadingIndex + 1].description : nil,
                                    onPrevious: { goToPlanReading(at: planReadingIndex - 1, scrollToEnd: false) },
                                    onNext: { goToPlanReading(at: planReadingIndex + 1, scrollToEnd: false) }
                                )
                                .padding(.horizontal)
                                .padding(.top, 24)
                            }

                            // The day's last reading ends here rather than at
                            // nothing: back to the day, or on in the reader.
                            if isOnLastPlanReading, !verses.isEmpty {
                                PlanDoneCard(
                                    planName: plansWithReadings[selectedPlanIndex].name,
                                    continueLabel: planContinuation?.label,
                                    onDone: { dismiss() },
                                    onKeepReading: {
                                        if let target = planContinuation?.verseId {
                                            exitPlanMode(at: target)
                                        }
                                    }
                                )
                                .padding(.horizontal)
                                .padding(.top, 24)
                                .task(id: "\(currentPlanReading?.ev ?? 0)|\(translationId)") {
                                    guard let end = currentPlanReading?.ev else { return }
                                    let translation = translationId
                                    let next = await Task.detached(priority: .userInitiated) {
                                        Self.continuation(after: end, translationId: translation)
                                    }.value
                                    guard !Task.isCancelled else { return }
                                    planContinuation = next
                                }
                            }

                            // Next button (inline, hidden when sticky overlay shows)
                            if let nextNavTarget {
                                PulledNavigationButton(
                                    direction: .next,
                                    pull: pull,
                                    label: nextNavTarget.label,
                                    action: nextNavTarget.action,
                                    // In plan mode the stepper above names the next
                                    // reading; this stays, unseen at rest, for the
                                    // pull past the end to measure and draw.
                                    hiddenAtRest: bottomButtonAboveViewport || isPlanReadingMode,
                                    hiddenWhilePulled: true
                                )
                                .background(
                                    GeometryReader { buttonGeo in
                                        Color.clear.preference(
                                            key: BottomButtonMinYKey.self,
                                            value: buttonGeo.frame(in: .global).minY
                                        )
                                    }
                                )
                                .padding(.top, 16)
                            }

                            // Overscroll padding: allows last line to scroll to top for scroll-sync
                            Color.clear
                                .frame(height: max(0, geometry.size.height - 50))
                        }
                        // Hidden scroll target - VStack positions the anchor at targetY
                        if let targetY = loadState.scrollTargetY {
                            VStack(spacing: 0) {
                                Color.clear
                                    .frame(height: targetY)
                                Color.clear
                                    .frame(width: 1, height: 1)
                                    .id("scrollTarget")
                            }
                        }
                    }
                    // A firm edge under the header: with the soft one, the
                    // chapter's title showed ghosted through the controls.
                    .lampHardTopEdge()
                }
                .id(scrollContainerId)
                .onPreferenceChange(BottomButtonMinYKey.self) { minY in
                    // Button is above viewport if its top is above the safe area + space for content
                    let threshold = geometry.safeAreaInsets.top + 44
                    let isAbove = minY < threshold
                    if isAbove != bottomButtonAboveViewport {
                        bottomButtonAboveViewport = isAbove
                    }
                }
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { (_: DragGesture.Value) -> Void in
                            verseSource.clearSelection()
                            isUserDragging = true
                            isScrolling = true
                            // Immediate claim on interaction start
                            if scrollOrigin != .bible {
                                scrollOrigin = .bible
                            }
                        }
                        .onEnded { (_: DragGesture.Value) -> Void in
                            isUserDragging = false
                            // Keep isScrolling true - it will be cleared by onScrollFullyStopped
                            // when UIScrollView reports deceleration is complete
                        }
                )
                .onChange(of: initialScrollItem) {
                    guard initialScrollItem != nil else { return }
                    isProgrammaticScroll = true
                    scrollDebouncer.cancel()
                    proxy.scrollTo(initialScrollItem, anchor: UnitPoint(x: 0.5, y: 0.01))
                    // Reset flag after scroll settles
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        isProgrammaticScroll = false
                    }
                }
                // Only a finished load resets the scroll position. Back can
                // reveal the same container without loading any new text.
                .onChange(of: isLoading, initial: true) {
                    if isLoading {
                        // Block scroll detection during chapter load
                        isProgrammaticScroll = true
                        scrollDebouncer.cancel()
                        // Always scroll to top first to reset position
                        // The pending scroll will reposition after layout completes
                        proxy.scrollTo("top", anchor: .top)
                        isLoading = false

                        // SwiftUI can preserve the previous relative offset while the new
                        // content tree lays out. Force a second reset on the underlying
                        // UIScrollView after layout settles.
                        let container = scrollContainerId
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            guard container == scrollContainerId else { return }
                            proxy.scrollTo("top", anchor: .top)
                            // This reader's own: the one in use may be another window's.
                            if let scrollView = verseSource.scrollView {
                                let topOffset = -scrollView.adjustedContentInset.top
                                scrollView.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
                            }

                            if loadState.pendingScrollVerseId == nil && !loadState.isNavigating {
                                isProgrammaticScroll = false
                            }
                        }

                        // Fallback: use UIKit scroll after layout settles
                        if loadState.pendingScrollVerseId != nil {
                            Task { @MainActor in
                                // Wait for view to be added to window and laid out
                                try? await Task.sleep(nanoseconds: 100_000_000)  // 0.1s
                                await checkPendingScroll()
                            }
                        }
                    }
                }
                .onChange(of: currentReadingIndex) {
                    // Only load via LOADING_READING if readingMetaData exists (legacy path)
                    // Plan mode uses loadPlanReading instead via onPlanReadingChanged
                    if let readings = readingMetaData, readings.indices.contains(currentReadingIndex) {
                        loadVerses(loadingCase: LOADING_READING)
                    }
                }

                .onChange(of: verseSource.destination) {
                    guard let target = verseSource.destination else { return }
                    verseSource.destination = nil
                    openReference(target)
                }
                .onChange(of: requestScrollToVerseId) {
                    if let verseId = requestScrollToVerseId {
                        if ReaderNoteSheet.destination(
                            inPlanReading: isPlanReadingMode, withinReading: isWithinCurrentPlanReading(verseId)
                        ) == .leavePlan {
                            requestScrollToVerseId = nil
                            exitPlanMode(at: verseId)
                            return
                        }
                        isProgrammaticScroll = true // Ensure we flag this early
                        let (_, targetChapter, targetBook) = splitVerseId(verseId)
                        let (_, currentCh, currentBk) = splitVerseId(currentVerseId)
                        // Use the requested animation setting
                        animateScroll = requestScrollAnimated
                        // Check if target is in a different chapter. A plan reading
                        // can span chapters and already has those verses loaded, so
                        // a target inside it must scroll rather than reload —
                        // reloading swaps the reading for a single chapter and
                        // leaves the bottom toolbar pointing at the old reading.
                        // One outside it has left plan mode above.
                        if !isPlanReadingMode,
                           targetBook != currentBk || targetChapter != currentCh {
                            // Load the new chapter
                            loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: verseId)
                        } else {
                            // Same chapter, just scroll
                            var didScroll = false
                            verseSource.selected = nil
                            if let yPos = positionTracker.positions[verseId] {
                                verseSource.selected = verseId
                                loadState.scroll(to: verseId, at: scrollTarget(forVerseAt: yPos))
                                didScroll = true
                            } else if let nearest = Self.nearestVerse(to: verseId, in: positionTracker.positions) {
                                loadState.scroll(to: nearest.verse, at: scrollTarget(forVerseAt: nearest.y))
                                didScroll = true
                            }
                            // If scroll failed, still reset scrollOrigin to prevent it from getting stuck
                            if !didScroll {
                                isProgrammaticScroll = false
                                if scrollOrigin == .toolPanel {
                                    scrollOrigin = .none
                                }
                            }
                        }
                        requestScrollToVerseId = nil
                    }
                }
                .onChange(of: loadState.scrollTargetY) {
                    if let targetY = loadState.scrollTargetY {
                        // Block scroll detection during programmatic scroll
                        isProgrammaticScroll = true
                        scrollDebouncer.cancel()

                        // Generate a new ID for this scroll job
                        let jobId = UUID()
                        scrollCleanupId = jobId

                        // Small delay for anchor view to render
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            guard scrollCleanupId == jobId else { return }

                            if animateScroll {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("scrollTarget", anchor: .top)
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                    guard scrollCleanupId == jobId else { return }
                                    finishScroll()
                                }
                            } else {
                                proxy.scrollTo("scrollTarget", anchor: .top)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    guard scrollCleanupId == jobId else { return }
                                    animateScroll = true
                                    finishScroll()
                                }
                            }
                        }
                    }
                }
                .onChange(of: positionsVersion) {
                    // When positions are calculated, check if we have a pending scroll
                    guard let targetId = loadState.pendingScrollVerseId else { return }
                    let positions = positionTracker.positions

                    if let yPos = positions[targetId] {
                        // Exact match found
                        loadState.pendingScrollVerseId = nil
                        loadState.scrollTargetY = scrollTarget(forVerseAt: yPos)
                    } else if !positions.isEmpty {
                        // No exact match - find closest verse at or before target
                        let targetVerse = targetId % 1000
                        let targetChapterPrefix = targetId / 1000 * 1000

                        // Look for verses in the same chapter
                        let chapterPositions = positions.filter { ($0.key / 1000 * 1000) == targetChapterPrefix }
                        if let closestEntry = chapterPositions
                            .filter({ ($0.key % 1000) <= targetVerse })
                            .max(by: { $0.key < $1.key }) {
                            loadState.pendingScrollVerseId = nil
                            loadState.scrollTargetY = scrollTarget(forVerseAt: closestEntry.value)
                        }
                    }
                }
                } // ScrollViewReader

                // Sticky overlay for bottom button
                if let nextNavTarget {
                    if bottomButtonAboveViewport {
                        // Stick at top (below nav bar) when scrolled up past visible area
                        // Leave space at top for last line of content to show through
                        VStack(spacing: 0) {
                            Color.clear.frame(height: 44)  // Space for content
                            PulledNavigationButton(
                                direction: .next,
                                pull: pull,
                                label: nextNavTarget.label,
                                action: nextNavTarget.action
                            )
                            .background(LampTheme.readerBackground)
                            Spacer()
                        }
                    } else {
                        // Stick at bottom during overscroll
                        BottomPullOverlay(
                            pull: pull,
                            label: nextNavTarget.label,
                            action: nextNavTarget.action
                        )
                    }
                }
            } // GeometryReader
            // The page's own near black in dark, behind the text and under the bars.
            .background(LampTheme.readerBackground.ignoresSafeArea())
            // The toolbar is attached out here, past the GeometryReader's scope,
            // so the width its items need is carried across in state.
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                readerWidth = width
            }
            .overlay { uncoveredBookNotice }
            .overlay { floatingSpeechButton }
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isPlanSpeechActive)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                if trailingPanelWidth == 0 {
                    ReaderBottomToolbarView(bar: bottomBar)
                }
            }
            .lampSheet(isPresented: $showingSpeechTransport) {
                SpeechTransportSheet(controller: planSpeech, request: planSpeechRequest)
            }
            .lampSheet(isPresented: $showingBookPicker) {
                bookPickerSheet
            }
            .lampSheet(isPresented: $showingSearch, onDismiss: {
                bottomSearchText = ""
            }) {
                searchSheet
                    .environment(\.leaveStudySheet, StudySheetExit { showingSearch = false })
            }
            // The notes' All Highlights: Search, on every highlight
            .onReceive(SearchStateManager.shared.$showsAllHighlights) { asked in
                if asked { showingSearch = true }
            }
            .lampSheet(item: $sheetWord, onDismiss: {
                NotificationCenter.default.post(name: .lampLookedUpWordDismissed, object: readerLexicon.paneWordID)
            }) { lookup in
                lookup.view(translationID: translationId) { verseId in
                    requestScrollAnimated = false
                    requestScrollToVerseId = verseId
                }
                .presentationDetents([.medium, .large])
                // Opaque at every height: at medium a glass sheet let the
                // highlighted verses behind show through the definition.
                .presentationBackground(LampTheme.sheetBackground)
            }
            // A footnote's or cross-reference's note, as the lexicon is
            .lampSheet(item: $loadState.shownNote, onDismiss: {
                NotificationCenter.default.post(name: .lampLookedUpWordDismissed, object: nil)
            }) { note in
                ReaderNoteSheet(
                    note: note,
                    translationId: translationId,
                    onNavigateToVerse: { verseId in
                        loadState.shownNote = nil
                        openReference(verseId)
                    }
                )
                .environment(\.leaveStudySheet, StudySheetExit { loadState.shownNote = nil })
                .presentationDetents([.medium, .large])
                .presentationBackground(LampTheme.sheetBackground)
            }
            .lampSheet(isPresented: $showingQuizSheet, onDismiss: {
                // The sheet may have changed the age group preference; pick up
                // the matching questions for the inline quiz card.
                loadQuizForCurrentReading()
            }) {
                if let module = quizModule,
                   selectedPlanIndex >= 0,
                   selectedPlanIndex < plansWithReadings.count,
                   planReadingIndex >= 0,
                   planReadingIndex < plansWithReadings[selectedPlanIndex].readings.count {
                    let reading = plansWithReadings[selectedPlanIndex].readings[planReadingIndex]
                    let parts = reading.id.split(separator: "_")
                    let dayNum = parts.count >= 4 ? Int(parts[parts.count - 3]) ?? 0 : 0
                    QuizSheetView(
                        quizModule: module,
                        day: dayNum,
                        readingDescription: reading.description,
                        scope: .reading(sv: reading.sv, ev: reading.ev)
                    )
                    .id(LampExactID("\(dayNum):\(reading.sv):\(reading.ev):\(module.id)"))
                }
            }
            .lampSheet(item: $themeEdit) { edit in
                HighlightThemeEditorSheet(edit: edit, manager: highlightManager)
            }
            // Two separate ideas share these modifiers: `toolbarsHidden` is the
            // tap-driven immersive mode, which also takes the status bar;
            // `toolbarsCollapsed` is the lighter scroll-driven one. Either way
            // the bottom bar goes and the header shrinks to the title. The
            // header is the reader's own, in place of the navigation bar.
            // None in plan mode: the title's sheet has the plan's controls,
            // and the bar's own ways of moving about don't keep to a plan.
            .toolbar(bottomBarPutAway || trailingPanelWidth > 0 ? .hidden : .visible, for: .bottomBar)
            .toolbar(.hidden, for: .navigationBar)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { columnFrame = $0 }
            .overlay(alignment: .bottom) { columnBottomBar }
            .animation(.easeInOut(duration: 0.25), value: bottomBarPutAway)
            // Clear of a tool panel beside it, which lies over this side.
            // The header, attached after, keeps the full width, so it spans
            // the passage and the panel alike, expanded and collapsed; the
            // panel starts below it. A header drawn past the reader's own
            // edge instead took no taps there.
            .padding(.trailing, trailingPanelWidth)
            .readerHeaderBar {
                readerHeader
            }
            .statusBarHidden(toolbarsHidden)
        }
        .onChange(of: showStrongsHints, initial: true) { verseSource.showStrongsHints = showStrongsHints }
        .modifier(PlaceAfterNote(source: verseSource, place: { currentVerseId }, isReplaced: { [positions] in
            positions.contains { $0.navigator?.hasVerseLink(inPlaceOf: $0.page) == true }
        }, take: commitVisibleVerseIfNeeded) {
            currentVerseId = $0
            NavigationHistory.shared.updateCurrentPosition(to: $0)
        })
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { notice in
            let previous = translationId
            if let replacement = Self.sceneReplacement(
                of: .init(shown: previous, waiting: waitingTranslationId), preferred: userSettings.readerTranslationId,
                state: loadState, verse: currentVerseId, onScreen: verseOnScreen, database: .shared
            ) {
                let arrived = replacement.translation
                waitingTranslationId = replacement.scene.waiting
                if let passage = replacement.passage {
                    replaceTranslation(with: arrived, waitingFor: replacement.scene.waiting,
                                       next: passage.fetch, landing: passage.landing,
                                       refreshing: loadState.reloadNavigation.isRefresh)
                } else {
                    // Still opening, with no place yet: it opens in this one.
                    translationAbbreviation = arrived.abbreviation
                    translationName = arrived.name
                    translationId = arrived.id
                }
                return
            }
            guard !showSceneTranslation() else { return }
            let update = Self.sceneTranslationUpdate(
                restored: previous, preferred: userSettings.readerTranslationId, database: .shared
            )
            if let update { translationId = update }
            guard let fetch = loadState.currentFetch,
                  fetch.shouldReload(for: update == nil ? notice.object : nil, translationId: previous) else { return }
            load(update.map { fetch.renamed(to: $0) } ?? fetch,
                 navigation: loadState.reloadNavigation, refreshTranslation: true)
        }
        .onChange(of: translationId) { showSceneTranslation() }
        // SplitReaderView embeds this reader too. Present the failure once.
        .alert("Highlights", isPresented: Binding(
            get: { highlightManager.writeFailure != nil },
            set: { if !$0 { highlightManager.writeFailure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(highlightManager.writeFailure ?? "")
        }
        .onChange(of: studyNavigator?.pendingBible.map { LampExactID($0.translation.id) }) {
            if openedFor == date { applyPendingBible() }
        }
        .task(id: date) {
            let action = ReaderAppearance.action(openedFor: openedFor, date: date)
            if action == .resume {
                applyPendingBible()
                if toolbarMode == .plan { loadQuizForCurrentReading() }
                return
            }
            if action == .opening {
                if currentVerseId < 1_001_001 { currentVerseId = 1_001_001 }
                let restored = SceneTranslation(shown: translationId, waiting: waitingTranslationId)
                let initial = initialTranslationId
                let (opening, held, settings) = await Task.detached {
                    let settings = UserDatabase.shared.getSettings()
                    let scene = Self.openingTranslation(
                        restored: restored, preferred: settings.readerTranslationId, opening: initial, database: .shared
                    )
                    return (scene, try? TranslationDatabase.shared.getTranslation(id: scene.shown), settings)
                }.value
                guard !Task.isCancelled else { return }
                // What it waits for can have arrived while that was read.
                let scene = Self.sceneTranslation(
                    restored: opening, preferred: settings.readerTranslationId, database: .shared
                )
                let translation = scene == opening ? held : try? TranslationDatabase.shared.getTranslation(id: scene.shown)
                let id = scene.shown
                userSettings = settings
                translationId = id
                waitingTranslationId = scene.waiting
                translationAbbreviation = translation?.abbreviation ?? id
                translationName = translation?.name ?? id
            } else {
                planSpeech.stop()
                quizGeneration &+= 1
                quizModule = nil
                quizQuestions = []
                quizReadingKey = nil
            }
            guard await loadPlanReadings() else { return }
            openedFor = date
            if action == .opening {
                finishAppearing()
            } else if toolbarMode == .plan {
                if plansWithReadings.isEmpty {
                    toolbarMode = .search
                } else {
                    loadPlanReading(at: 0)
                }
            }
            applyPendingBible()
        }
        .onChange(of: toolbarMode) { _, newMode in
            if newMode == .plan {
                if !plansWithReadings.isEmpty {
                    // Switch to plan reading
                    loadPlanReading(at: planReadingIndex)
                } else {
                    // No plan readings available, switch back to search
                    toolbarMode = .search
                }
            } else if readingMetaData == nil {
                planSpeech.stop()
                // Back to the chapter view, at the verse the reader was on,
                // not the top of its chapter.
                animateScroll = false
                loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: currentVerseId)
            }
        }
        .onChange(of: planSpeechInputs, initial: true) { _, inputs in
            rebuildPlanSpeechRequest(for: inputs)
        }
        .onChange(of: spokenVerseId) { _, verseId in
            if let verseId {
                followSpokenVerse(verseId)
            }
        }
        .onDisappear {
            planSpeech.stop()
            // A load of the day's readings or of a quiz still out would land
            // on a reader no longer shown, and opening a reading marks it
            // read. An interrupted opening retries when the reader returns.
            planReadingsGeneration &+= 1
            quizGeneration &+= 1
            isPlanReadingsPending = false
        }
    }

    /// The part of opening that depends on the day's plan readings: the
    /// toolbar mode asked for, a deep link's translation and verse, and what
    /// to show first.
    private func finishAppearing() {
            let chosen = initialVerseId.flatMap {
                Self.planReading(at: $0, of: initialReading, in: plansWithReadings)
            }
            // Apply initial toolbar mode if provided (must be after loadPlanReadings)
            if let mode = requestedToolbarMode {
                if mode == .plan && !Self.opensInPlanMode(at: initialVerseId, of: initialReading, in: plansWithReadings) {
                    toolbarMode = .search  // Fall back to search
                } else {
                    toolbarMode = mode
                }
            }

            // Handle initial verse navigation (from deep links)
            if let verseId = initialVerseId {
                // If in plan mode, find and load the matching reading.
                if toolbarMode == .plan, let chosen {
                    selectedPlanIndex = chosen.plan
                    currentReadingIndex = chosen.reading
                    loadPlanReading(at: chosen.reading)
                    return
                }

                currentVerseId = verseId
                animateScroll = false
                loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: verseId)
                return
            }

            if readingMetaData != nil {
                initialScrollItem = "top"
                currentReadingIndex = 0
                loadVerses(loadingCase: LOADING_READING)
            } else if toolbarMode == .plan && !plansWithReadings.isEmpty {
                // Start in plan mode with first reading
                loadPlanReading(at: 0)
            } else if currentVerseId % 1000 > 1 {
                // Read goes back to the verse this scene was last on.
                animateScroll = false
                loadVerses(loadingCase: LOADING_HISTORY, targetVerseId: currentVerseId)
            } else {
                loadVerses(loadingCase: LOADING_CURRENT)
                // Always scroll to top since headers are now part of ChapterTextView
                initialScrollItem = "top"
            }
    }

    /// Where to go for a verse the passage doesn't have: the last before it in
    /// its own chapter, else the first there. Never another chapter, which a
    /// plan reading can hold too.
    nonisolated static func nearestVerse(to verse: Int, in positions: [Int: CGFloat]) -> (verse: Int, y: CGFloat)? {
        let chapter = positions.filter { $0.key / 1_000 == verse / 1_000 }
        let nearest = chapter.filter { $0.key <= verse }.max { $0.key < $1.key } ?? chapter.min { $0.key < $1.key }
        return nearest.map { ($0.key, $0.value) }
    }

    /// A scroll the reader asked for has ended. The verse it went to is the
    /// place now, as one scrolled to by hand is.
    private func finishScroll() {
        let verse = loadState.finishScroll()
        isProgrammaticScroll = false
        guard let verse, verse != currentVerseId else { return }
        currentVerseId = verse
        visibleVerseId = verse
        NavigationHistory.shared.updateCurrentPosition(to: verse)
    }

    private func commitVisibleVerseIfNeeded(_ verseId: Int) {
        // Commit verse state only after scroll settles.
        verseCommitDebouncer.debounce(delay: 0.12) {
            guard !isProgrammaticScroll else { return }
            // The verse belongs to content that's about to be replaced; committing
            // it can kick off a spurious chapter load that cancels the real one.
            // One outside the passage would reopen the reader somewhere else.
            guard loadState.isPlace(verseId, translationId: translationId) else { return }
            guard !verseSource.keepsPlace(currentVerseId, from: verseId) else { return }
            // Once the reader commits its position it supersedes any
            // reading line measured before a different reader took focus.
            verseSource.settled()
            guard verseId != currentVerseId else { return }

            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                currentVerseId = verseId
                visibleVerseId = verseId
            }

            NavigationHistory.shared.updateCurrentPosition(to: verseId)
        }
    }

    /// Checks for a pending scroll and performs it if positions are available
    @MainActor
    private func checkPendingScroll(retryCount: Int = 0) async {
        guard let targetId = loadState.pendingScrollVerseId else { return }

        let positions = positionTracker.positions

        // If positions aren't ready yet, wait and retry
        if positions.isEmpty && retryCount < 20 {
            try? await Task.sleep(nanoseconds: 50_000_000)  // 0.05s
            await checkPendingScroll(retryCount: retryCount + 1)
            return
        }

        // The coordinator scrolls the reader last opened. If that is another
        // window's, this one scrolls itself, below.
        let coordinator = ScrollSyncCoordinator.shared
        if coordinator.readerScrollView == nil || coordinator.readerScrollView === verseSource.scrollView {
            // Update the coordinator with latest positions before trying to scroll
            coordinator.readerTextView = positionTracker.textView
            if !positions.isEmpty {
                coordinator.updateReaderVersePositions(positions)
            }

            // Try to scroll using the UIKit-based ScrollSyncCoordinator
            if coordinator.scrollReaderToVerseId(targetId) {
                loadState.pendingScrollVerseId = nil
                return
            }
        }

        // If scroll view not ready yet, retry
        if verseSource.scrollView == nil && retryCount < 20 {
            try? await Task.sleep(nanoseconds: 50_000_000)  // 0.05s
            await checkPendingScroll(retryCount: retryCount + 1)
            return
        }

        // Final fallback - try SwiftUI scroll target
        if let yPos = positions[targetId] {
            loadState.pendingScrollVerseId = nil
            loadState.scrollTargetY = scrollTarget(forVerseAt: yPos)
        } else {
            // Try to find closest verse
            let targetVerse = targetId % 1000
            let targetChapterPrefix = targetId / 1000 * 1000
            let chapterPositions = positions.filter { ($0.key / 1000 * 1000) == targetChapterPrefix }
            if let closestEntry = chapterPositions
                .filter({ ($0.key % 1000) <= targetVerse })
                .max(by: { $0.key < $1.key }) {
                loadState.pendingScrollVerseId = nil
                loadState.scrollTargetY = scrollTarget(forVerseAt: closestEntry.value)
            }
        }
    }

    /// Loads today's readings from the user's selected plans, off the main
    /// actor: each reading's metadata is a few queries. Only the followed
    /// plans are built, as PlanView builds them, so they come from its cache.
    /// Returns false when a later load overtook this one, which then owns
    /// what follows.
    @discardableResult
    private func loadPlanReadings() async -> Bool {
        planReadingsGeneration &+= 1
        let generation = planReadingsGeneration
        isPlanReadingsPending = true
        let date = self.date
        let selection = userSettings
        let (built, read) = await Task.detached(priority: .userInitiated) {
            let settings = UserDatabase.shared.getSettings()
            let built = Self.plansWithReadings(date: date, selection: selection, settings: settings)
            let read = Set(built.flatMap(\.readings).map(\.id).filter {
                UserDatabase.shared.isReadingCompleted($0)
            })
            return (built, read)
        }.value
        guard !Task.isCancelled, generation == planReadingsGeneration else { return false }

        isPlanReadingsPending = false
        plansWithReadings = built
        planReadIDs = read
        // Reset indices, keeping selectedPlanIndex if still valid
        if selectedPlanIndex >= plansWithReadings.count {
            selectedPlanIndex = 0
        }
        planReadingIndex = 0
        currentReadingIndex = 0
        return true
    }

    /// Which of the day's readings to open for one chosen elsewhere: the very
    /// one or none, where it was named, else the first that starts at the
    /// verse. Plans can share a passage, and opening a reading marks it read,
    /// so one chosen from a plan never opens another's in its place.
    nonisolated static func planReading(
        at verse: Int, of link: PlanReadingLink?, in plans: [PlanWithReadings]
    ) -> (plan: Int, reading: Int)? {
        func isAsked(_ id: String?, _ held: String) -> Bool { id.map { LampExactID.same($0, held) } ?? true }
        for (index, plan) in plans.enumerated() where isAsked(link?.planID, plan.id) {
            if let reading = plan.readings.firstIndex(where: { $0.sv == verse && isAsked(link?.readingID, $0.id) }) {
                return (index, reading)
            }
        }
        return nil
    }

    /// Plan mode opens a reading, and so marks it read: only on a day with
    /// readings, and with a verse only where one of them was meant.
    nonisolated static func opensInPlanMode(at verse: Int?, of link: PlanReadingLink?, in plans: [PlanWithReadings]) -> Bool {
        guard let verse else { return !plans.isEmpty }
        return planReading(at: verse, of: link, in: plans) != nil
    }

    private nonisolated static func plansWithReadings(
        date: Date, selection: UserSettings, settings: UserSettings
    ) -> [PlanWithReadings] {
        let plans = ReadingPlanLibrary.allPlans().filter { selection.isPlanSelected($0.id) }
        return PlansMetaData(plans: plans, date: date, userSettings: settings).planMetaData
            .filter { !$0.readingMetaData.isEmpty }
            .map { PlanWithReadings(id: $0.id, name: $0.plan.name, readings: $0.readingMetaData) }
    }

    /// Loads verses for the specified plan reading index within the selected plan.
    /// `scrollToEnd` lands on the reading's last verse instead of its first, which
    /// is what backwards scroll-trigger navigation wants.
    private func loadPlanReading(at index: Int, scrollToEnd: Bool = false) {
        guard !isPlanReadingsPending,
              selectedPlanIndex >= 0 && selectedPlanIndex < plansWithReadings.count else { return }
        let planReadings = plansWithReadings[selectedPlanIndex].readings
        guard index >= 0 && index < planReadings.count else { return }

        planSpeech.stop()

        let reading = planReadings[index]
        // The quiz shown belongs to the reading being left: drop it now, as
        // the new one's is read only once the verses are in.
        if quizReadingKey != Self.quizKey(planId: plansWithReadings[selectedPlanIndex].id, readingId: reading.id) {
            quizGeneration &+= 1
            quizModule = nil
            quizQuestions = []
            quizReadingKey = nil
        }
        planReadingIndex = index
        // The bottom toolbar renders from currentReadingIndex, so keep the two in
        // step here rather than relying on callers to do it. Safe in plan mode:
        // the onChange handler for this only acts on the legacy readingMetaData
        // path, which is nil here.
        currentReadingIndex = index

        // Plan navigation swaps the content in-place, so clear any stale
        // positions and force the same scroll reset path used for chapter loads.
        scrollContainerId = UUID()

        // Update currentVerseId to the start of the reading so toolbar and tool pane update correctly
        currentVerseId = reading.sv
        visibleVerseId = reading.sv

        load(.planReading(translationId: translationId, startRef: reading.sv, endRef: reading.ev),
             navigation: .plan(scrollToEnd: scrollToEnd), opening: reading.id)
    }

    private func finishPlanReading(scrollToEnd: Bool, verse: Int?) {
        // `verse` is the place kept from another translation, which can
        // divide the text differently.
        let landing = scrollToEnd ? verses.last : verse.flatMap { verse in verses.dropFirst().last { $0.ref <= verse } }
        if let landing {
            currentVerseId = landing.ref
            visibleVerseId = landing.ref
            loadState.pendingScrollVerseId = landing.ref
        }

        isLoading = true
        loadQuizForCurrentReading()
    }

    /// Loads quiz questions for the current plan reading if a quiz module exists
    private func loadQuizForCurrentReading() {
        // Any earlier read in flight is superseded, even by a reading with no
        // quiz, which clears the card below.
        quizGeneration &+= 1
        let generation = quizGeneration
        guard toolbarMode == .plan,
              selectedPlanIndex >= 0,
              selectedPlanIndex < plansWithReadings.count else {
            quizModule = nil
            quizQuestions = []
            return
        }

        let plan = plansWithReadings[selectedPlanIndex]
        let readings = plan.readings
        guard planReadingIndex >= 0, planReadingIndex < readings.count else {
            quizModule = nil
            quizQuestions = []
            return
        }
        let reading = readings[planReadingIndex]

        // Extract dayNum from reading.id format: "{planId}_{dayNum}_{readingIndex}_{year}"
        let parts = reading.id.split(separator: "_")
        guard parts.count >= 4, let dayNum = Int(parts[parts.count - 3]) else {
            quizModule = nil
            quizQuestions = []
            return
        }

        let planId = plan.id
        let sv = reading.sv
        let ev = reading.ev
        let key = Self.quizKey(planId: planId, readingId: reading.id)
        if quizReadingKey != key {
            // Another reading's quiz mustn't open against this one's verses
            // while this one's is read.
            quizModule = nil
            quizQuestions = []
            quizReadingKey = key
        }
        // Several quiz queries, so off the main actor; the card shows when
        // they land, and a newer reading's quiz wins.
        Task {
            let found = await Task.detached(priority: .userInitiated) { () -> (QuizModule, [QuizQuestion])? in
                // The quiz sheet can change the preference while the reader is open.
                let ageGroup = UserDatabase.shared.getSettings().defaultQuizAgeGroup
                guard let module = (try? QuizReads.bundled.getQuizModulesForPlan(planId: planId))?.first
                    ?? (try? ModuleDatabase.shared.quizzes.getQuizModulesForPlan(planId: planId))?.first
                else { return nil }
                return (module, module.questionsForReading(day: dayNum, sv: sv, ev: ev, ageGroup: ageGroup))
            }.value
            guard generation == quizGeneration else { return }
            quizModule = found?.0
            quizQuestions = found?.1 ?? []
        }
    }

    private static func quizKey(planId: String, readingId: String) -> String {
        "\(planId)|\(readingId)"
    }
}

extension QuizModule {
    /// A bundled quiz takes precedence over an installed one with the same ID.
    func questionsForReading(day: Int, sv: Int, ev: Int, ageGroup: String) -> [QuizQuestion] {
        let bundled = (try? QuizReads.bundled.getQuizModule(id: id)) != nil
        let reads: QuizReads = bundled ? .bundled : ModuleDatabase.shared.quizzes
        return (try? reads.getQuizQuestionsForReading(
            moduleId: id, day: day, sv: sv, ev: ev, ageGroup: ageGroup
        )) ?? []
    }
}

// MARK: - Quiz Card View (inline after verses)

/// The end of the day's last plan reading: a word that the day is read, and
/// the two ways on, back to the day or into the ordinary reader.
struct PlanDoneCard: View {
    let planName: String
    let continueLabel: String?
    let onDone: () -> Void
    let onKeepReading: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title)
                .foregroundStyle(.accent)
            VStack(spacing: 3) {
                Text("End of the day\u{2019}s readings")
                    .font(.headline)
                Text(planName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Button(action: onDone) {
                    Text("Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                if let continueLabel {
                    Button(action: onKeepReading) {
                        Text(continueLabel).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Leaves plan mode")
                }
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

/// The readings either side of a plan reading, on one row at its foot: the
/// previous on the left, the next on the right, each named. The first reading
/// has only a next, the last only a previous, and that one has the row.
struct PlanReadingStepper: View {
    let previous: String?
    let next: String?
    let onPrevious: () -> Void
    let onNext: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let previous {
                step(.previous, label: previous, action: onPrevious)
            }
            if let next {
                step(.next, label: next, action: onNext)
            }
        }
        // Both halves as tall as the taller, when one name wraps.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ direction: ChapterNavigationDirection, label: String, action: @escaping () -> Void) -> some View {
        let isNext = direction == .next
        return Button(action: action) {
            HStack(spacing: 8) {
                if !isNext {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: isNext ? .trailing : .leading, spacing: 2) {
                    Text(isNext ? "Next Reading" : "Previous Reading")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    // One line, shrunk to fit before cut: wrapped, a
                    // reference broke as "1 Thessalonians" over "1-2".
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity, alignment: isNext ? .trailing : .leading)
                if isNext {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.accentColor.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isNext ? "Next reading: \(label)" : "Previous reading: \(label)")
    }
}

struct QuizCardView: View {
    let questionCount: Int
    let onStart: () -> Void

    var body: some View {
        Button(action: onStart) {
            HStack(spacing: 12) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Quiz Available")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    Text("\(questionCount) question\(questionCount == 1 ? "" : "s") about this reading")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color.accentColor.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Read Aloud Controls

/// Toolbar entry point for read-aloud, identical in the reader and the quiz so
/// one feature doesn't read as two.
///
/// Always rendered — disabled rather than removed when there's nothing to read —
/// so the items beside it never shift out from under a tap.
struct SpeechToolbarButton: View {
    let request: TextSpeechRequest?
    /// Set when read-aloud can't run for this passage. Shown on tap rather than
    /// leaving a dead control with no explanation.
    var unavailableMessage: String? = nil
    var controller: TextSpeechController
    /// Opens the full transport. Absent in contexts that don't offer one.
    var onOpenTransport: (() -> Void)? = nil
    @State private var showingUnavailable = false

    private var isPlaying: Bool {
        guard let request else { return false }
        return controller.isPlaying(for: request.id)
    }

    private var isActive: Bool {
        guard let request else { return false }
        return controller.isActive(for: request.id)
    }

    /// Where a transport exists it owns playback state, so this stays a stable way
    /// in rather than doubling as a play/pause toggle. Only the quiz, which has no
    /// transport, still toggles directly.
    private var opensTransport: Bool {
        onOpenTransport != nil
    }

    private var iconName: String {
        if opensTransport { return "speaker.wave.2" }
        if isPlaying { return "pause.fill" }
        if isActive { return "play.fill" }
        return "speaker.wave.2"
    }

    private var accessibilityLabel: String {
        if opensTransport { return "Read aloud controls" }
        if isPlaying { return "Pause reading aloud" }
        if isActive { return "Resume reading aloud" }
        return "Read aloud"
    }

    var body: some View {
        Button {
            if unavailableMessage != nil {
                showingUnavailable = true
            } else if opensTransport {
                onOpenTransport?()
            } else if let request {
                controller.toggle(request)
            }
        } label: {
            Image(systemName: iconName)
        }
        .disabled(request == nil && unavailableMessage == nil)
        .accessibilityLabel(accessibilityLabel)
        .alert("Can't Read Aloud", isPresented: $showingUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(unavailableMessage ?? "")
        }
    }
}

/// Floating play/pause button that rides above the bottom toolbar while
/// read-aloud is running, ringed by overall progress.
///
/// Its own view, and the only place `spokenFraction` is read on this screen, so
/// the per-word progress updates invalidate this button alone and never reach
/// the reader's text layout.
struct SpeechFloatingButton: View {
    var controller: TextSpeechController
    var onOpenTransport: () -> Void

    static let diameter: CGFloat = 48
    private var diameter: CGFloat { Self.diameter }
    private let ringWidth: CGFloat = 3

    /// Ring and glyph only — the surface behind them is supplied by `surface`, so
    /// the glass sits under the progress ring rather than over it.
    private var content: some View {
        ZStack {
            Circle()
                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: ringWidth)
            Circle()
                .inset(by: ringWidth / 2)
                .trim(from: 0, to: max(controller.spokenFraction, 0.001))
                .stroke(Color.primary, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.3), value: controller.spokenFraction)
            Image(systemName: controller.isPlayingAnything ? "pause.fill" : "play.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.primary)
        }
        .frame(width: diameter, height: diameter)
    }

    /// Liquid Glass where the OS has it; the app still ships to iOS 18, which
    /// falls back to a material and needs its own shadow to lift off the page.
    @ViewBuilder
    private var surface: some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content
                .background(.regularMaterial, in: Circle())
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
    }

    var body: some View {
        Button(action: { controller.isPlayingAnything ? controller.pause() : controller.resume() }) {
            surface
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .accessibilityLabel(controller.isPlayingAnything ? "Pause reading aloud" : "Resume reading aloud")
        .accessibilityValue("\(Int(controller.spokenFraction * 100)) percent")
        .accessibilityHint("Double tap and hold for more controls")
        .onLongPressGesture(perform: onOpenTransport)
    }
}

/// Full read-aloud transport: play/pause, verse skip, stop, and a scrubber.
struct SpeechTransportSheet: View {
    var controller: TextSpeechController
    /// Needed to *start* playback: the toolbar button only opens this sheet, so
    /// the first tap of play happens here.
    var request: TextSpeechRequest?
    @Environment(\.dismiss) private var dismiss

    /// Non-nil only while a drag is in flight, so the thumb follows the finger
    /// instead of the speech position.
    @State private var scrubFraction: Double?

    private var displayedFraction: Double {
        scrubFraction ?? controller.spokenFraction
    }

    /// Falls back to the request while idle, when the controller holds nothing.
    private var displayedTitle: String {
        controller.title.isEmpty ? (request?.title ?? "") : controller.title
    }

    private var displayedSubtitle: String? {
        controller.title.isEmpty ? request?.subtitle : controller.subtitle
    }

    private func togglePlayback() {
        guard let request else { return }
        controller.toggle(request)
    }

    /// Verse skip needs verses to step between — `skipVerse` compares verse tags,
    /// so without them the buttons do nothing and are hidden. The scrubber stays
    /// either way: seeking falls back to the chunk boundaries every request has.
    private var showsVerseSkip: Bool {
        request?.hasVerseStructure ?? false
    }

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 4) {
                Text(displayedTitle)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if let subtitle = displayedSubtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)

            VStack(spacing: 6) {
                SpeechScrubber(fraction: displayedFraction) { fraction, isCommitted in
                    if isCommitted {
                        scrubFraction = nil
                        controller.seek(toFraction: fraction)
                    } else {
                        scrubFraction = fraction
                    }
                }
                .frame(height: 28)

                HStack {
                    Text(timeLabel(for: displayedFraction))
                    Spacer()
                    Text("-" + timeLabel(for: 1 - displayedFraction))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 44) {
                if showsVerseSkip {
                    Button { controller.skipVerse(by: -1) } label: {
                        Image(systemName: "backward.fill").font(.title2)
                    }
                    .accessibilityLabel("Previous verse")
                }

                Button(action: togglePlayback) {
                    Image(systemName: controller.isPlayingAnything ? "pause.fill" : "play.fill")
                        .font(.system(size: 40))
                }
                .disabled(request == nil)
                .accessibilityLabel(controller.isPlayingAnything ? "Pause" : "Play")

                if showsVerseSkip {
                    Button { controller.skipVerse(by: 1) } label: {
                        Image(systemName: "forward.fill").font(.title2)
                    }
                    .accessibilityLabel("Next verse")
                }
            }
            .foregroundStyle(Color.primary)

            Button {
                controller.stop()
                dismiss()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.bordered)
            .tint(Color(UIColor.label))
            .disabled(controller.playbackState == .idle)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
        .presentationDetents([.height(320)])
        .presentationDragIndicator(.visible)
        // Close once playback finishes — but only on an actual transition, since
        // the sheet is now also the way to start, and so opens while idle.
        .onChange(of: controller.playbackState) { previous, state in
            if previous != .idle, state == .idle { dismiss() }
        }
    }

    private func timeLabel(for fraction: Double) -> String {
        let seconds = Int((controller.estimatedDuration * min(max(fraction, 0), 1)).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Scrubber that reports its fraction continuously while dragging and once on
/// release. Seeking speech is expensive — it tears down and rebuilds the
/// utterance queue — so only the release commits.
private struct SpeechScrubber: View {
    let fraction: Double
    let onChange: (Double, Bool) -> Void

    private let trackHeight: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let clamped = min(max(fraction, 0), 1)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.25))
                    .frame(height: trackHeight)
                // `Color(UIColor.label)`, not `Color.primary`: the latter is a
                // hierarchical style that blends with the sheet's vibrancy and
                // renders washed out. This needs a flat, opaque fill.
                Capsule()
                    .fill(Color(UIColor.label))
                    .frame(width: width * clamped, height: trackHeight)
                Circle()
                    .fill(Color(UIColor.label))
                    .frame(width: 20, height: 20)
                    .offset(x: width * clamped - 10)
            }
            .frame(height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { onChange(min(max($0.location.x / width, 0), 1), false) }
                    .onEnded { onChange(min(max($0.location.x / width, 0), 1), true) }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Int(fraction * 100)) percent")
        .accessibilityAdjustableAction { direction in
            let step = 0.05
            let target = direction == .increment ? fraction + step : fraction - step
            onChange(min(max(target, 0), 1), true)
        }
    }
}

private enum ReaderSpeechTextBuilder {
    /// One segment per verse (plus the reference and any chapter headings) so the
    /// reader can follow along with what's being spoken. Chapter headings are
    /// attributed to the verse that follows them, so following doesn't stall.
    ///
    /// The reading's description is English, and the request is spoken in the
    /// translation's language, so outside English the description is left
    /// out. A chapter is announced by the translation's own name for its book
    /// ("Génesis 1"). A translation outside English that gives only the
    /// English names is announced by the chapter's number alone, which every
    /// voice says in its own language, rather than "Romans 8" read by Spanish
    /// rules.
    static func planReadingSegments(
        readingDescription: String,
        verses: [TranslationVerse],
        translationId: String,
        languageCode: String?
    ) -> [TextSpeechSegment] {
        let speaksEnglishLabels = languageCode.map {
            $0.isEmpty || $0.lowercased().split(separator: "-").first == "en"
        } ?? true
        var parts: [TextSpeechSegment] = []
        let description = speaksEnglishLabels ? normalized(readingDescription) : ""
        if !description.isEmpty {
            parts.append(TextSpeechSegment(text: description))
        }

        var currentChapterKey: String?
        for verse in verses {
            let chapterKey = "\(verse.book)-\(verse.chapter)"
            if chapterKey != currentChapterKey {
                currentChapterKey = chapterKey
                let englishName = (try? BundledModuleDatabase.shared.getBook(id: verse.book))?.name
                let ownName = TranslationDatabase.shared.ownBookName(verse.book, translationId: translationId)
                let heading: String
                if speaksEnglishLabels {
                    heading = "\(ownName ?? englishName ?? "Book \(verse.book)") \(verse.chapter)"
                } else if let ownName, ownName != englishName {
                    heading = "\(ownName) \(verse.chapter)"
                } else {
                    heading = "\(verse.chapter)"
                }
                // A single-chapter reading is described as "Genesis 1" and its only
                // chapter heading is also "Genesis 1" — announcing both reads the
                // title twice. Multi-chapter readings don't collide.
                if heading != description {
                    parts.append(TextSpeechSegment(text: heading, verseId: verse.ref))
                }
            }

            let verseText = normalized(verse.text)
            if !verseText.isEmpty {
                parts.append(TextSpeechSegment(text: verseText, verseId: verse.ref))
            }
        }

        return parts
    }

    static func quizText(question: QuizQuestion, index: Int, count: Int, includeAnswer: Bool) -> String {
        var parts = [
            "Question \(index + 1) of \(count)",
            normalized(QuizTextParser.parse(question.questionJson).text)
        ].filter { !$0.isEmpty }

        if includeAnswer {
            let answer = normalized(QuizTextParser.parse(question.answerJson).text)
            if !answer.isEmpty {
                parts.append("Answer")
                parts.append(answer)
            }
        }

        return parts.joined(separator: "\n")
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// Shared with search, which shows a question's words.
enum QuizTextParser {
    /// Parse quiz text JSON into AnnotatedText; handles plain strings and annotated text objects.
    /// Normalizes crossref annotations to scripture so the renderer makes them tappable.
    static func parse(_ json: String) -> AnnotatedText {
        guard let data = json.data(using: .utf8) else {
            return AnnotatedText(text: json)
        }

        // Try as AnnotatedText (object with "text" and "annotations" keys)
        if var annotated = try? JSONDecoder().decode(AnnotatedText.self, from: data) {
            // Normalize crossref to scripture so the renderer treats them as tappable verse refs
            annotated.annotations = annotated.annotations?.map { annotation in
                if annotation.type == .crossref, annotation.data?.sv != nil {
                    var normalized = annotation
                    normalized.type = .scripture
                    return normalized
                }
                return annotation
            }
            return annotated
        }

        // Try as plain JSON string
        if let plainString = try? JSONDecoder().decode(String.self, from: data) {
            return AnnotatedText(text: plainString)
        }

        // Fallback: raw string
        return AnnotatedText(text: json)
    }
}

// MARK: - Selectable Quiz Text

/// Quiz text rendered in a non-editable `UITextView` so it gets native text
/// selection and the system callout menu (Look Up, Translate, Copy, Share).
/// SwiftUI's `Text` can't offer that alongside tappable links, which the quiz
/// needs for scripture references.
private struct SelectableQuizText: UIViewRepresentable {
    let attributedText: NSAttributedString
    let onLinkTap: (URL) -> Void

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
        textView.linkTextAttributes = [:]  // Use the attributes from the string
        textView.dataDetectorTypes = []
        textView.adjustsFontForContentSizeCategory = true
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        textView.delegate = context.coordinator
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.onLinkTap = onLinkTap

        guard !textView.attributedText.isEqual(to: attributedText) else { return }
        textView.attributedText = attributedText
        context.coordinator.cachedSize = nil
        textView.invalidateIntrinsicContentSize()
    }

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
        var onLinkTap: (URL) -> Void
        var cachedSize: CGSize?

        init(onLinkTap: @escaping (URL) -> Void) {
            self.onLinkTap = onLinkTap
        }

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            guard case let .link(url) = textItem.content else { return defaultAction }
            let handler = onLinkTap
            return UIAction(title: "") { _ in handler(url) }
        }

        func textView(
            _ textView: UITextView,
            menuConfigurationFor textItem: UITextItem,
            defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            // Suppress the link preview menu so a long press anywhere — including
            // on a scripture reference — falls through to text selection.
            nil
        }
    }
}

// MARK: - Quiz Sheet View

/// Until the preference resolves on first open, even the inline card's
/// questions may belong to a different group.
struct QuizSheetState {
    var requestedAgeGroup: String?
    private(set) var loadedGroup: String?
    private(set) var questions: [QuizQuestion] = []
    var currentIndex = 0
    var showAnswer = false

    var isLoading: Bool {
        loadedGroup == nil || (requestedAgeGroup != nil && requestedAgeGroup != loadedGroup)
    }

    var currentQuestion: QuizQuestion? {
        guard !isLoading, questions.indices.contains(currentIndex) else { return nil }
        return questions[currentIndex]
    }

    mutating func apply(_ list: [QuizQuestion], for group: String, stopSpeech: () -> Void) {
        guard loadedGroup != group || questions != list else { return }
        stopSpeech()
        currentIndex = 0
        showAnswer = false
        questions = list
        loadedGroup = group
    }
}

struct QuizSheetView: View {
    let quizModule: QuizModule
    let day: Int
    let readingDescription: String
    enum Scope {
        case reading(sv: Int, ev: Int)
        case library(days: [Int], selection: Binding<Int>, bundled: Bool)
    }
    let scope: Scope
    @State private var wordsPerMinute = Double(LampPreferenceDefaults.plansWordsPerMinute)
    @State private var translationID = ""
    @State private var quiz = QuizSheetState()
    @Environment(\.dismiss) private var dismiss
    @State private var previewState: PreviewSheetState? = nil
    @State private var speech = TextSpeechController()
    @State private var showingSpeechTransport = false
    @AppStorage("quizContextAmount") private var contextAmount: SearchContextAmount = .oneVerse
    @AppStorage("quizAlwaysShowAnswers") private var alwaysShowAnswers: Bool = false
    @State private var detent: PresentationDetent = .large
    /// The passages the question cites, set out under it so they can be
    /// weighed before the answer is shown; several turn as pages.
    @State private var passages: [QuizPassage] = []
    @State private var passagePage = 0
    /// More of the page lies below the fold: the cue to scroll shows. Taken
    /// as so until the page's end is reported on screen, which is reported
    /// only when it changes.
    @State private var moreBelow = true

    /// Whether this OS reports where the page ends (iOS 18); without it the
    /// cue is never shown.
    private static var tracksPageEnd: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// Answers are visible either because this question was revealed by tapping,
    /// or because the always-show preference is on.
    private var isAnswerVisible: Bool {
        alwaysShowAnswers || quiz.showAnswer
    }

    private var selectedAgeGroup: String {
        quiz.requestedAgeGroup ?? quiz.loadedGroup ?? ""
    }

    /// What read-aloud would speak right now. `nil` when there's nothing to read,
    /// which disables the control rather than removing it.
    ///
    /// The id folds in `isAnswerVisible` because revealing the answer changes the
    /// words, and the single source keeps the toolbar button and the stop action from
    /// ever disagreeing about which utterance is current.
    private var currentSpeechRequest: TextSpeechRequest? {
        guard let question = quiz.currentQuestion else { return nil }
        let text = ReaderSpeechTextBuilder.quizText(
            question: question,
            index: quiz.currentIndex,
            count: quiz.questions.count,
            includeAnswer: isAnswerVisible
        )
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return TextSpeechRequest(
            id: "quiz-\(quizModule.id)-\(day)-\(selectedAgeGroup)-\(question.id)-answer-\(isAnswerVisible)",
            title: "Question \(quiz.currentIndex + 1) of \(quiz.questions.count)",
            // Questions are worded differently per age group, so which one is being
            // read is part of identifying the passage, not just a picker setting.
            subtitle: selectedAgeGroupLabel.map { "\(readingDescription) · \($0)" } ?? readingDescription,
            text: text,
            languageCode: quizLanguageCode,
            wordsPerMinute: wordsPerMinute
        )
    }

    /// Human-readable name of the age group in play, for display rather than the
    /// raw id stored in settings.
    private var selectedAgeGroupLabel: String? {
        quizModule.ageGroups.first { $0.id == selectedAgeGroup }?.label
    }

    /// Whether the question on screen is the one being spoken. Moving between
    /// questions changes the request, so this also retires the button when the
    /// audio no longer matches what's displayed.
    private var isQuizSpeechActive: Bool {
        guard let currentSpeechRequest else { return false }
        return speech.isActive(for: currentSpeechRequest.id)
    }

    @ViewBuilder
    private var floatingSpeechButton: some View {
        if isQuizSpeechActive {
            SpeechFloatingButton(
                controller: speech,
                onOpenTransport: { showingSpeechTransport = true }
            )
            .padding(.bottom, 12)
            .transition(.scale.combined(with: .opacity))
        }
    }

    /// Quiz modules don't declare a language, so read them in the device's.
    private var quizLanguageCode: String {
        Locale.current.language.languageCode?.identifier ?? "en"
    }

    private var quizSpeechUnavailableMessage: String? {
        SpeechVoiceCatalog.hasVoice(for: quizLanguageCode)
            ? nil
            : ReaderView.noVoiceMessage(for: quizLanguageCode)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if case let .library(days, selection, _) = scope {
                    Picker("Day", selection: selection) {
                        ForEach(days, id: \.self) { day in Text("Day \(day)").tag(day) }
                    }
                    .pickerStyle(.menu)
                }
                if quiz.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if quiz.questions.isEmpty {
                    quizHeader(progressCount: 0)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    Spacer()
                    ContentUnavailableView {
                        Label("No Questions Here", systemImage: "questionmark.circle")
                    } description: {
                        Text("Try another age group from the menu above.")
                    }
                    Spacer()
                } else if let question = quiz.currentQuestion {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            quizHeader(progressCount: quiz.questions.count)

                            questionCard(for: question)

                            if isAnswerVisible {
                                answerCard(for: question)
                                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                            } else {
                                let cited = passages.filter { $0.questionID == question.id }
                                if !cited.isEmpty {
                                    passagePages(cited, question: question)
                                        .transition(.opacity)
                                }
                            }

                            // The end of the page: while it is out of sight,
                            // the cue to scroll shows.
                            Color.clear
                                .frame(height: 1)
                                .quizReportsVisible { visible in
                                    if moreBelow == visible { moreBelow = !visible }
                                }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                        .padding(.bottom, 28)
                        // Room for the floating button to scroll clear of, so the
                        // last of the answer isn't stuck underneath it. Only while
                        // it's on screen — otherwise it's dead space.
                        .padding(.bottom, isQuizSpeechActive ? SpeechFloatingButton.diameter + 24 : 0)
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isAnswerVisible)
                    }
                    .quizHardBottomEdge()
                    .task(id: question.id) { await loadPassages(for: question) }
                    // Anchored to the scroll area, which ends where the question
                    // navigation begins — so the button clears it without the
                    // measured offset the reader needs for its floating toolbar.
                    .overlay(alignment: .bottom) { floatingSpeechButton }
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isQuizSpeechActive)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        questionNavigation
                    }
                }
            }
            .background(LampTheme.groupedBackground.ignoresSafeArea())
            // The quiz's own voice: rounded, as a friendly tutor speaks, where
            // the text being studied keeps the reading serif.
            .fontDesign(.rounded)
            .sensoryFeedback(.success, trigger: quiz.showAnswer) { _, shown in shown }
            .navigationTitle("Quiz: \(readingDescription)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Quiz")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(readingDescription)
                            .font(.headline)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    // Stop lives in the transport and the menu, not here: a toolbar
                    // item that appears on playback shoves the menu sideways mid-tap.
                    SpeechToolbarButton(
                        request: currentSpeechRequest,
                        unavailableMessage: quizSpeechUnavailableMessage,
                        controller: speech,
                        onOpenTransport: { showingSpeechTransport = true }
                    )

                    Menu {
                        Toggle(isOn: $alwaysShowAnswers) {
                            Label("Always Show Answers", systemImage: "eye")
                        }

                        Menu {
                            Picker("Context", selection: $contextAmount) {
                                ForEach(SearchContextAmount.allCases, id: \.self) { amount in
                                    Text(amount.label).tag(amount)
                                }
                            }
                        } label: {
                            Label("Preview Context", systemImage: "rectangle.expand.vertical")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
            // A sheet presented from a sheet, which this view already relies on for
            // the passage preview below.
            .lampSheet(isPresented: $showingSpeechTransport) {
                SpeechTransportSheet(controller: speech, request: currentSpeechRequest)
            }
            .lampSheet(item: $previewState) { _ in
                PreviewSheet(
                    state: $previewState,
                    translationId: translationID,
                    contextAmount: contextAmount
                )
            }
            .task(id: quiz.requestedAgeGroup) {
                // Read the preference again on opening. A later picker choice
                // cancels this task and hides the previous group's questions.
                let group = quiz.requestedAgeGroup
                let preferences = Self.preferences
                let loaded = await Task.detached(priority: .userInitiated) { [quizModule, day, scope] in
                    let settings = preferences.sync { UserDatabase.shared.getSettings() }
                    var age = group ?? settings.defaultQuizAgeGroup
                    let questions: [QuizQuestion]
                    switch scope {
                    case .library(_, _, let bundled):
                        let source: QuizReads = bundled ? .bundled : ModuleDatabase.shared.quizzes
                        let groups = quizModule.ageGroups
                        if !groups.contains(where: { $0.id == age }), let first = groups.first {
                            age = first.id
                        }
                        questions = (try? source.questionsForDay(moduleId: quizModule.id, day: day, ageGroup: age)) ?? []
                    case .reading(let sv, let ev):
                        questions = quizModule.questionsForReading(day: day, sv: sv, ev: ev, ageGroup: age)
                    }
                    return (age, questions, settings.planWpm, settings.readerTranslation)
                }.value
                guard !Task.isCancelled, quiz.requestedAgeGroup == group else { return }
                wordsPerMinute = loaded.2
                translationID = loaded.3
                quiz.apply(loaded.1, for: loaded.0) { speech.stop() }
            }
            // Opened full height: a question and its answer need the room, and
            // the reading behind would only compete with them. Medium stays a
            // drag away for looking back at the text.
            .presentationDetents([.medium, .large], selection: $detent)
            .onChange(of: alwaysShowAnswers) {
                speech.stop()
            }
            .onDisappear {
                speech.stop()
            }
        }
    }

    // MARK: - Pieces

    /// Where the reader is in the quiz, with the steps back and ahead either
    /// side of it: moving between questions belongs with the progress, and
    /// the bottom keeps one action.
    @ViewBuilder
    private func quizHeader(progressCount: Int) -> some View {
        if progressCount > 0 {
            HStack(spacing: 10) {
                Button {
                    if quiz.currentIndex > 0 { goToQuestion(quiz.currentIndex - 1) }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(QuizStepButtonStyle())
                .disabled(quiz.currentIndex == 0)
                .accessibilityLabel("Previous Question")

                QuizProgressBar(count: progressCount, current: quiz.currentIndex)

                Button {
                    goToQuestion(quiz.currentIndex + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(QuizStepButtonStyle())
                .disabled(quiz.currentIndex >= progressCount - 1)
                .accessibilityLabel(isAnswerVisible ? "Next Question" : "Skip to Next Question")
            }
        } else if quizModule.ageGroups.count > 1 {
            ageGroupMenu
        }
    }

    /// The age groups as a menu: one labelled control that always shows the
    /// group in play, where a row of chips ran off the edge of the sheet.
    private var ageGroupMenu: some View {
        Menu {
            Picker("Questions For", selection: Binding(
                get: { selectedAgeGroup },
                set: { selectAgeGroup($0) }
            )) {
                ForEach(quizModule.ageGroups) { group in
                    Text(group.label).tag(group.id)
                }
            }
        } label: {
            LampMenuChip(title: selectedAgeGroupLabel ?? "Everyone", systemImage: "person.2.fill")
        }
        .accessibilityLabel("Questions for \(selectedAgeGroupLabel ?? "everyone")")
    }

    /// The question on its own card, under the kind of question it is. Once
    /// the answer is out it steps down a size, so the answer has the room.
    private func questionCard(for question: QuizQuestion) -> some View {
        VStack(alignment: .leading, spacing: isAnswerVisible ? 10 : 16) {
            HStack(spacing: 12) {
                if isAnswerVisible {
                    // With the answer out, the question's header steps down to
                    // a line, so the answer has the room.
                    Label {
                        Text("\(question.themeEnum?.rawValue.capitalized ?? "Question") · Question \(quiz.currentIndex + 1) of \(quiz.questions.count)")
                    } icon: {
                        Image(systemName: question.themeEnum.map(Self.symbol(for:)) ?? "questionmark")
                            .foregroundStyle(Color.accentColor)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(LampTheme.caption)
                } else {
                    QuizThemeTile(symbol: question.themeEnum.map(Self.symbol(for:)) ?? "questionmark")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(question.themeEnum?.rawValue.capitalized ?? "Question")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Color(uiColor: .label))
                        Text("Question \(quiz.currentIndex + 1) of \(quiz.questions.count)")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(LampTheme.caption)
                    }
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 8)
                // Who the questions are worded for, beside the question it words.
                if quizModule.ageGroups.count > 1 {
                    ageGroupMenu
                }
            }
            quizAnnotatedText(for: question.questionJson, style: isAnswerVisible ? .questionCompact : .question)
        }
        .padding(isAnswerVisible ? 16 : 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .quizCard(cornerRadius: LampTheme.Radius.panel)
    }

    /// The cited passages: one card, or several to swipe between with a
    /// pill for each below, as the dictionary's lexicons turn.
    @ViewBuilder
    private func passagePages(_ cited: [QuizPassage], question: QuizQuestion) -> some View {
        if cited.count == 1, let passage = cited.first {
            passageCard(passage, question: question)
        } else {
            VStack(spacing: 12) {
                // Every card the height of the tallest, laid out unseen, so
                // the page doesn't jump as they turn.
                ZStack {
                    ForEach(cited.indices, id: \.self) { index in
                        passageCard(cited[index], question: question)
                            .hidden()
                    }
                }
                .overlay {
                    TabView(selection: $passagePage) {
                        ForEach(cited.indices, id: \.self) { index in
                            passageCard(cited[index], question: question)
                                // Apart as they slide, edge to edge of the sheet.
                                .padding(.horizontal, 20)
                                .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .padding(.horizontal, -20)
                }

                // Pill page indicator
                HStack(spacing: 8) {
                    ForEach(cited.indices, id: \.self) { index in
                        Capsule()
                            .fill(passagePage == index ? Color.primary : Color.secondary)
                            .frame(width: passagePage == index ? 20 : 8, height: 8)
                            .animation(.easeInOut(duration: 0.2), value: passagePage)
                            .onTapGesture {
                                withAnimation {
                                    passagePage = index
                                }
                            }
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Passage \(passagePage + 1) of \(cited.count)")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: passagePage = min(passagePage + 1, cited.count - 1)
                    case .decrement: passagePage = max(passagePage - 1, 0)
                    @unknown default: break
                    }
                }
            }
        }
    }

    /// The cited verse, in the reading serif, to weigh before answering. A
    /// tap opens it in its context, as the reference in the question does.
    private func passageCard(_ passage: QuizPassage, question: QuizQuestion) -> some View {
        Button {
            guard let url = URL(string: "lampbible://quiz-ref/\(passage.sv)/\(passage.ev)") else { return }
            handleQuizURL(url, annotatedText: QuizTextParser.parse(question.questionJson))
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "book.closed.fill")
                        .font(.caption)
                    Text(passage.label)
                        .font(.footnote.weight(.bold))
                    Spacer(minLength: 8)
                    Text("Read in Context")
                        .font(.footnote.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                }
                .foregroundStyle(Color.lampLink)
                Text(passageText(passage))
                    .font(.system(.body, design: .serif))
                    .fontDesign(.serif)
                    .lineSpacing(5)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 16)
            .padding(.trailing, 18)
            .padding(.vertical, 16)
            // As tall as a page, when it is one; its own height otherwise.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .quizCard(cornerRadius: LampTheme.Radius.card)
            .overlay(alignment: .leading) {
                // A quotation's bar, as the reader sets off quoted scripture.
                Capsule()
                    .fill(LampTheme.caption.opacity(0.6))
                    .frame(width: 3)
                    .padding(.vertical, 14)
                    .padding(.leading, 6)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the verse in its context")
    }

    /// The verses as the reader sets them: small raised numbers, the cited
    /// verses in the text colour and the verse after them lighter.
    private func passageText(_ passage: QuizPassage) -> AttributedString {
        var result = AttributedString()
        for (index, verse) in passage.verses.enumerated() {
            var number = AttributedString((index > 0 ? " " : "") + "\(verse.number)\u{00A0}")
            number.font = .system(.caption2, design: .serif).weight(.semibold)
            number.baselineOffset = 5
            number.foregroundColor = LampTheme.verseNumber
            var body = AttributedString(verse.text)
            body.foregroundColor = verse.isCited ? LampTheme.readerText : LampTheme.caption
            result += number + body
        }
        // A cited range longer than shown is marked as going on.
        let lastShownCited = passage.verses.last(where: \.isCited).map { passage.sv / 1_000 * 1_000 + $0.number }
        if let lastShownCited, passage.ev > lastShownCited {
            result += AttributedString(" …")
        }
        return result
    }

    private func answerCard(for question: QuizQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text("Answer")
                    .foregroundStyle(Color(uiColor: .label))
            } icon: {
                Image(systemName: "lightbulb.fill")
                    .foregroundStyle(Color.accentColor)
            }
            .font(.subheadline.weight(.bold))
            quizAnnotatedText(for: question.answerJson, style: .answer)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .quizCard(cornerRadius: LampTheme.Radius.panel)
    }

    /// One action at a time, the width of the page: Show Answer, then Next
    /// Question (Done on the last). Stepping back or skipping ahead is up by
    /// the progress bar.
    private var questionNavigation: some View {
        let isLast = quiz.currentIndex >= quiz.questions.count - 1
        let showsMoreCue = Self.tracksPageEnd && isAnswerVisible && moreBelow
        return VStack(spacing: 10) {
            // The answer goes on below the fold: said here, in the bar, rather
            // than laid over the lines it is about.
            if showsMoreCue {
                Label("The answer continues below", systemImage: "arrow.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(LampTheme.caption)
                    .transition(.opacity)
            }
            primaryAction(isLast: isLast)
        }
        .animation(.easeOut(duration: 0.2), value: showsMoreCue)
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .background {
            LampTheme.groupedBackground
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) {
                    Rectangle().fill(LampTheme.hairline).frame(height: 1)
                }
        }
    }

    @ViewBuilder
    private func primaryAction(isLast: Bool) -> some View {
        Group {
            if isAnswerVisible {
                Button(action: advance) {
                    HStack(spacing: 6) {
                        Text(isLast ? "Done" : "Next Question")
                        if !isLast {
                            Image(systemName: "arrow.right")
                                .font(.body.weight(.bold))
                        }
                    }
                }
            } else {
                Button {
                    speech.stop()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        quiz.showAnswer = true
                    }
                } label: {
                    Text("Show Answer")
                }
            }
        }
        .buttonStyle(QuizPrimaryButtonStyle())
    }

    private func advance() {
        if quiz.currentIndex < quiz.questions.count - 1 {
            goToQuestion(quiz.currentIndex + 1)
        } else {
            dismiss()
        }
    }

    private func selectAgeGroup(_ id: String) {
        guard id != selectedAgeGroup else { return }
        speech.stop()
        quiz.requestedAgeGroup = id
        saveAgeGroupPreference(id)
    }

    /// The passages the question cites, in the order it cites them, each
    /// read from the reader's translation.
    private func loadPassages(for question: QuizQuestion) async {
        passagePage = 0
        let parsed = QuizTextParser.parse(question.questionJson)
        let text = parsed.text
        var seen = Set<[Int]>()
        let citations: [(sv: Int, ev: Int, label: String)] = (parsed.annotations ?? [])
            .filter { ($0.type == .scripture || $0.type == .crossref) && $0.data?.sv != nil }
            .sorted { $0.start < $1.start }
            .compactMap { annotation in
                guard let sv = annotation.data?.sv else { return nil }
                let ev = max(annotation.data?.ev ?? sv, sv)
                // A passage cited twice is set out once.
                guard seen.insert([sv, ev]).inserted else { return nil }
                var label = ""
                if let range = QuizText.range(of: annotation, in: text) {
                    label = String(text[range])
                }
                return (sv, ev, label)
            }
        let questionID = question.id
        let translationId = translationID
        let loaded = await Task.detached(priority: .userInitiated) {
            citations.compactMap { citation -> QuizPassage? in
                // Up to two cited verses, and the one after them as context,
                // set apart in a lighter tone. Verse ids count up within a
                // chapter, and a verse past the chapter's end simply isn't found.
                let lastCited = min(citation.ev, citation.sv + 1)
                let verses = (citation.sv...(lastCited + 1)).compactMap { ref -> QuizPassage.Verse? in
                    guard let text = (try? TranslationDatabase.shared.getVerse(translationId: translationId, ref: ref))?.text
                        .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                    return QuizPassage.Verse(number: ref % 1_000, text: text, isCited: ref <= lastCited)
                }
                guard verses.contains(where: \.isCited) else { return nil }
                return QuizPassage(
                    questionID: questionID,
                    label: citation.label.isEmpty ? "The Verse" : citation.label,
                    sv: citation.sv,
                    ev: citation.ev,
                    verses: verses
                )
            }
        }.value
        guard !Task.isCancelled else { return }
        passages = loaded
    }

    /// A symbol for each kind of question, drawn in the text's own grey: the
    /// kind is named beside it, so it needs no colour of its own.
    static func symbol(for theme: QuizTheme) -> String {
        switch theme {
        case .narrative: "book.pages"
        case .character: "person"
        case .doctrine: "building.columns"
        case .prophecy: "scroll"
        case .typology: "square.on.square"
        case .salvation: "heart"
        case .commandment: "list.bullet.rectangle"
        case .geography: "map"
        case .history: "clock"
        case .wisdom: "lightbulb"
        }
    }

    // MARK: - Annotated Text Rendering

    /// The question is set larger than its answer, as a prompt is.
    enum QuizTextStyle {
        case question, questionCompact, answer
    }

    @ViewBuilder
    private func quizAnnotatedText(for json: String, style: QuizTextStyle = .answer) -> some View {
        let parsed = QuizTextParser.parse(json)
        SelectableQuizText(
            attributedText: buildQuizAttributedString(from: parsed, style: style),
            onLinkTap: { url in
                handleQuizURL(url, annotatedText: parsed)
            }
        )
    }

    /// Build an NSAttributedString with tappable links for scripture annotations.
    /// UIKit-flavoured because the quiz text is rendered by a UITextView, which is
    /// what provides selection and the native callout menu.
    private func buildQuizAttributedString(from annotatedText: AnnotatedText, style: QuizTextStyle = .answer) -> NSAttributedString {
        // A long answer in short paragraphs: the space after every second
        // sentence becomes a line break. A swap of one character for one, so
        // the annotations' offsets still fall where they did.
        let text = Self.keepingReferencesTogether(
            style == .answer ? Self.paragraphed(annotatedText.text) : annotatedText.text,
            annotations: annotatedText.annotations ?? []
        )
        let paragraph = NSMutableParagraphStyle()
        let font: UIFont
        var leadFont: UIFont?
        switch style {
        case .question, .questionCompact:
            // The quiz's rounded voice, a prompt's weight.
            // Medium, not bold: five lines of heavy type read as a block.
            let size: CGFloat = style == .question ? 20 : 16
            let base = UIFont.systemFont(ofSize: size, weight: .medium)
            let rounded = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
            font = UIFontMetrics(forTextStyle: style == .question ? .title2 : .headline).scaledFont(for: rounded)
            paragraph.lineSpacing = style == .question ? 3 : 2
        case .answer:
            // Explanations are read, so they take the reading serif and its
            // leading; the first sentence, the gist, is set a weight heavier
            // so a long answer has somewhere to start.
            let metrics = UIFontMetrics(forTextStyle: .body)
            font = metrics.scaledFont(for: LampTheme.serif(size: 18))
            leadFont = metrics.scaledFont(for: LampTheme.serif(size: 18, weight: .semibold))
            paragraph.lineSpacing = max(0, font.pointSize * LampTheme.Scripture.leading - font.lineHeight)
            paragraph.paragraphSpacing = font.pointSize * 0.55
        }
        let result = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: style == .answer ? UIColor.lampReaderText : UIColor.label,
                .paragraphStyle: paragraph
            ]
        )
        if let leadFont, let lead = Self.firstSentenceRange(in: text) {
            result.addAttribute(.font, value: leadFont, range: lead)
        }

        guard let annotations = annotatedText.annotations else { return result }

        for annotation in annotations {
            guard let range = QuizText.range(of: annotation, in: text) else { continue }
            guard annotation.type == .scripture || annotation.type == .crossref,
                  let sv = annotation.data?.sv,
                  let url = URL(string: "lampbible://quiz-ref/\(sv)/\(annotation.data?.ev ?? sv)") else { continue }

            let nsRange = NSRange(range, in: text)

            result.addAttributes([
                .link: url,
                .foregroundColor: UIColor.lampLink
            ], range: nsRange)
        }

        return result
    }

    /// `text` with the spaces inside its verse references made non-breaking,
    /// so "Hosea 3:1" never breaks between book and verse. One character for
    /// one, so the annotations' offsets still hold.
    static func keepingReferencesTogether(_ text: String, annotations: [CommentaryAnnotation]) -> String {
        // Offsets count code points, as commentary text's do everywhere; a
        // space is one, and so is the no-break space put in its place.
        let offsets = LampVerseOffsets(text)
        var scalars = Array(text.unicodeScalars)
        var changed = false
        for annotation in annotations where annotation.type == .scripture || annotation.type == .crossref {
            // A reference past the text draws no link, so changes no spaces
            guard annotation.start >= 0, annotation.start < annotation.end, annotation.end <= offsets.scalarCount,
                  let range = offsets.wholeCharacters(fromScalar: annotation.start, to: annotation.end)
            else { continue }
            for index in range where scalars[index] == " " {
                scalars[index] = "\u{00A0}"
                changed = true
            }
        }
        return changed ? String(String.UnicodeScalarView(scalars)) : text
    }

    /// `text` with the space after every second sentence made a line break,
    /// when it runs long enough to want paragraphs. Same length as `text`.
    static func paragraphed(_ text: String, sentencesPerParagraph: Int = 2, minimumLength: Int = 240) -> String {
        guard text.count >= minimumLength, !text.contains("\n") else { return text }
        var characters = Array(text)
        var changed = false
        var count = 0
        for end in sentenceEnds(in: text) {
            count += 1
            // At the next end that has a space after it, if this one hasn't.
            guard count >= sentencesPerParagraph, end < text.endIndex, text[end] == " " else { continue }
            characters[text.distance(from: text.startIndex, to: end)] = "\n"
            changed = true
            count = 0
        }
        return changed ? String(characters) : text
    }

    /// The first sentence of `text`, as an NSRange, when there is more than one.
    static func firstSentenceRange(in text: String) -> NSRange? {
        let start = text.firstIndex { !$0.isWhitespace } ?? text.startIndex
        // Only a sentence short enough to read as a gist; a long one set in
        // bold is a heavy block, not a lead.
        guard let end = sentenceEnds(in: text).first, end > start,
              text[end...].contains(where: { !$0.isWhitespace }),
              text[start..<end].count <= 140 else { return nil }
        return NSRange(start..<end, in: text)
    }

    /// Where `text`'s sentences end, each just past its last mark and before
    /// the space after it. The sentence tokenizer ends one at every full
    /// stop, so the ends it finds after "cf." or "e.g.", or inside brackets
    /// still open, are left out: the sentence goes on there.
    static func sentenceEnds(in text: String) -> [String.Index] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var ends: [String.Index] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            var end = range.upperBound
            while end > range.lowerBound, text[text.index(before: end)].isWhitespace {
                end = text.index(before: end)
            }
            if end > range.lowerBound, !goesOn(text, at: end) {
                ends.append(end)
            }
            return true
        }
        return ends
    }

    /// Short forms a study note writes with a full stop mid-sentence.
    /// "etc." is not among them: it ends sentences as often as not.
    private static let abbreviations: Set<String> = [
        "cf.", "cp.", "e.g.", "i.e.", "viz.", "v.", "vv.", "ch.", "chs.", "ff.",
        "lit.", "esp.", "ca.", "c.", "vs.", "al.", "ibid.",
    ]

    /// Whether the sentence the tokenizer ended at `end` goes on: a bracket
    /// is still open, or the stop is an abbreviation's.
    private static func goesOn(_ text: String, at end: String.Index) -> Bool {
        let head = text[..<end]
        var depth = 0
        for character in head {
            if character == "(" || character == "[" {
                depth += 1
            } else if character == ")" || character == "]" {
                depth = max(0, depth - 1)
            }
        }
        if depth > 0 { return true }
        guard let word = head.split(whereSeparator: \.isWhitespace).last else { return false }
        return abbreviations.contains(word.drop { "([\"'“‘".contains($0) }.lowercased())
    }

    /// Handle tapped scripture reference URL from quiz text
    private func handleQuizURL(_ url: URL, annotatedText: AnnotatedText) {
        guard url.scheme == "lampbible", url.host == "quiz-ref" else { return }
        let parts = url.pathComponents.compactMap { Int($0) }
        guard parts.count >= 2 else { return }
        let tappedSv = parts[0]
        let tappedEv = parts[1]

        // Build all verse PreviewItems from this annotated text for prev/next navigation
        let annotations = annotatedText.annotations ?? []
        var previewItems: [PreviewItem] = []
        var tappedItem: PreviewItem? = nil
        let text = annotatedText.text

        for (i, annotation) in annotations.enumerated() {
            if (annotation.type == .scripture || annotation.type == .crossref),
               let sv = annotation.data?.sv {
                let ev = annotation.data?.ev ?? sv
                let displayText: String
                if let range = QuizText.range(of: annotation, in: text) {
                    displayText = String(text[range])
                } else {
                    displayText = ""
                }
                let item = PreviewItem.verse(index: i, verseId: sv, endVerseId: ev != sv ? ev : nil, displayText: displayText)
                previewItems.append(item)
                if sv == tappedSv && ev == tappedEv {
                    tappedItem = item
                }
            }
        }

        if let tappedItem {
            previewState = PreviewSheetState(currentItem: tappedItem, allItems: previewItems)
        }
    }

    // MARK: - Navigation & Data

    private func goToQuestion(_ index: Int) {
        guard index >= 0, index < quiz.questions.count else { return }
        speech.stop()
        quiz.showAnswer = false
        quiz.currentIndex = index
    }

    // A day opened immediately after a picker change reads the new choice.
    private static let preferences = DispatchQueue(label: "lamp.quiz.preferences", qos: .userInitiated)

    private func saveAgeGroupPreference(_ ageGroup: String) {
        Self.preferences.async {
            try? UserDatabase.shared.updateSettings { settings in
                settings.defaultQuizAgeGroup = ageGroup
            }
        }
    }
}

/// The verse a question cites, ready to show under it.
struct QuizPassage: Equatable {
    let questionID: Int64
    let label: String
    let sv: Int
    let ev: Int
    /// The cited verses, then a verse after them for context.
    let verses: [Verse]

    struct Verse: Equatable {
        let number: Int
        let text: String
        /// Cited by the question, rather than shown around it.
        let isCited: Bool
    }
}

/// The quiz's main action: a solid accent key with a darker lip beneath, that
/// sinks onto the lip when pressed, so it feels like something to press.
private struct QuizPrimaryButtonStyle: ButtonStyle {
    static let height: CGFloat = 54
    static let lip: CGFloat = 3

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        configuration.label
            .font(.body.weight(.bold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .background(shape.fill(Color.accentColor))
            .contentShape(shape)
            .offset(y: configuration.isPressed ? Self.lip : 0)
            .background {
                shape
                    .fill(Color.accentColor)
                    .overlay(shape.fill(Color.black.opacity(0.2)))
                    .offset(y: Self.lip)
            }
            .padding(.bottom, Self.lip)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Back and ahead beside the progress bar: small round keys on the tile
/// fill, quiet beside the one main action.
private struct QuizStepButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label
            .font(.subheadline.weight(.bold))
            .foregroundStyle(isEnabled ? Color(uiColor: .label) : LampTheme.caption.opacity(0.5))
            .frame(width: 36, height: 36)
            .background(Circle().fill(LampTheme.tileFill))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// A kind of question as a small coloured tile, like a lesson's mark: the
/// accent, deepening downward, with the kind's symbol in white.
private struct QuizThemeTile: View {
    let symbol: String

    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(LinearGradient(
                colors: [Color.accentColor.opacity(0.82), Color.accentColor],
                startPoint: .top,
                endPoint: .bottom
            ))
            .frame(width: 44, height: 44)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// How far through the quiz: a thick bar, filled to the question on screen,
/// with a soft highlight along its top.
private struct QuizProgressBar: View {
    let count: Int
    let current: Int

    private var fraction: CGFloat {
        count > 0 ? CGFloat(current + 1) / CGFloat(count) : 0
    }

    var body: some View {
        Capsule()
            .fill(LampTheme.rule)
            .frame(height: 12)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(12, proxy.size.width * fraction))
                        .overlay(alignment: .top) {
                            Capsule()
                                .fill(.white.opacity(0.35))
                                .frame(height: 3)
                                .padding(.horizontal, 6)
                                .padding(.top, 2.5)
                        }
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: current)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Question \(current + 1) of \(count)")
    }
}

private extension View {
    /// A quiz card: the card fill with a hairline, so its edge holds on the
    /// dark sheet, where the fill alone is barely lighter than the ground.
    func quizCard(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(LampTheme.card, in: shape)
            .overlay(shape.strokeBorder(LampTheme.hairline))
    }

    /// Tells whether this view is on screen in its scroll view (iOS 18, which
    /// reports scroll visibility); earlier, it is taken as always seen.
    @ViewBuilder
    func quizReportsVisible(_ report: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18.0, *) {
            onScrollVisibilityChange(threshold: 0.01, report)
        } else {
            self
        }
    }

    /// A firm edge where the page meets the quiz's bottom bar (iOS 26), so no
    /// half-faded line of the answer is left to read through it.
    @ViewBuilder
    func quizHardBottomEdge() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.hard, for: .bottom)
        } else {
            self
        }
    }
}

struct ReaderViewPreview: View {
    let highlightManager: HighlightManager
    @State var date: Date = Date.now
    @State var toolbarsHidden: Bool = false

    var body: some View {
        ReaderView(
            verseSource: PhoneVerseSource(),
            highlightManager: highlightManager,
            date: $date,
            initialReading: nil,
            toolbarsHidden: $toolbarsHidden
        )
    }
}

#Preview {
    ReaderViewPreview(highlightManager: HighlightManager(writes: .shared))
}


/// Where a quiz's annotation falls in its text. Its offsets count code
/// points, as a commentary's annotated text does everywhere; a range that
/// falls inside a letter covers the whole letter, as the reader's do
/// (`LampVerseOffsets.wholeCharacters`).
enum QuizText {
    static func range(of annotation: CommentaryAnnotation, in text: String) -> Range<String.Index>? {
        let offsets = LampVerseOffsets(text)
        guard annotation.start >= 0, annotation.start < annotation.end, annotation.end <= offsets.scalarCount,
              let scalars = offsets.wholeCharacters(fromScalar: annotation.start, to: annotation.end),
              let lower = offsets.index(ofScalar: scalars.lowerBound),
              let upper = offsets.index(ofScalar: scalars.upperBound)
        else { return nil }
        return lower..<upper
    }
}

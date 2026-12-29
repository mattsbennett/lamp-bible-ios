import XCTest
import SwiftUI
import UIKit
import LampCore
import LampModuleKit
@testable import Lamp_Bible

/// The map between a verse as drawn, markers and all, and the verse's own
/// words, which highlights and selections count.
final class ReaderVerseBodyTests: XCTestCase {
    /// `words` with a two-unit marker drawn at each UTF-16 offset of
    /// `places`, and the drawn string.
    private func drawn(_ words: String, markersAt places: [Int]) -> NSAttributedString {
        let result = NSMutableAttributedString(string: words)
        for (index, place) in places.enumerated().reversed() {
            result.insert(NSAttributedString(string: "ab", attributes: [
                .readerMarker: LampReaderNoteLink(verse: 1, kind: .crossReference, index: index),
            ]), at: place)
        }
        return result
    }

    func testTheBodyMapsBothWays() {
        // "For God so |loved| the": a marker before "loved" and one after it
        let words = "For God so loved the"
        let attributed = drawn(words, markersAt: [11, 16])
        XCTAssertEqual(attributed.string, "For God so ablovedab the")
        let body = ReaderVerseBody(attributed, range: NSRange(location: 0, length: attributed.length))
        XCTAssertEqual(body.text, words)
        XCTAssertEqual(body.markers, [.init(place: 11, length: 2), .init(place: 16, length: 2)])

        // Drawn to text: at, inside and after a marker
        XCTAssertEqual(body.textOffset(drawn: 11), 11)
        XCTAssertEqual(body.textOffset(drawn: 12), 11, "inside the marker: its place")
        XCTAssertEqual(body.textOffset(drawn: 13), 11, "just after it: the word it stands before")
        XCTAssertEqual(body.textOffset(drawn: 14), 12)
        XCTAssertEqual(body.textOffset(drawn: 18), 16)
        XCTAssertEqual(body.textOffset(drawn: 21), 17)

        // Text to drawn: a range's start after the markers at it, its end before
        let loved = NSRange(location: 11, length: 5)
        XCTAssertEqual(body.drawnRange(text: loved), NSRange(location: 13, length: 5))
        XCTAssertEqual((attributed.string as NSString).substring(with: body.drawnRange(text: loved)), "loved")
        // Spanning a marker takes it in, as one band
        let soLovedThe = NSRange(location: 8, length: 12)
        XCTAssertEqual(body.drawnRange(text: soLovedThe), NSRange(location: 8, length: 16))
        // and its underline leaves it out
        XCTAssertEqual(body.drawnWordRanges(text: soLovedThe), [
            NSRange(location: 8, length: 3), NSRange(location: 13, length: 5), NSRange(location: 20, length: 4),
        ])
        XCTAssertEqual(body.drawnWordRanges(text: loved), [NSRange(location: 13, length: 5)])
    }

    /// Pointed Hebrew: a letter and its points are several UTF-16 units.
    func testTheBodyMapsBothWaysInPointedHebrew() {
        let bereshit = "\u{05D1}\u{05BC}\u{05B0}\u{05E8}\u{05B5}\u{05D0}\u{05E9}\u{05C1}\u{05B4}\u{0596}\u{05D9}\u{05EA}"
        let bara = "\u{05D1}\u{05BC}\u{05B8}\u{05E8}\u{05B8}\u{05A3}\u{05D0}"
        let words = "\(bereshit) \(bara)"
        let after = bereshit.utf16.count
        let attributed = drawn(words, markersAt: [after])
        let body = ReaderVerseBody(attributed, range: NSRange(location: 0, length: attributed.length))
        XCTAssertEqual(body.text, words)
        XCTAssertEqual(body.textOffset(drawn: after + 1), after)
        XCTAssertEqual(body.textOffset(drawn: after + 3), after + 1)
        let baraRange = NSRange(location: after + 1, length: bara.utf16.count)
        XCTAssertEqual(body.drawnRange(text: baraRange), NSRange(location: after + 3, length: bara.utf16.count))
        let first = NSRange(location: 0, length: after)
        XCTAssertEqual(body.drawnRange(text: first), first, "the marker after the word is left bare")
        XCTAssertEqual(
            VerseTextOffsets.characterOffset(utf16: body.textOffset(drawn: after + 3), in: body.text), 7,
            "the Character after the space: bereshit is six"
        )
    }

    /// Copy and Search take the words alone.
    func testTheWordsLeaveTheMarkersOut() {
        let attributed = drawn("For God so loved the", markersAt: [11, 16])
        XCTAssertEqual(ReaderVerseBody.words(in: attributed, range: NSRange(location: 4, length: 16)), "God so loved")
        XCTAssertTrue(ReaderVerseBody.containsMarker(attributed, range: NSRange(location: 10, length: 2)))
        XCTAssertFalse(ReaderVerseBody.containsMarker(attributed, range: NSRange(location: 0, length: 11)))
    }
}

/// Synthetic offsets are code points, as in the stored columns. Use core's
/// insertion order even for tests exercising only the UIKit drawing.
private func markerInsertions(
    _ text: String, footnotes: [Int], crossReferences: [(Int, String?)] = []
) -> [LampReaderFootnoteMarks.Insertion] {
    LampReaderVerseLayout(
        offsets: LampVerseOffsets(text), poetry: nil, footnoteOffsets: footnotes,
        crossReferenceOffsets: crossReferences.map(\.0), crossReferenceLabels: crossReferences.map(\.1)
    ).insertions()
}

/// Which markers are drawn, where and as what.
final class ReaderMarkerLayoutTests: XCTestCase {
    func testFirstToLastInsertionsDrawIdenticallyToLastToFirst() {
        let text = "Jesus wept."
        let markers = markerInsertions(text, footnotes: [5, 10], crossReferences: [(5, "a")])
        func draw(_ insertions: [LampReaderFootnoteMarks.Insertion]) -> NSAttributedString {
            let result = NSMutableAttributedString(string: text)
            ReaderMarkerDrawing.insert(
                insertions, into: result, verseStart: 0, ref: 43_011_035, fallbackStyle: NSParagraphStyle()
            ) { _ in [:] }
            return result
        }
        let lastFirst = draw(markers)
        XCTAssertEqual(lastFirst.string, "Jesus1a wept2.")
        XCTAssertEqual(draw(Array(markers.reversed())), lastFirst)
    }

    /// A lone marker in a right-to-left verse draws as it always has, with
    /// no isolate: only markers sharing a place are held apart.
    func testALoneMarkerInARightToLeftVerseIsNotIsolated() {
        let verse = "\u{05E9}\u{05DC}\u{05D5}\u{05DD} \u{05E2}\u{05D5}\u{05DC}\u{05DD}"
        let result = NSMutableAttributedString(string: verse)
        ReaderMarkerDrawing.insert(
            markerInsertions(verse, footnotes: [4]),
            into: result, verseStart: 0, ref: 9_009_001, fallbackStyle: NSParagraphStyle(), rightToLeft: true
        ) { _ in [:] }
        XCTAssertEqual(result.string, "\u{05E9}\u{05DC}\u{05D5}\u{05DD}1 \u{05E2}\u{05D5}\u{05DC}\u{05DD}")
    }

    /// A note after a Latin word in a Hebrew verse stays at that word's end,
    /// to its right: it isn't isolated, which would draw it at the word's
    /// start.
    func testAMarkerAfterLatinWordsInARightToLeftVerseStaysAtTheirEnd() {
        let verse = "\u{05E9}\u{05DC}\u{05D5}\u{05DD} LORD \u{05E2}\u{05D5}\u{05DC}\u{05DD}"
        XCTAssertTrue(ReaderMarkerDrawing.isRightToLeft(verse))
        let place = (verse as NSString).range(of: "LORD").location + 4
        let result = NSMutableAttributedString(string: verse, attributes: [.font: UIFont.systemFont(ofSize: 20)])
        ReaderMarkerDrawing.insert(
            markerInsertions(verse, footnotes: [place]),
            into: result, verseStart: 0, ref: 9_009_001, fallbackStyle: NSParagraphStyle(), rightToLeft: true
        ) { _ in [.font: UIFont.systemFont(ofSize: 12)] }
        XCTAssertEqual(result.string, "\u{05E9}\u{05DC}\u{05D5}\u{05DD} LORD1 \u{05E2}\u{05D5}\u{05DC}\u{05DD}")

        let storage = NSTextStorage(attributedString: result)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 2000, height: 200))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        func x(_ character: Int) -> CGFloat {
            layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: character)).x
        }
        let d = (result.string as NSString).range(of: "D").location
        let one = (result.string as NSString).range(of: "1").location
        XCTAssertGreaterThan(x(one), x(d), "the note follows LORD, to its right")
    }

    /// In a right-to-left verse two markers at one place read 1 then 2 in
    /// the line's direction: 1 to the right of 2, each held in an isolate
    /// that the verse's body leaves out with its label.
    func testMarkersInARightToLeftVerseReadInItsDirection() {
        let verse = "\u{05D5}\u{05B7}\u{05D9}\u{05B0}\u{05D4}\u{05B4}\u{05D9} \u{05D0}\u{05B4}\u{05D9}\u{05E9}\u{05C1}"
        XCTAssertTrue(ReaderMarkerDrawing.isRightToLeft(verse))
        XCTAssertTrue(ReaderMarkerDrawing.isRightToLeft("1 " + verse))
        XCTAssertFalse(ReaderMarkerDrawing.isRightToLeft("In the beginning"))
        XCTAssertFalse(ReaderMarkerDrawing.isRightToLeft("\u{200E}" + verse))
        XCTAssertTrue(ReaderMarkerDrawing.isRightToLeft("\u{200F}In"))
        XCTAssertTrue(ReaderMarkerDrawing.isRightToLeft("\u{2066}ESV\u{2069} " + verse), "a gloss held in an isolate is passed over")
        let place = (verse as NSString).range(of: " ").location
        let result = NSMutableAttributedString(string: verse, attributes: [.font: UIFont.systemFont(ofSize: 20)])
        let drawn = markerInsertions(verse, footnotes: [place, place])
        ReaderMarkerDrawing.insert(drawn, into: result, verseStart: 0, ref: 9_009_001, fallbackStyle: NSParagraphStyle(), rightToLeft: true) { _ in
            [.font: UIFont.systemFont(ofSize: 12)]
        }
        let body = ReaderVerseBody(result, range: NSRange(location: 0, length: result.length))
        XCTAssertEqual(body.text, verse)
        XCTAssertEqual(body.markers.map(\.length), [3, 3])

        // Where each numeral is drawn, laid out as the reader lays out text
        let storage = NSTextStorage(attributedString: result)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 2000, height: 200))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        // Glyph origins: a single glyph's bounding rect in right-to-left
        // text spans its neighbours
        func x(_ character: Int) -> CGFloat {
            layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: character)).x
        }
        let one = x((result.string as NSString).range(of: "1").location)
        let two = x((result.string as NSString).range(of: "2").location)
        XCTAssertGreaterThan(one, two, "1 reads first, to the right of 2")
        // Drawn apart, so they don't read as 21: the kern's space falls
        // between them, not on 1's far side
        let digit = ("2" as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 12)]).width
        XCTAssertGreaterThan(one - (two + digit), 2, "a gap between 2 and 1")
    }

    /// Markers at one place are drawn apart by a kern after each whole
    /// label, so footnote 10 reads as one label and stays clear of 11; the
    /// kern never falls between a label's own digits.
    func testAKernFollowsAWholeLabelNeverSplitsIt() {
        let result = NSMutableAttributedString(string: "In the beginning")
        // The last two numbers are the first two insertions.
        let drawn = Array(markerInsertions(result.string, footnotes: Array(repeating: 2, count: 11)).prefix(2))
        ReaderMarkerDrawing.insert(drawn, into: result, verseStart: 0, ref: 1_001_001, fallbackStyle: NSParagraphStyle()) { _ in
            [.font: UIFont.systemFont(ofSize: 10)]
        }
        XCTAssertEqual(result.string, "In1011 the beginning")
        func kern(at index: Int) -> CGFloat? { result.attribute(.kern, at: index, effectiveRange: nil) as? CGFloat }
        XCTAssertNil(kern(at: 2), "between 1 and 0 of the label 10")
        XCTAssertNotNil(kern(at: 3), "after the label 10, before 11")
        XCTAssertNil(kern(at: 4))
        XCTAssertNil(kern(at: 5), "11 is followed by a space, not a marker")
    }

    func testTheShowFlagHidesCrossReferencesOnly() {
        let markers = markerInsertions("Jesus wept.", footnotes: [5], crossReferences: [(5, "a"), (9, nil)])
        let hidden = ReaderMarkerDrawing.visible(markers, showsCrossReferences: false)
        XCTAssertEqual(hidden, [.init(location: 5, index: 0, label: "1")])
        let shown = ReaderMarkerDrawing.visible(markers, showsCrossReferences: true)
        XCTAssertEqual(Array(shown.reversed()), [
            // At one place, the footnote first
            .init(location: 5, index: 0, order: 0, label: "1"),
            .init(location: 5, kind: .crossReference, index: 0, order: 1, label: "a"),
            // No label: a dagger
            .init(location: 9, kind: .crossReference, index: 1, order: 2, label: "\u{2020}"),
        ])
    }

    /// A marker takes the paragraph style of the character before it, the
    /// one at its place when first in the verse, and nothing else of the
    /// words: no tag, hint or highlight. (A text view evens a paragraph's
    /// styles out, so the reader itself can't show this.)
    func testAMarkerTakesOnlyTheParagraphStyleBeforeIt() {
        let first = NSMutableParagraphStyle()
        first.headIndent = 10
        let second = NSMutableParagraphStyle()
        second.headIndent = 20
        let fallback = NSParagraphStyle()
        let word = AnnotatedWord(text: "who walks", strongs: ["H1980"], morphology: nil, isAnnotated: true)
        let words: [NSAttributedString.Key: Any] = [
            .strongsWord: word, .underlineStyle: NSUnderlineStyle.single.rawValue, .backgroundColor: UIColor.yellow,
        ]
        let result = NSMutableAttributedString(string: "1 ")
        var line1 = words
        line1[.paragraphStyle] = first
        result.append(NSAttributedString(string: "who walks\n", attributes: line1))
        var line2 = words
        line2[.paragraphStyle] = second
        result.append(NSAttributedString(string: "nor stands", attributes: line2))
        let drawn = markerInsertions("who walks\nnor stands", footnotes: [0, 9, 20])
        ReaderMarkerDrawing.insert(drawn, into: result, verseStart: 2, ref: 1, fallbackStyle: fallback) { _ in
            [.foregroundColor: UIColor.red]
        }
        XCTAssertEqual(result.string, "1 1who walks2\nnor stands3")
        for (location, style) in [(2, first), (12, first), (24, second)] {
            let attributes = result.attributes(at: location, effectiveRange: nil)
            XCTAssertEqual(attributes[.paragraphStyle] as? NSParagraphStyle, style, "at \(location)")
            XCTAssertNotNil(attributes[.readerMarker])
            XCTAssertNil(attributes[.strongsWord])
            XCTAssertNil(attributes[.underlineStyle])
            XCTAssertNil(attributes[.backgroundColor])
        }
    }

    /// Markers at one place are drawn apart by a kern after each but the
    /// last, adding no character (found by Codex).
    func testMarkersAtOnePlaceAreDrawnApart() {
        let result = NSMutableAttributedString(string: "Blessed is")
        let drawn = markerInsertions(result.string, footnotes: [7, 7], crossReferences: [(7, "ab")])
        ReaderMarkerDrawing.insert(drawn, into: result, verseStart: 0, ref: 1, fallbackStyle: NSParagraphStyle()) { _ in
            [.font: UIFont.systemFont(ofSize: 10)]
        }
        XCTAssertEqual(result.string, "Blessed12ab is")
        func kern(_ location: Int) -> CGFloat? { result.attribute(.kern, at: location, effectiveRange: nil) as? CGFloat }
        XCTAssertEqual(kern(7) ?? 0, 3, accuracy: 0.01)
        XCTAssertEqual(kern(8) ?? 0, 3, accuracy: 0.01)
        XCTAssertNil(kern(9), "not inside a label")
        XCTAssertNil(kern(10), "not after the last marker")
    }

    /// Markers at a verse's start stand clear of its first word: the last of
    /// them takes the kern too, so "2" and "I" don't run together.
    func testMarkersAtAVersesStartStandClearOfItsFirstWord() {
        let result = NSMutableAttributedString(string: "I will bless")
        let drawn = markerInsertions(result.string, footnotes: [0, 0])
        ReaderMarkerDrawing.insert(drawn, into: result, verseStart: 0, ref: 1, fallbackStyle: NSParagraphStyle()) { _ in
            [.font: UIFont.systemFont(ofSize: 10)]
        }
        XCTAssertEqual(result.string, "12I will bless")
        func kern(_ location: Int) -> CGFloat? { result.attribute(.kern, at: location, effectiveRange: nil) as? CGFloat }
        XCTAssertEqual(kern(0) ?? 0, 3, accuracy: 0.01)
        XCTAssertEqual(kern(1) ?? 0, 3, accuracy: 0.01, "the last, before the first word")
        XCTAssertNil(kern(2), "not on the word")
    }

    /// Footnotes are numbered in the order drawn; a marker inside a letter
    /// goes after it, and one past the text is dropped.
    func testFootnotesAreNumberedInTheOrderDrawn() {
        let text = "Re\u{0301}sume\u{0301} today"
        let markers = markerInsertions(text, footnotes: [9, 2, 40])
        XCTAssertEqual(Array(markers.reversed()), [
            .init(location: 3, index: 1, order: 0, label: "1"),
            .init(location: 9, index: 0, order: 1, label: "2"),
        ])
    }
}

/// The reader drawing a verse's markers among its words, every offset
/// consumer counting the words alone.
@MainActor
final class ReaderMarkerDrawingTests: XCTestCase {
    static let words = "For God so loved the world, that he gave"

    func verse(_ number: Int, _ text: String = words, book: Int = 43, chapter: Int = 3, poetry: String? = nil,
               annotations: [VerseAnnotation]? = nil) -> TranslationVerse {
        var verse = TranslationVerse(
            translationId: "test", ref: book * 1_000_000 + chapter * 1_000 + number, book: book, chapter: chapter,
            verse: number, text: text, annotations: annotations
        )
        verse.poetryJson = poetry
        return verse
    }

    /// A cross-reference "ab" before "loved", and footnote 1 after it.
    static let lovedMarkers = markerInsertions(words, footnotes: [16], crossReferences: [(11, "ab")])

    private struct HostedChapter: View {
        var reader: ChapterTextView
        let width: CGFloat

        var body: some View {
            reader.frame(width: width, height: 900)
        }
    }

    func host(
        _ verses: [TranslationVerse],
        highlights: [Int: [HighlightEntry]] = [:],
        markers: [Int: [LampReaderFootnoteMarks.Insertion]],
        showsCrossReferences: Bool = true,
        width: CGFloat = 390,
        onPositionsCalculated: (([Int: CGFloat]) -> Void)? = nil,
        onShowStrongs: @escaping (AnnotatedWord) -> Void = { _ in }
    ) async throws -> (UIWindow, UITextView, ChapterTextView.Coordinator) {
        let reader = ChapterTextView(
            verses: verses, headings: [], fontSize: 22, bookName: "John", chapter: verses[0].chapter,
            showBookTitle: false, showStrongsHints: true, highlightsByVerse: highlights,
            onAddNote: { _ in }, onShowStrongs: { onShowStrongs($0.word) },
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: onPositionsCalculated, isUserScrolling: false,
            markers: markers, showsCrossReferenceMarkers: showsCrossReferences
        )
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
        let hosting = UIHostingController(rootView: HostedChapter(reader: reader, width: width))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let textView = try XCTUnwrap(ReaderTaggedWordTests.findTextView(in: hosting.view))
        let coordinator = try XCTUnwrap(textView.delegate as? ChapterTextView.Coordinator)
        return (window, textView, coordinator)
    }

    #if DEBUG
    func testChapterSizeCacheSurvivesLayoutAndScrollingAtWholeAndFractionalWidths() async throws {
        // The calculation and its callback each take a turn on the main queue.
        func drainPositionCallbacks() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }

        let verses = (1...8).map { verse($0) }
        for width: CGFloat in [390, 390.3] {
            var positionCalls = 0
            let (window, view, coordinator) = try await host(
                verses, markers: [:], width: width, onPositionsCalculated: { _ in positionCalls += 1 }
            )
            defer { window.isHidden = true }
            let hosting = try XCTUnwrap(window.rootViewController as? UIHostingController<HostedChapter>)
            let container = view.textContainer
            let scale = view.contentScaleFactor
            let expectedWidth = floor(width * scale) / scale
            let insets = view.textContainerInset
            let expectedContainer = CGSize(
                width: expectedWidth - insets.left - insets.right, height: .greatestFiniteMagnitude
            )

            func layoutChapter() async {
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
                view.setNeedsLayout()
                view.layoutIfNeeded()
                await drainPositionCallbacks()
            }

            await layoutChapter()
            let measured = view.bounds.size
            let misses = coordinator.sizeCacheMisses
            let initialPositionCalls = positionCalls
            XCTAssertGreaterThan(misses, 0)
            XCTAssertGreaterThan(initialPositionCalls, 0)
            XCTAssertEqual(measured.width, expectedWidth)
            XCTAssertFalse(container.widthTracksTextView)

            for scrolling in [true, false, true, false] {
                let hits = coordinator.sizeCacheHits
                hosting.rootView.reader.isUserScrolling = scrolling
                await layoutChapter()
                let state = "width \(width), scrolling \(scrolling)"
                XCTAssertTrue(ReaderTaggedWordTests.findTextView(in: hosting.view) === view, state)
                XCTAssertEqual(coordinator.parent.isUserScrolling, scrolling, state)
                XCTAssertEqual(view.bounds.size, measured, state)
                XCTAssertGreaterThan(coordinator.sizeCacheHits, hits, state)
                XCTAssertEqual(coordinator.sizeCacheMisses, misses, state)
                XCTAssertEqual(positionCalls, initialPositionCalls, state)
            }

            XCTAssertEqual(container.size, expectedContainer, "width \(width)")
            let layout = view.layoutManager
            XCTAssertGreaterThan(layout.numberOfGlyphs, 0)
            XCTAssertEqual(layout.glyphRange(for: container).upperBound, layout.numberOfGlyphs)

            // Exercise the exact proposal even if SwiftUI rounds it.
            func checkFit(_ offeredWidth: CGFloat) async {
                let proposal = ProposedViewSize(width: offeredWidth, height: 900)
                let again = hosting.rootView.reader.measuredSize(
                    for: proposal, uiView: view, coordinator: coordinator
                )
                await drainPositionCallbacks()
                XCTAssertEqual(again, measured, "width \(offeredWidth)")
                XCTAssertEqual(container.size, expectedContainer, "width \(offeredWidth)")
                XCTAssertEqual(coordinator.sizeCacheMisses, misses, "width \(offeredWidth)")
                XCTAssertEqual(positionCalls, initialPositionCalls, "width \(offeredWidth)")
            }
            await checkFit(width)
            // The nearest value below the pixel boundary should reuse the same fit.
            await checkFit(expectedWidth.nextDown)
            container.size = CGSize(width: expectedContainer.width - 1, height: measured.height)
            await checkFit(width)
            XCTAssertEqual(layout.glyphRange(for: container).upperBound, layout.numberOfGlyphs)
        }
    }
    #endif

    func testQueuedVersePositionsUseTheLatestFitAfterAContainerReset() async throws {
        let first = expectation(description: "Initial verse positions")
        let updated = expectation(description: "Verse positions after resizing")
        var next: XCTestExpectation? = first
        let (window, view, coordinator) = try await host(
            (1...8).map { verse($0) }, markers: [:],
            onPositionsCalculated: { _ in
                next?.fulfill()
                next = nil
            }
        )
        defer { window.isHidden = true }
        await fulfillment(of: [first], timeout: 5)
        let original = coordinator.verseYPositions
        XCTAssertEqual(original.count, 8)

        // Two proposals share one queued calculation. The last fit is the
        // original width, even if the live container shrinks before it runs.
        next = updated
        let reader = coordinator.parent
        for width: CGFloat in [200, 390] {
            _ = reader.measuredSize(
                for: ProposedViewSize(width: width, height: 900), uiView: view, coordinator: coordinator
            )
        }
        view.textContainer.size = CGSize(width: 90, height: CGFloat.greatestFiniteMagnitude)
        await fulfillment(of: [updated], timeout: 5)
        XCTAssertEqual(coordinator.verseYPositions, original)
    }

    /// With the marks hidden, a cached fit could narrow the 390-point
    /// chapter without giving it the extra line the narrower text needed.
    func testWholeChapterFitsBeforeAndAfterTogglingCrossReferences() async throws {
        let db = BundledModuleDatabase.shared
        try XCTSkipUnless(db.available, "No bundled database in this build")
        var verses = try db.getVerseRange(translationId: "TAHOT", startRef: 9_009_001, endRef: 9_009_003)
        XCTAssertEqual(verses.count, 3)
        let last = verse(4, "וַיַּעֲבֹ֧ר בְּהַר־אֶפְרַ֛יִם וַיַּעֲבֹ֥ר בְּאֶֽרֶץ־שָׁלִ֖שָׁה׃", book: 9, chapter: 9)
        verses.append(last)
        let marks = markerInsertions(last.text, footnotes: [11], crossReferences: [(29, "a"), (29, "b")])

        for initial in [false, true] {
            var nextLayout: XCTestExpectation?
            let (window, view, coordinator) = try await host(
                verses, markers: [last.ref: marks], showsCrossReferences: initial,
                onPositionsCalculated: { _ in
                    nextLayout?.fulfill()
                    nextLayout = nil
                }
            )
            defer { window.isHidden = true }
            let hosting = try XCTUnwrap(window.rootViewController as? UIHostingController<HostedChapter>)

            func checkLayout(shows: Bool) throws {
                let state = "cross-references shown = \(shows), initially \(initial)"
                XCTAssertTrue(ReaderTaggedWordTests.findTextView(in: hosting.view) === view, state)
                let range = try XCTUnwrap(coordinator.verseTextRanges[last.ref])
                let body = ReaderVerseBody(view.attributedText, range: range)
                XCTAssertEqual(body.markers.count, shows ? 3 : 1, state)

                let layout = view.layoutManager
                let container = view.textContainer
                let insets = view.textContainerInset
                XCTAssertEqual(view.bounds.width, 390, state)
                XCTAssertFalse(container.heightTracksTextView, state)
                XCTAssertEqual(layout.glyphRange(for: container).upperBound, layout.numberOfGlyphs, state)
                let bottom = insets.top + layout.usedRect(for: container).maxY + insets.bottom
                XCTAssertLessThanOrEqual(bottom, view.bounds.height, state)
                XCTAssertEqual(view.bounds.height, bottom, accuracy: 1 / view.contentScaleFactor, state)
            }

            try checkLayout(shows: initial)
            let updated = expectation(description: "Chapter laid out after toggling cross-references")
            nextLayout = updated
            hosting.rootView.reader.showsCrossReferenceMarkers.toggle()
            hosting.view.setNeedsLayout()
            hosting.view.layoutIfNeeded()
            await fulfillment(of: [updated], timeout: 5)
            hosting.view.layoutIfNeeded()
            try checkLayout(shows: !initial)
        }
    }

    /// Draw the stored columns through the same load and text view as a chapter.
    private func drawnVerse(_ row: TranslationVerse, showsCrossReferences: Bool = true) async throws -> NSAttributedString {
        let held = try await ReaderView.LoadedVerses([row], translationId: row.translationId)
        let (window, view, coordinator) = try await host(
            [row], markers: held.markers, showsCrossReferences: showsCrossReferences
        )
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[row.ref])
        return view.attributedText.attributedSubstring(from: range)
    }

    func testMarkersAfterAnAstralCharacterFollowTheirWords() async throws {
        var row = verse(1, "𝔄 light shines.")
        // Code points 7 and 14 are UTF-16 offsets 8 and 15 before insertion.
        row.footnotesJson = #"[{"id":"a","content":"Or lamp"}]"#
        row.footnoteRefsJson = #"[{"id":"a","offset":7}]"#
        row.crossReferencesJson = #"[{"label":"b","offset":14,"refs":[{"sv":43001005}]}]"#
        let drawn = try await drawnVerse(row)
        XCTAssertEqual(drawn.string, "𝔄 light1 shinesb.")
    }

    func testCrossReferencesWithoutPassagesOrPrintedWordsHaveNoMarkerOrTapTarget() async throws {
        var row = verse(1, "For God so loved")
        row.crossReferencesJson = #"""
            [{"label":"a","offset":3,"refs":[]},
             {"label":"b","offset":7,"refs":[{"sv":"bad"}]},
             {"label":"c","offset":10,"text":""}]
            """#
        let held = try await ReaderView.LoadedVerses([row], translationId: row.translationId)
        let (window, view, coordinator) = try await host([row], markers: held.markers)
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[row.ref])
        XCTAssertEqual(view.attributedText.attributedSubstring(from: range).string, row.text)
        XCTAssertFalse(ReaderVerseBody.containsMarker(view.attributedText, range: range))
        XCTAssertNil(held.openedNote(.init(verse: row.ref, kind: .crossReference, index: 0), showsCrossReferences: true))
    }

    private func oldHebrewVerse() -> TranslationVerse {
        var row = verse(1, "בְּרֵאשִׁית בָּרָא אֱלֹהִים", book: 1, chapter: 1, annotations: [
            VerseAnnotation(type: .strongs, start: 7, end: 10, text: "בָּרָא", data: VerseAnnotationData(strongs: "H1254")),
            VerseAnnotation(type: .strongs, start: 11, end: 16, text: "אֱלֹהִים", data: VerseAnnotationData(strongs: "H430")),
        ])
        row.footnotesJson = #"[{"id":"a","content":"Or made"}]"#
        return row
    }

    func testOldHebrewFootnoteFollowsTheTaggedWord() async throws {
        var row = oldHebrewVerse()
        row.footnoteRefsJson = #"[{"id":"a","offset":10}]"#
        let drawn = try await drawnVerse(row)
        XCTAssertEqual(drawn.string, "בְּרֵאשִׁית בָּרָא1 אֱלֹהִים")
    }

    func testOldHebrewMarkPastTheTextIsSkippedInNumbering() async throws {
        var row = oldHebrewVerse()
        // 17 is past the 16 Characters. 27 is core's code-point end mark.
        row.footnoteRefsJson = #"[{"id":"a","offset":10},{"id":"a","offset":17},{"id":"a","offset":27}]"#
        let loaded = try await ReaderView.LoadedVerses([row], translationId: row.translationId)
        XCTAssertNil(loaded.openedNote(.init(verse: row.ref, kind: .footnote, index: 1), showsCrossReferences: true))
        let drawn = try await drawnVerse(row)
        XCTAssertEqual(drawn.string, "בְּרֵאשִׁית בָּרָא1 אֱלֹהִים2")
        XCTAssertEqual(drawn.attribute(.readerMarker, at: drawn.length - 1, effectiveRange: nil) as? LampReaderNoteLink,
                       LampReaderNoteLink(verse: row.ref, kind: .footnote, index: 2))
    }

    func testFootnotePrecedesCrossReferenceWherePoetryLinesMeet() async throws {
        // The footnote in the blank line moves back to the preceding word.
        var row = verse(1, "Sing  praise", poetry: #"{"indent":1,"lines":[{"offset":4,"indent":1},{"offset":6,"indent":2}]}"#)
        row.footnotesJson = #"[{"id":"a","content":"Or sing aloud"}]"#
        row.footnoteRefsJson = #"[{"id":"a","offset":5}]"#
        row.crossReferencesJson = #"[{"label":"b","offset":4,"text":"Psalm 96:1"}]"#
        let drawn = try await drawnVerse(row)
        XCTAssertEqual(drawn.string, "Sing1b \npraise")
    }

    func testHebrewMarkersKeepReadingOrderAndOpenTheirStoredNotes() async throws {
        var row = verse(1, "וַיְהִי אִישׁ", book: 9, chapter: 9)
        row.footnotesJson = #"[{"id":"a","content":"Note"}]"#
        row.footnoteRefsJson = #"[{"id":"a","offset":13},{"id":"a","offset":7},{"id":"a","offset":7}]"#
        row.crossReferencesJson = #"[{"label":"a","offset":13,"text":"1 Samuel 9:2"}]"#
        let drawn = try await drawnVerse(row)
        XCTAssertEqual(drawn.string, "וַיְהִי\u{2068}1\u{2069}\u{2068}2\u{2069} אִישׁ\u{2068}3\u{2069}\u{2068}a\u{2069}")
        var ids: [LampReaderNoteLink] = []
        let range = NSRange(location: 0, length: drawn.length)
        drawn.enumerateAttribute(.readerMarker, in: range) { value, _, _ in
            if let id = value as? LampReaderNoteLink { ids.append(id) }
        }
        XCTAssertEqual(ids, [
            .init(verse: row.ref, kind: .footnote, index: 1),
            .init(verse: row.ref, kind: .footnote, index: 2),
            .init(verse: row.ref, kind: .footnote, index: 0),
            .init(verse: row.ref, kind: .crossReference, index: 0),
        ])
        XCTAssertEqual(ReaderVerseBody.words(in: drawn, range: range), row.text)
        let hidden = try await drawnVerse(row, showsCrossReferences: false)
        XCTAssertEqual(hidden.string, "וַיְהִי\u{2068}1\u{2069}\u{2068}2\u{2069} אִישׁ3")
    }

    func testMarkersAreDrawnWhereTheirOffsetsPutThem() async throws {
        let one = verse(16)
        let (window, textView, coordinator) = try await host([one], markers: [one.ref: Self.lovedMarkers])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[one.ref])
        let string = textView.attributedText.string as NSString
        XCTAssertEqual(string.substring(with: range), "For God so abloved1 the world, that he gave")
        // Each tagged with the note it opens, and drawn as its kind is
        let crossReference = textView.attributedText.attribute(.readerMarker, at: range.location + 11, effectiveRange: nil) as? LampReaderNoteLink
        XCTAssertEqual(crossReference, LampReaderNoteLink(verse: one.ref, kind: .crossReference, index: 0))
        let footnote = textView.attributedText.attribute(.readerMarker, at: range.location + 18, effectiveRange: nil) as? LampReaderNoteLink
        XCTAssertEqual(footnote, LampReaderNoteLink(verse: one.ref, kind: .footnote, index: 0))
        XCTAssertEqual(textView.attributedText.attribute(.foregroundColor, at: range.location + 18, effectiveRange: nil) as? UIColor, .lampLink)
        XCTAssertEqual(textView.attributedText.attribute(.foregroundColor, at: range.location + 11, effectiveRange: nil) as? UIColor, .lampCaption)
        let italic = try XCTUnwrap(textView.attributedText.attribute(.font, at: range.location + 11, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(italic.fontDescriptor.symbolicTraits.contains(.traitItalic))
        XCTAssertNil(textView.attributedText.attribute(.readerMarker, at: range.location + 10, effectiveRange: nil))
    }

    /// The legacy {word|H1234} form draws its tags, not its text: no markers.
    func testALegacyTaggedVerseTakesNoMarkers() async throws {
        let legacy = verse(16, "{In the beginning|H7225} {God|H430} created")
        let (window, textView, coordinator) = try await host([legacy], markers: [legacy.ref: Self.lovedMarkers])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[legacy.ref])
        XCTAssertFalse(ReaderVerseBody.containsMarker(textView.attributedText, range: range))
    }

    func testAHighlightLandsOnItsWords() async throws {
        let onLoved = verse(16)
        let spanning = verse(17)
        let underlined = verse(18)
        let highlights = [
            onLoved.ref: [HighlightEntry(setId: "test", ref: onLoved.ref, sc: 11, ec: 16)],
            spanning.ref: [HighlightEntry(setId: "test", ref: spanning.ref, sc: 8, ec: 20)],
            underlined.ref: [HighlightEntry(setId: "test", ref: underlined.ref, sc: 8, ec: 20, style: .underlineSolid)],
        ]
        let markers = [onLoved.ref: Self.lovedMarkers, spanning.ref: Self.lovedMarkers, underlined.ref: Self.lovedMarkers]
        let (window, textView, coordinator) = try await host([onLoved, spanning, underlined], highlights: highlights, markers: markers)
        defer { window.isHidden = true }
        let attributed = try XCTUnwrap(textView.attributedText)
        let string = attributed.string as NSString

        // On "loved", the markers either side bare
        let range16 = try XCTUnwrap(coordinator.verseTextRanges[onLoved.ref])
        var band = NSRange()
        XCTAssertNotNil(attributed.attribute(.backgroundColor, at: range16.location + 13, longestEffectiveRange: &band, in: range16))
        XCTAssertEqual(string.substring(with: band), "loved")
        XCTAssertNil(attributed.attribute(.backgroundColor, at: range16.location + 12, effectiveRange: nil))
        XCTAssertNil(attributed.attribute(.backgroundColor, at: range16.location + 18, effectiveRange: nil))

        // Spanning a marker: one band over it
        let range17 = try XCTUnwrap(coordinator.verseTextRanges[spanning.ref])
        XCTAssertNotNil(attributed.attribute(.backgroundColor, at: range17.location + 8, longestEffectiveRange: &band, in: range17))
        XCTAssertEqual(string.substring(with: band), "so abloved1 the")

        // An underline under the words only
        let range18 = try XCTUnwrap(coordinator.verseTextRanges[underlined.ref])
        func underline(_ offset: Int) -> Int? {
            attributed.attribute(.underlineStyle, at: range18.location + offset, effectiveRange: nil) as? Int
        }
        XCTAssertNotNil(underline(8))
        XCTAssertNil(underline(11), "not under the cross-reference")
        XCTAssertNotNil(underline(13))
        XCTAssertNil(underline(18), "not under the footnote")
        XCTAssertNotNil(underline(19))
        XCTAssertNotNil(underline(22))
        XCTAssertNil(underline(23))
    }

    func testASelectionAcrossAMarkerCountsTheWords() async throws {
        let one = verse(16)
        let (window, _, coordinator) = try await host([one], markers: [one.ref: Self.lovedMarkers])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[one.ref])
        // "so ab" + "loved" + "1", drawn
        let selections = coordinator.verseSelections(NSRange(location: range.location + 8, length: 11))
        XCTAssertEqual(selections.count, 1)
        XCTAssertEqual(selections.first?.text, Array(one.text))
        XCTAssertEqual(selections.first?.sc, 8)
        XCTAssertEqual(selections.first?.ec, 16)
    }

    func testAHighlightIsFoundAfterAMarker() async throws {
        let one = verse(16)
        // On "the", after both markers
        let the = HighlightEntry(setId: "test", ref: one.ref, sc: 17, ec: 20)
        let (window, textView, coordinator) = try await host([one], highlights: [one.ref: [the]], markers: [one.ref: Self.lovedMarkers])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[one.ref])
        let string = textView.attributedText.string as NSString
        XCTAssertEqual(string.substring(with: NSRange(location: range.location + 20, length: 3)), "the")
        XCTAssertEqual(coordinator.highlight(at: range.location + 20)?.sc, 17)
        XCTAssertEqual(coordinator.highlight(at: range.location + 22)?.sc, 17)
        XCTAssertNil(coordinator.highlight(at: range.location + 19))
    }

    func testCopyAndSearchLeaveTheMarkersOut() async throws {
        let one = verse(16)
        let (window, textView, coordinator) = try await host([one], markers: [one.ref: Self.lovedMarkers])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[one.ref])
        XCTAssertEqual(coordinator.searchText(for: range), one.text)
        textView.selectedRange = range
        UIPasteboard.general.string = ""
        textView.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, one.text)
        // Markers alone: the pasteboard is left as it was, and the menu
        // offers nothing to highlight
        let footnote = NSRange(location: range.location + 18, length: 1)
        UIPasteboard.general.string = "kept"
        let written = UIPasteboard.general.changeCount
        textView.selectedRange = footnote
        textView.copy(nil)
        XCTAssertEqual(UIPasteboard.general.changeCount, written, "nothing written")
        XCTAssertEqual(UIPasteboard.general.string, "kept")
        let menu = coordinator.textView(textView, editMenuForTextIn: footnote, suggestedActions: [])
        XCTAssertFalse(menu?.children.contains { $0.title == "Highlight" } ?? false)
        // A selection with no marker copies as UIKit does, its words the same
        textView.selectedRange = NSRange(location: range.location, length: 7)
        textView.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "For God")
    }

    /// A marker inside a tagged word parts it; a tap on either half marks
    /// the whole word.
    func testATaggedWordAMarkerPartsIsMarkedWhole() async throws {
        let tagged = verse(1, "Blessed is the man", book: 19, chapter: 1, annotations: [
            VerseAnnotation(type: .strongs, start: 0, end: 7, text: nil, data: VerseAnnotationData(strongs: "H835")),
        ])
        let (window, textView, coordinator) = try await host([tagged], markers: [
            tagged.ref: markerInsertions(tagged.text, footnotes: [3]),
        ])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[tagged.ref])
        let attributed = try XCTUnwrap(textView.attributedText)
        XCTAssertEqual((attributed.string as NSString).substring(with: NSRange(location: range.location, length: 8)), "Ble1ssed")
        for half in [range.location + 1, range.location + 5] {
            var run = NSRange()
            let word = try XCTUnwrap(attributed.attributes(at: half, effectiveRange: &run)[.strongsWord] as? AnnotatedWord)
            XCTAssertEqual(
                coordinator.wholeWord(word, around: run, in: attributed),
                NSRange(location: range.location, length: 8)
            )
        }
    }

    func testOverlappingTagsMarkTheWholeWordForEachTapAcrossMarkers() async throws {
        let tagged = verse(1, "A blessing.", book: 19, chapter: 1, annotations: [
            VerseAnnotation(type: .strongs, start: 2, end: 7, data: VerseAnnotationData(strongs: "H1")),
            VerseAnnotation(type: .strongs, start: 5, end: 10, data: VerseAnnotationData(strongs: "H2")),
        ])
        let (window, textView, coordinator) = try await host([tagged], markers: [
            tagged.ref: markerInsertions(tagged.text, footnotes: [4]),
        ])
        defer { window.isHidden = true }
        let verseRange = try XCTUnwrap(coordinator.verseTextRanges[tagged.ref])
        let text = try XCTUnwrap(textView.attributedText)
        for (offset, keys, expected) in [(2, ["H1"], "bl1ess"), (6, ["H1", "H2"], "bl1essing"), (9, ["H2"], "ssing")] {
            var run = NSRange()
            let attributes = text.attributes(at: verseRange.location + offset, effectiveRange: &run)
            let word = try XCTUnwrap(attributes[.strongsWord] as? AnnotatedWord)
            XCTAssertEqual(word.strongs, keys)
            let marked = coordinator.wholeWord(word, around: run, in: text)
            XCTAssertEqual((text.string as NSString).substring(with: marked), expected)
        }
    }

    /// A footnote and a cross-reference at one place inside a tagged word
    /// are two runs; the word is still marked whole (found by Codex).
    func testATaggedWordTwoMarkersPartIsMarkedWhole() async throws {
        let tagged = verse(1, "Blessed is the man", book: 19, chapter: 1, annotations: [
            VerseAnnotation(type: .strongs, start: 0, end: 7, text: nil, data: VerseAnnotationData(strongs: "H835")),
        ])
        let (window, textView, coordinator) = try await host([tagged], markers: [
            tagged.ref: markerInsertions(tagged.text, footnotes: [3], crossReferences: [(3, "a")]),
        ])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[tagged.ref])
        let attributed = try XCTUnwrap(textView.attributedText)
        XCTAssertEqual((attributed.string as NSString).substring(with: NSRange(location: range.location, length: 9)), "Ble1assed")
        for half in [range.location + 1, range.location + 6] {
            var run = NSRange()
            let word = try XCTUnwrap(attributed.attributes(at: half, effectiveRange: &run)[.strongsWord] as? AnnotatedWord)
            XCTAssertEqual(
                coordinator.wholeWord(word, around: run, in: attributed),
                NSRange(location: range.location, length: 9), "from \(half - range.location)"
            )
        }
    }

    /// A rebuild keeps the selection only while the text drawn is the same:
    /// a marker added or hidden moves the words after it (found by Codex).
    func testASelectionIsKeptOnlyOverTheSameText() {
        let selection = NSRange(location: 4, length: 3)
        XCTAssertEqual(ChapterTextView.keptSelection(selection, from: "For God so loved", to: "For God so loved"), selection)
        XCTAssertNil(ChapterTextView.keptSelection(selection, from: "For God so loved", to: "For1 God so loved"))
        XCTAssertNil(ChapterTextView.keptSelection(NSRange(location: 4, length: 0), from: "For God", to: "For God"))
        XCTAssertNil(ChapterTextView.keptSelection(NSRange(location: 4, length: 30), from: "For God", to: "For God"))
    }

    /// A poetry verse's lines are drawn as without markers: the same words,
    /// the same paragraph styles, and a marker at a line's end before the
    /// newline that ends it.
    func testPoetryLinesStayPut() async throws {
        let two = "who walks not in the counsel of the wicked, nor stands in the way of sinners,"
        let line = (two as NSString).range(of: "nor stands").location
        let poetry = #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":\#(line),"indent":2}]}"#
        var lined = verse(1, two, book: 19, chapter: 1, poetry: poetry)
        lined.footnotesJson = #"[{"id":"a","content":"Note"}]"#
        lined.footnoteRefsJson = #"[{"id":"a","offset":\#(line - 1)}]"#
        lined.crossReferencesJson = #"[{"label":"c","offset":\#(two.unicodeScalars.count),"text":"Psalm 1:1"}]"#
        let markers = try await ReaderView.LoadedVerses([lined], translationId: lined.translationId).markers
        let (window, textView, coordinator) = try await host([lined], markers: markers)
        defer { window.isHidden = true }
        let (plainWindow, plainView, plainCoordinator) = try await host([lined], markers: [:])
        defer { plainWindow.isHidden = true }

        let range = try XCTUnwrap(coordinator.verseTextRanges[lined.ref])
        let plainRange = try XCTUnwrap(plainCoordinator.verseTextRanges[lined.ref])
        let body = ReaderVerseBody(textView.attributedText, range: range)
        let plain = (plainView.attributedText.string as NSString).substring(with: plainRange)
        XCTAssertEqual(body.text, plain)
        XCTAssertTrue(plain.contains("wicked,\nnor stands"))
        let string = textView.attributedText.string as NSString
        XCTAssertEqual(string.substring(with: NSRange(location: range.location + line - 1, length: 2)), "1\n")
        XCTAssertTrue(string.substring(with: range).hasSuffix("sinners,c"))

        // Every word's paragraph style as without markers
        for offset in 0..<(plain as NSString).length {
            let drawn = body.drawnOffset(text: offset, afterMarkers: true)
            let style = textView.attributedText.attribute(.paragraphStyle, at: range.location + drawn, effectiveRange: nil) as? NSParagraphStyle
            let plainStyle = plainView.attributedText.attribute(.paragraphStyle, at: plainRange.location + offset, effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(style, plainStyle, "at \(offset)")
        }
        // The line-end marker takes its line's style, and stays on it
        let markerStyle = textView.attributedText.attribute(.paragraphStyle, at: range.location + line - 1, effectiveRange: nil) as? NSParagraphStyle
        let lineStyle = plainView.attributedText.attribute(.paragraphStyle, at: plainRange.location + line - 2, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(markerStyle, lineStyle)
        // and the one at the verse's end the second line's
        let endStyle = textView.attributedText.attribute(.paragraphStyle, at: NSMaxRange(range) - 1, effectiveRange: nil) as? NSParagraphStyle
        let secondLineStyle = plainView.attributedText.attribute(.paragraphStyle, at: NSMaxRange(plainRange) - 1, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(endStyle, secondLineStyle)
        XCTAssertNotEqual(endStyle, lineStyle)
        func glyphRect(_ location: Int) -> CGRect {
            let glyphs = textView.layoutManager.glyphRange(forCharacterRange: NSRange(location: location, length: 1), actualCharacterRange: nil)
            return textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
        }
        let markerRect = glyphRect(range.location + line - 1)
        let lastWordRect = glyphRect(range.location + line - 2)
        XCTAssertEqual(markerRect.midY, lastWordRect.midY, accuracy: lastWordRect.height / 2)
    }

    /// A tap the test places, through the reader's own handler.
    final class TapAt: UITapGestureRecognizer {
        let point: CGPoint

        init(_ point: CGPoint) {
            self.point = point
            super.init(target: nil, action: nil)
        }

        override func location(in view: UIView?) -> CGPoint { point }
    }

    func testMarkFollowsTheSameLookupIntoThePaneOnly() async throws {
        let passage = verse(1, "God")
        let (window, textView, coordinator) = try await host([passage], markers: [:])
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[passage.ref])
        func underline() -> Int? {
            textView.textStorage.attribute(.underlineStyle, at: range.location, effectiveRange: nil) as? Int
        }
        let original = underline()
        let suite = TemporaryDefaults()
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        let route = PhoneLexiconRoute(pane: pane)
        let lookup = PhoneWordLookup.strongs("H430")
        coordinator.markLookedUpWord(range, lookupID: lookup.id)
        route.openInPane(lookup, leaving: StudySheetExit {})
        XCTAssertEqual(underline(), NSUnderlineStyle.thick.rawValue)
        NotificationCenter.default.post(name: .lampLookedUpWordDismissed, object: route.paneWordID)
        XCTAssertEqual(underline(), NSUnderlineStyle.thick.rawValue)
        pane.lookUp(.strongs("H430"))
        XCTAssertEqual(underline(), original)
    }

    /// A lookup over several words is marked whole from any of its words
    /// a tap opens it from: a highlight's edge inside it, and red letters
    /// that begin inside it, change its attributes and not the lookup.
    /// The next word, a lookup of its own, stays bare, and the mark goes
    /// when the entry does. (A tap inside a highlight opens the
    /// highlight's panel instead, whose Look Up marks nothing.)
    func testALookupOverSeveralWordsIsMarkedWholeAcrossItsAttributeEdges() async throws {
        func tagged(_ number: Int) -> TranslationVerse {
            verse(number, "In the beginning God created the heavens", book: 1, chapter: 1, annotations: [
                VerseAnnotation(type: .strongs, start: 0, end: 16, text: nil, data: VerseAnnotationData(strongs: "H7225")),
                VerseAnnotation(type: .strongs, start: 17, end: 20, text: nil, data: VerseAnnotationData(strongs: "H430")),
                VerseAnnotation(type: .redLetter, start: 3, end: 28, text: nil, data: nil),
            ])
        }
        // A highlight from "beginning" on, after the words tapped; and one
        // over "In the", before them.
        let after = tagged(1), before = tagged(2)
        let highlights = [
            after.ref: [HighlightEntry(setId: "test", ref: after.ref, sc: 7, ec: 20)],
            before.ref: [HighlightEntry(setId: "test", ref: before.ref, sc: 0, ec: 6)],
        ]
        var opened: [AnnotatedWord] = []
        let (window, textView, coordinator) = try await host(
            [after, before], highlights: highlights, markers: [:], onShowStrongs: { opened.append($0) }
        )
        defer { window.isHidden = true }
        let string = textView.attributedText.string as NSString
        let thick = NSUnderlineStyle.thick.rawValue
        func underline(at index: Int) -> Int? {
            textView.textStorage.attribute(.underlineStyle, at: index, effectiveRange: nil) as? Int
        }
        for (verse, offsets) in [(after, [0, 4]), (before, [10])] {
            let range = try XCTUnwrap(coordinator.verseTextRanges[verse.ref])
            let lookup = NSRange(location: range.location, length: 16)
            let god = NSRange(location: range.location + 17, length: 3)
            XCTAssertEqual(string.substring(with: lookup), "In the beginning")
            for offset in offsets {
                // Its attributes change inside it: the tap's own run is part of it.
                var tappedRun = NSRange()
                _ = textView.attributedText.attributes(at: lookup.location + offset, effectiveRange: &tappedRun)
                XCTAssertNotEqual(tappedRun, lookup, "a fixture whose lookup is parted")
                let glyphs = textView.layoutManager.glyphRange(
                    forCharacterRange: NSRange(location: lookup.location + offset, length: 1), actualCharacterRange: nil
                )
                let rect = textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
                coordinator.handleTap(TapAt(CGPoint(
                    x: rect.midX + textView.textContainerInset.left, y: rect.midY + textView.textContainerInset.top
                )))
                XCTAssertEqual(opened.last?.strongs, ["H7225"], "verse \(verse.verse), tapped at \(offset)")
                for index in lookup.location..<NSMaxRange(lookup) {
                    XCTAssertEqual(
                        underline(at: index), thick,
                        "verse \(verse.verse), tapped at \(offset): \(string.substring(with: NSRange(location: index, length: 1))) at \(index - lookup.location)"
                    )
                }
                for index in god.location..<NSMaxRange(god) {
                    XCTAssertNotEqual(underline(at: index), thick, "God is another lookup")
                }
                coordinator.clearLookedUpWord()
                for index in lookup.location..<NSMaxRange(lookup) {
                    XCTAssertNotEqual(underline(at: index), thick, "put back")
                }
            }
        }
        XCTAssertEqual(opened.count, 3)
    }
}

/// The chapter view redraws when its markers, or whether cross-references
/// are drawn, change.
@MainActor
final class ChapterTextViewMarkerKeyTests: XCTestCase {
    private func key(_ markers: [Int: [LampReaderFootnoteMarks.Insertion]], shows: Bool = true, generation: Int = 0) -> String {
        let reader = ChapterTextView(
            verses: [TranslationVerse(translationId: "test", ref: 43_011_035, book: 43, chapter: 11, verse: 35, text: "Jesus wept.")],
            headings: [], fontSize: 17, bookName: "John", chapter: 11,
            showBookTitle: false, showStrongsHints: false, highlightsByVerse: [:],
            onAddNote: { _ in }, onShowStrongs: { _ in },
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: nil, isUserScrolling: false,
            contentGeneration: generation, markers: markers, showsCrossReferenceMarkers: shows
        )
        return reader.makeCoordinator().buildKey()
    }

    func testMarkersAndTheHideFlagChangeTheKey() {
        let one = [43_011_035: markerInsertions("Jesus wept.", footnotes: [5])]
        XCTAssertNotEqual(key([:]), key(one), "markers redraw")
        XCTAssertNotEqual(key(one), key([43_011_035: markerInsertions("Jesus wept.", footnotes: [11])]), "a moved marker redraws")
        XCTAssertNotEqual(key(one), key(one, shows: false), "the hide flag redraws")
        XCTAssertEqual(key(one), key(one))
        XCTAssertNotEqual(key(one), key(one, generation: 1), "a new edition can keep the same marker positions")
    }
}

/// A reading's markers decoded from its verses' stored columns, through
/// core, in the loads that read them.
final class ReaderApparatusDecodingTests: XCTestCase {
    private func verse(
        _ text: String, ref: Int = 19_023_001, footnotes: String? = nil, refs: String? = nil,
        crossReferences: String? = nil, poetry: String? = nil
    ) -> TranslationVerse {
        var verse = TranslationVerse(
            translationId: "TEST", ref: ref, book: ref / 1_000_000, chapter: ref / 1_000 % 1_000, verse: ref % 1_000,
            text: text, crossReferencesJson: crossReferences
        )
        verse.footnotesJson = footnotes
        verse.footnoteRefsJson = refs
        verse.poetryJson = poetry
        return verse
    }

    /// A footnote stored at a line's first letter is drawn at the end of the
    /// line before, before the space drawn as its newline, where core's
    /// runs hold it.
    func testALineStartMarkDrawsAtTheEndOfTheLineBefore() async throws {
        let text = "The LORD is my shepherd; I shall not want."
        let line = (text as NSString).range(of: "I shall").location
        let one = verse(
            text,
            footnotes: #"[{"id":"a","content":"Or my Shepherd"}]"#,
            refs: #"[{"id":"a","offset":\#(line)}]"#,
            poetry: #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":\#(line),"indent":2}]}"#
        )
        let loaded = try await ReaderView.LoadedVerses([one], translationId: "TEST")
        let markers = try XCTUnwrap(loaded.markers[one.ref])
        XCTAssertEqual(markers, [.init(location: line - 1, index: 0, label: "1")])
    }

    /// A quotation with no joining space can prompt core to insert a break.
    /// The phone draws only explicit lines, so the mark still follows "Sing".
    func testMarkerInQuotedPoetryCountsOnlyBreaksThePhoneDraws() async throws {
        let one = verse(
            "He said:“Sing aloud.”",
            footnotes: #"[{"id":"a","content":"Or shout"}]"#,
            refs: #"[{"id":"a","offset":13}]"#,
            poetry: #"{"indent":1}"#
        )
        let loaded = try await ReaderView.LoadedVerses([one], translationId: "TEST")
        let markers = try XCTUnwrap(loaded.markers[one.ref])
        XCTAssertEqual(markers, [.init(location: "He said:“Sing".utf16.count, index: 0, label: "1")])
    }

    /// One stored inside a pointed letter is drawn after the letter and its
    /// points: core's offsets count code points, the reader's UTF-16.
    func testAMarkInsideAPointedLetterDrawsAfterIt() async throws {
        // bet, dagesh, sheva: one Character, three code points; then resh
        let text = "\u{05D1}\u{05BC}\u{05B0}\u{05E8}\u{05B5}\u{05D0}\u{05E9}\u{05C1}\u{05B4}\u{05D9}\u{05EA} \u{05D1}\u{05BC}\u{05B8}\u{05E8}\u{05B8}\u{05D0}"
        let one = verse(
            text, ref: 1_001_001,
            footnotes: #"[{"id":"a","content":"Or In the beginning of"}]"#,
            refs: #"[{"id":"a","offset":1}]"#,
            crossReferences: #"[{"offset":13,"label":"b","refs":[{"sv":43001001}]}]"#
        )
        let loaded = try await ReaderView.LoadedVerses([one], translationId: "TEST")
        let apparatus = try XCTUnwrap(loaded.apparatus[one.ref])
        let markers = try XCTUnwrap(loaded.markers[one.ref])
        // The cross-reference at code point 13, inside the second word's
        // bet (12…14): at that letter's end, UTF-16 15
        XCTAssertEqual(markers, [
            .init(location: 15, kind: .crossReference, index: 0, order: 1, label: "b"),
            .init(location: 3, index: 0, order: 0, label: "1"),
        ])
        XCTAssertEqual(apparatus.crossReferences.first?.references.first?.translationID, "TEST")
    }

    /// A column that is NULL, or doesn't read, is none: no markers, nothing
    /// held, no trap. One that reads beside one that doesn't keeps its own.
    func testANullOrMalformedColumnGivesNoMarkers() async throws {
        let plain = verse("Jesus wept.", ref: 43_011_035)
        let broken = verse(
            "Jesus wept.", footnotes: "[{", refs: #"{"id":"a"}"#, crossReferences: #"[{"offset":"x"}, 7, null]"#
        )
        let held = try await ReaderView.LoadedVerses([broken, plain], translationId: "TEST")
        XCTAssertTrue(held.apparatus.isEmpty)
        XCTAssertTrue(held.markers.isEmpty)

        let half = verse(
            "Jesus wept.", footnotes: #"[{"id":"a","content":"Wept aloud"}]"#, refs: #"[{"id":"a","offset":5}]"#,
            crossReferences: "not json"
        )
        let loaded = try await ReaderView.LoadedVerses([half], translationId: "TEST")
        let apparatus = try XCTUnwrap(loaded.apparatus[half.ref])
        let markers = try XCTUnwrap(loaded.markers[half.ref])
        XCTAssertEqual(markers, [.init(location: 5, index: 0, label: "1")])
        XCTAssertTrue(apparatus.crossReferences.isEmpty)
    }

    /// A footnote no reference names is marked at the verse's end, by core,
    /// after those that are.
    func testAnUnreferencedFootnoteIsMarkedAtTheVersesEnd() async throws {
        let text = "I will bless the Lord at all times"
        let one = verse(
            text,
            footnotes: #"[{"id":"1","content":"Abimelech: or, Achish"},{"id":"2","content":"Or praise"}]"#,
            refs: #"[{"id":"2","offset":7}]"#
        )
        let loaded = try await ReaderView.LoadedVerses([one], translationId: "TEST")
        let apparatus = try XCTUnwrap(loaded.apparatus[one.ref])
        let markers = try XCTUnwrap(loaded.markers[one.ref])
        XCTAssertEqual(markers, [
            .init(location: (text as NSString).length, index: 1, label: "2"),
            .init(location: 7, index: 0, label: "1"),
        ])
        XCTAssertEqual(apparatus.footnoteReferences.last?.footnoteID, "1")
        let link = LampReaderNoteLink(verse: one.ref, kind: .footnote, index: 1)
        XCTAssertEqual(loaded.openedNote(link, showsCrossReferences: true)?.content,
                       .footnote(number: 2, LampVerseFootnote(id: "1", content: "Abimelech: or, Achish")))
    }

    /// A reference naming no footnote the verse has draws no marker and
    /// takes no number; the others keep their indices (found by Codex).
    func testAReferenceNamingNoFootnoteDrawsNoMarker() async throws {
        let one = verse(
            "Jesus wept.", ref: 43_011_035,
            footnotes: #"[{"id":"a","content":"Wept aloud"}]"#,
            refs: #"[{"id":"missing","offset":0},{"id":"a","offset":5}]"#
        )
        let loaded = try await ReaderView.LoadedVerses([one], translationId: "TEST")
        let apparatus = try XCTUnwrap(loaded.apparatus[one.ref])
        let markers = try XCTUnwrap(loaded.markers[one.ref])
        XCTAssertEqual(apparatus.footnoteReferences.count, 2)
        XCTAssertEqual(markers, [.init(location: 5, index: 1, order: 0, label: "1")])
    }

    /// Both loads decode the apparatus with the verses: a chapter, and a
    /// plan reading. Bundled BSB Psalm 34:1 has two footnotes at its start;
    /// a note no reference names is marked at its verse's end.
    func testTheLoadsDecodeTheApparatus() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let ref = 19_034_001
        let chapter = try await ReaderView.VerseFetch.chapter(translationId: "BSB", book: 19, chapter: 34).run()
        try XCTSkipIf(chapter.verses.isEmpty, "No bundled BSB")
        XCTAssertEqual(chapter.markers[ref], [
            .init(location: 0, index: 1, label: "2"),
            .init(location: 0, index: 0, label: "1"),
        ])
        XCTAssertEqual(chapter.apparatus[ref]?.footnotes.count, 2)

        let reading = try await ReaderView.VerseFetch.planReading(translationId: "BSB", startRef: ref, endRef: 19_034_010).run()
        XCTAssertEqual(reading.markers[ref], chapter.markers[ref])
        XCTAssertTrue(reading.apparatus.keys.allSatisfy { (ref...19_034_010).contains($0) })

        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try UserModulesFixture.addTranslation("NOTED", in: db)
            try db.execute(sql: """
                INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text, footnotes_json)
                VALUES ('NOTED', ?, 19, 34, 1, 'I will bless the Lord', '[{"id":"1","type":"translation","content":"Or praise"}]')
                """, arguments: [ref])
            try db.execute(sql: """
                INSERT INTO translation_books (id, translation_id, book_number, book_id, name, testament, chapter_count)
                VALUES ('NOTED:19', 'NOTED', 19, 'Psa', 'Psalms', 'OT', 150)
                """)
        }
        try await UserModulesFixture.move([.translation], in: store)
        let range = try await ReaderView.VerseFetch.range(translationId: "NOTED", startRef: ref, endRef: ref)
            .run(database: TranslationDatabase(userDb: store))
        XCTAssertEqual(range.markers[ref], [
            .init(location: ("I will bless the Lord" as NSString).length, index: 0, label: "1"),
        ])
    }
}

extension ReaderMarkerDrawingTests {
    /// A real bundled verse's footnotes drawn through the load: BSB Psalm
    /// 34:1's two at its start, numbered 1 and 2, each opening its note.
    /// The verse is poetry where the bundle gives it lines (a rebuilt BSB
    /// does), each line's space before it drawn as a break.
    func testABundledVerseDrawsItsFootnoteMarkers() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let ref = 19_034_001
        let loaded = try await ReaderView.VerseFetch.chapter(translationId: "BSB", book: 19, chapter: 34).run()
        let one = try XCTUnwrap(loaded.verses.first { $0.ref == ref }, "No bundled BSB")
        let (window, textView, coordinator) = try await host(
            Array(loaded.verses.prefix(3)), markers: loaded.markers, showsCrossReferences: false
        )
        defer { window.isHidden = true }
        let range = try XCTUnwrap(coordinator.verseTextRanges[ref])
        let string = textView.attributedText.string as NSString
        let words = Self.drawn(one.text, linesAt: one.poetryLines?.map(\.offset) ?? [])
        XCTAssertEqual(string.substring(with: range), "12" + words)
        let ids = (0..<2).map {
            textView.attributedText.attribute(.readerMarker, at: range.location + $0, effectiveRange: nil) as? LampReaderNoteLink
        }
        XCTAssertEqual(ids, [
            LampReaderNoteLink(verse: ref, kind: .footnote, index: 0), LampReaderNoteLink(verse: ref, kind: .footnote, index: 1),
        ])
        let note = try XCTUnwrap(loaded.openedNote(.init(verse: ref, kind: .footnote, index: 1), showsCrossReferences: false))
        guard case .footnote(_, let footnote) = note.content else { return XCTFail("not a footnote") }
        XCTAssertTrue(footnote.content.hasPrefix("This psalm is an acrostic"))
        XCTAssertEqual(ReaderVerseBody(textView.attributedText, range: range).text, words)
    }

    /// `text` with the space before each line's offset (in code points) a
    /// break, as a poetry verse is drawn.
    private static func drawn(_ text: String, linesAt offsets: [Int]) -> String {
        var scalars = Array(text.unicodeScalars)
        for offset in offsets where offset > 0 { scalars[offset - 1] = "\n" }
        var string = ""
        string.unicodeScalars.append(contentsOf: scalars)
        return string
    }
}

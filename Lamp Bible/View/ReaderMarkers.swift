//
//  ReaderMarkers.swift
//  Lamp Bible
//
//  A translation's footnote and cross-reference markers in the reader: the
//  characters drawn among a verse's words, and the one map every consumer of
//  the reader's offsets goes through to leave them out
//  (Documentation/TranslationApparatusPlan.md).
//

import Foundation
import UIKit
import UniformTypeIdentifiers

extension NSAttributedString.Key {
    /// A footnote's or cross-reference's marker drawn among a verse's words:
    /// its value the `ReaderNoteID` a tap on it opens. Characters carrying it
    /// are the reader's, not the translation's: highlights, selections,
    /// Copy and Search leave them out (`ReaderVerseBody`).
    static let readerMarker = NSAttributedString.Key("LampReaderMarker")
}

/// One marker to draw in a verse, as the app hands it to `ChapterTextView`.
struct ReaderMarker: Hashable, Sendable {
    enum Kind: Int, Hashable, Comparable, Sendable {
        case footnote
        case crossReference

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let kind: Kind
    /// Which of the verse's notes of its kind: an index into its apparatus's
    /// `footnoteReferences` for a footnote, `crossReferences` for a
    /// cross-reference, as core's `LampVerseLayout.Mark.index` is.
    let index: Int
    /// Where it is drawn, in UTF-16 into the verse's text as stored. One
    /// inside a Character is drawn at that Character's end, and one past the
    /// text not at all.
    let utf16Offset: Int
    /// A cross-reference's printed label, drawn as it is; nil draws a
    /// dagger. A footnote's is not read: footnotes are numbered 1, 2, … in
    /// the order drawn in the verse.
    let label: String?

    init(kind: Kind, index: Int, utf16Offset: Int, label: String? = nil) {
        self.kind = kind
        self.index = index
        self.utf16Offset = utf16Offset
        self.label = label
    }
}

/// The note a marker opens: a verse, a kind and which of its notes of that
/// kind. What a marker's `.readerMarker` attribute holds.
struct ReaderNoteID: Hashable, Identifiable, Sendable {
    let ref: Int
    let kind: ReaderMarker.Kind
    let index: Int

    var id: Self { self }
}

/// Where a verse's markers are drawn and what each shows.
enum ReaderMarkerLayout {
    /// The dagger a cross-reference with no label of its own shows.
    static let dagger = "\u{2020}"
    /// The bidi isolate a right-to-left verse holds each label in.
    static let firstStrongIsolate = "\u{2068}"
    static let popDirectionalIsolate = "\u{2069}"

    /// Whether `text` runs right to left, by Unicode's first-strong rule:
    /// its first letter, or a direction mark before it, is right to left.
    /// Numerals, punctuation and text already held in an isolate are passed
    /// over (found by Codex).
    static func isRightToLeft(_ text: String) -> Bool {
        var depth = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x2066...0x2068: depth += 1; continue
            case 0x2069: depth = max(0, depth - 1); continue
            default: break
            }
            if depth == 0, let rightToLeft = strongDirection(scalar) { return rightToLeft }
        }
        return false
    }

    /// Whether the last strong letter of `text` (the words before a marker)
    /// runs right to left; nil with none. Text held in an isolate is passed
    /// over.
    static func endsRightToLeft(_ text: String) -> Bool? {
        var depth = 0
        for scalar in text.unicodeScalars.reversed() {
            switch scalar.value {
            case 0x2069: depth += 1; continue
            case 0x2066...0x2068: depth = max(0, depth - 1); continue
            default: break
            }
            if depth == 0, let rightToLeft = strongDirection(scalar) { return rightToLeft }
        }
        return nil
    }

    /// true for a right-to-left letter or mark, false for a left-to-right
    /// one, nil for numerals, punctuation, spaces and combining marks.
    private static func strongDirection(_ scalar: Unicode.Scalar) -> Bool? {
        switch scalar.value {
        case 0x200E: return false
        case 0x200F, 0x061C: return true
        default: break
        }
        guard scalar.properties.isAlphabetic,
              scalar.properties.generalCategory != .nonspacingMark,
              scalar.properties.generalCategory != .spacingMark,
              scalar.properties.generalCategory != .enclosingMark
        else { return nil }
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
            return true
        default:
            return false
        }
    }

    struct Drawn: Equatable {
        let kind: ReaderMarker.Kind
        let index: Int
        /// In UTF-16 into the verse's text, on a Character boundary.
        let utf16Offset: Int
        let label: String
    }

    /// The markers of `verseText` to draw, in the order drawn: by place, and
    /// at one place footnotes before cross-references, each in the order
    /// given. Cross-references are left out unless `showsCrossReferences`.
    /// Footnotes are numbered 1, 2, … in that order; a cross-reference shows
    /// its label, or a dagger.
    static func drawn(_ markers: [ReaderMarker], in verseText: String, showsCrossReferences: Bool) -> [Drawn] {
        let shown = markers.filter { showsCrossReferences || $0.kind != .crossReference }
        guard !shown.isEmpty else { return [] }
        let length = verseText.utf16.count
        // Each Character's end, in UTF-16: a marker inside one goes there.
        var ends: [Int] = [0]
        var end = 0
        for character in verseText {
            end += character.utf16.count
            ends.append(end)
        }
        let placed = shown.compactMap { marker -> (ReaderMarker, Int)? in
            guard marker.utf16Offset >= 0, marker.utf16Offset <= length,
                  let place = ends.first(where: { $0 >= marker.utf16Offset }) else { return nil }
            return (marker, place)
        }
        .sorted { lhs, rhs in
            (lhs.1, lhs.0.kind, lhs.0.index) < (rhs.1, rhs.0.kind, rhs.0.index)
        }
        var footnotes = 0
        return placed.map { marker, place in
            let label: String
            switch marker.kind {
            case .footnote:
                footnotes += 1
                label = String(footnotes)
            case .crossReference:
                label = marker.label.flatMap { $0.isEmpty ? nil : $0 } ?? dagger
            }
            return Drawn(kind: marker.kind, index: marker.index, utf16Offset: place, label: label)
        }
    }

    /// Puts `drawn` into `result`, whose verse text starts at `verseStart`,
    /// from the back, so each goes where the verse's own text puts it. A
    /// marker takes only the paragraph style of the character before it
    /// (the one at its place when it is first in the verse), then
    /// `attributes` and its `.readerMarker`: never a word's tag, its hint or
    /// a highlight.
    ///
    /// In a verse whose text runs right to left (`rightToLeft`), a label
    /// sharing its place with another, after right-to-left words, is held
    /// in a bidi isolate (FSI … PDI),
    /// which take its attributes: two
    /// markers at one place otherwise join one left-to-right run of
    /// numerals, and 2 drew to the right of 1, read first (core's rule for
    /// both apps; TAHOT 1 Sam 9:1).
    static func insert(
        _ drawn: [Drawn],
        into result: NSMutableAttributedString,
        verseStart: Int,
        ref: Int,
        fallbackStyle: NSParagraphStyle,
        rightToLeft: Bool = false,
        attributes: (Drawn) -> [NSAttributedString.Key: Any]
    ) {
        for marker in drawn.reversed() {
            let location = verseStart + marker.utf16Offset
            guard location <= result.length else { continue }
            let source = location > verseStart ? location - 1 : location
            let style = source < result.length
                ? (result.attribute(.paragraphStyle, at: source, effectiveRange: nil) as? NSParagraphStyle) ?? fallbackStyle
                : fallbackStyle
            var markerAttributes = attributes(marker)
            markerAttributes[.paragraphStyle] = style
            markerAttributes[.readerMarker] = ReaderNoteID(ref: ref, kind: marker.kind, index: marker.index)
            // Isolated only after right-to-left words (or at the start of
            // the verse): after a Latin word in a Hebrew verse the label
            // joins that word's run, which keeps it at the word's end
            // ("LORD¹"), where an isolate drew it at the start (Codex)
            // and only where another marker shares its place: a lone one
            // draws as it always has
            let isolate = rightToLeft && !marker.label.isEmpty
                && drawn.contains(where: { $0 != marker && $0.utf16Offset == marker.utf16Offset })
                && endsRightToLeft((result.string as NSString).substring(with: NSRange(location: verseStart, length: location - verseStart))) != false
            let label = NSMutableAttributedString(
                string: isolate ? firstStrongIsolate + marker.label + popDirectionalIsolate : marker.label,
                attributes: markerAttributes
            )
            // Markers at one place drawn apart, so footnotes 1 and 2 don't
            // read as a 12: a kern after this one's last letter, which adds
            // no character (found by Codex). So too the last marker before a
            // verse's first word, which would otherwise touch it ("2I").
            let beforeMarker = location < result.length
                && result.attribute(.readerMarker, at: location, effectiveRange: nil) != nil
            let beforeFirstWord = marker.utf16Offset == 0 && location < result.length
                && !(result.string as NSString).substring(with: NSRange(location: location, length: 1))
                    .unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains)
            if beforeMarker || beforeFirstWord, label.length > 0 {
                let size = (markerAttributes[.font] as? UIFont)?.pointSize ?? 10
                // On the label's own last letter; in an isolate on its
                // closing PDI, which takes the verse's direction, so the
                // space falls on the side facing what follows (on a digit
                // inside the left-to-right isolate it fell on the far side,
                // found by Codex)
                let last = isolate
                    ? NSRange(location: label.length - (popDirectionalIsolate as NSString).length, length: (popDirectionalIsolate as NSString).length)
                    : (marker.label as NSString).rangeOfComposedCharacterSequence(at: label.length - 1)
                label.addAttribute(.kern, value: size * 0.3, range: last)
            }
            result.insert(label, at: location)
        }
    }
}

/// A verse as drawn, read back without its markers: the one map between the
/// drawn text, which UIKit counts, and the verse's own words, which
/// highlights and selections count. All offsets UTF-16, from the verse's
/// start.
struct ReaderVerseBody: Equatable {
    /// A marker drawn in the verse: where it stands among the words, and
    /// how many units it draws.
    struct Marker: Equatable {
        /// In `text`: the offset of the words it stands before.
        let place: Int
        let length: Int
    }

    /// The verse's drawn words, its markers left out.
    let text: String
    /// In order drawn.
    let markers: [Marker]

    init(text: String, markers: [Marker]) {
        self.text = text
        self.markers = markers
    }

    /// The verse drawn at `range` of `attributed`.
    init(_ attributed: NSAttributedString, range: NSRange) {
        let string = attributed.string as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= string.length else {
            self.init(text: "", markers: [])
            return
        }
        var text = ""
        var markers: [Marker] = []
        var removed = 0
        attributed.enumerateAttribute(.readerMarker, in: range) { value, run, _ in
            if value != nil {
                markers.append(Marker(place: run.location - range.location - removed, length: run.length))
                removed += run.length
            } else {
                text += string.substring(with: run)
            }
        }
        self.init(text: text, markers: markers)
    }

    /// The offset into `text` of an offset into the drawn verse: one inside
    /// a marker, or just before it, is the marker's place.
    func textOffset(drawn offset: Int) -> Int {
        var shift = 0
        for marker in markers {
            let start = marker.place + shift
            if offset <= start { break }
            if offset < start + marker.length { return marker.place }
            shift += marker.length
        }
        return max(0, offset - shift)
    }

    /// The drawn offset of an offset into `text`: after any markers standing
    /// there when `afterMarkers`, else before them.
    func drawnOffset(text offset: Int, afterMarkers: Bool) -> Int {
        var shift = 0
        for marker in markers {
            guard marker.place < offset || (afterMarkers && marker.place == offset) else { break }
            shift += marker.length
        }
        return offset + shift
    }

    /// The drawn range of a range of `text`: its start after the markers at
    /// it, its end before them, so a highlight on a word leaves a marker
    /// either side of it bare and one inside it is taken in.
    func drawnRange(text range: NSRange) -> NSRange {
        let start = drawnOffset(text: range.location, afterMarkers: true)
        guard range.length > 0 else { return NSRange(location: start, length: 0) }
        let end = drawnOffset(text: NSMaxRange(range), afterMarkers: false)
        return NSRange(location: start, length: max(0, end - start))
    }

    /// `drawnRange(text:)` in pieces, without the markers inside it: where
    /// an underline goes.
    func drawnWordRanges(text range: NSRange) -> [NSRange] {
        let whole = drawnRange(text: range)
        guard whole.length > 0 else { return [] }
        var pieces: [NSRange] = []
        var location = whole.location
        var shift = 0
        for marker in markers {
            let start = marker.place + shift
            shift += marker.length
            let end = start + marker.length
            guard end > whole.location else { continue }
            guard start < NSMaxRange(whole) else { break }
            if start > location { pieces.append(NSRange(location: location, length: start - location)) }
            location = max(location, end)
        }
        if NSMaxRange(whole) > location {
            pieces.append(NSRange(location: location, length: NSMaxRange(whole) - location))
        }
        return pieces
    }

    /// The text of `range` of `attributed` without the markers in it: what
    /// Copy and Search take.
    static func words(in attributed: NSAttributedString, range: NSRange) -> String {
        stripped(attributed, range: range).string
    }

    /// `range` of `attributed` with its markers taken out.
    static func stripped(_ attributed: NSAttributedString, range: NSRange) -> NSAttributedString {
        let range = NSIntersectionRange(range, NSRange(location: 0, length: attributed.length))
        let result = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: range))
        var markers: [NSRange] = []
        result.enumerateAttribute(.readerMarker, in: NSRange(location: 0, length: result.length)) { value, run, _ in
            if value != nil { markers.append(run) }
        }
        for run in markers.reversed() { result.deleteCharacters(in: run) }
        return result
    }

    /// `range` of `text` on `pasteboard`, without its markers: as plain
    /// text, and as rich text where it can be written.
    /// A selection of markers alone leaves the pasteboard as it was (found
    /// by Codex).
    static func copyWords(of text: NSAttributedString, range: NSRange, to pasteboard: UIPasteboard) {
        let words = stripped(text, range: range)
        guard words.length > 0 else { return }
        var item: [String: Any] = [UTType.utf8PlainText.identifier: words.string]
        if let rtf = try? words.data(
            from: NSRange(location: 0, length: words.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        ) {
            item[UTType.rtf.identifier] = rtf
        }
        pasteboard.items = [item]
    }

    /// Whether `range` of `attributed` holds a marker.
    static func containsMarker(_ attributed: NSAttributedString, range: NSRange) -> Bool {
        let range = NSIntersectionRange(range, NSRange(location: 0, length: attributed.length))
        guard range.length > 0 else { return false }
        var found = false
        attributed.enumerateAttribute(.readerMarker, in: range) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }
}

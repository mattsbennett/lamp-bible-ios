//
//  StrongsParser.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-29.
//

import Foundation
import LampCore
import LampModuleKit

/// Represents a word or segment from an annotated verse
struct AnnotatedWord: Identifiable {
    let id = UUID()
    let text: String              // The displayed word (e.g., "created")
    let strongs: [String]         // Strong's numbers (e.g., ["H853", "H1254"])
    let morphology: String?       // Morphology code (e.g., "TH8804")
    let isAnnotated: Bool         // true if has Strong's numbers
    /// The word's English in this verse, where the text gives it (TAHOT, TAGNT).
    var gloss: String? = nil
    /// The word's lettered numbers (H1254A), one per key of `strongs` that
    /// has one, the letter's case kept: where its lexicon opens.
    var subKeys: [String] = []
}

/// A word's keys as the reader looks them up: each of a tagged word's
/// numbers apart ("H9002,H1719" is two), split as core's
/// `LampStrongsKey.readerLookupKeys` splits them and without the markers it
/// leaves out (H853), but as written: a padded key still finds a dictionary
/// that stores it padded.
func readerWordKeys(_ strongs: String?) -> [String] {
    guard let strongs else { return [] }
    var seen = Set<String>()
    return strongs.split { $0 == "," || $0 == ";" || $0 == "|" || $0.isWhitespace }
        .map(String.init)
        .filter { !LampStrongsKey.readerLookupKeys([$0]).isEmpty && seen.insert($0).inserted }
}

/// Parses verse text containing Strong's annotations
/// Format: {word|strongs} or {word|strongs|morph} or plain text
/// Example: {In the beginning|H7225} {God|H430} {created|H853,H1254|TH8804}
func parseAnnotatedVerse(_ rawText: String) -> [AnnotatedWord] {
    var words: [AnnotatedWord] = []

    // Pattern: {word|strongs} or {word|strongs|morph}
    let pattern = #"\{([^|]+)\|([^|}]+)(?:\|([^}]+))?\}"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
        // If regex fails, return the whole text as unannotated
        return [AnnotatedWord(text: rawText, strongs: [], morphology: nil, isAnnotated: false)]
    }

    var lastEnd = rawText.startIndex
    let nsRange = NSRange(rawText.startIndex..., in: rawText)

    regex.enumerateMatches(in: rawText, range: nsRange) { match, _, _ in
        guard let match = match else { return }
        guard let matchRange = Range(match.range, in: rawText) else { return }

        // Add any plain text before this match
        if lastEnd < matchRange.lowerBound {
            let plainText = String(rawText[lastEnd..<matchRange.lowerBound])
            if !plainText.isEmpty {
                words.append(AnnotatedWord(text: plainText, strongs: [], morphology: nil, isAnnotated: false))
            }
        }

        // Extract groups
        guard let wordRange = Range(match.range(at: 1), in: rawText),
              let strongsRange = Range(match.range(at: 2), in: rawText) else {
            return
        }

        let word = String(rawText[wordRange])
        let strongsList = String(rawText[strongsRange]).split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        let morph: String? = match.range(at: 3).location != NSNotFound
            ? Range(match.range(at: 3), in: rawText).map { String(rawText[$0]) }
            : nil

        words.append(AnnotatedWord(text: word, strongs: strongsList, morphology: morph, isAnnotated: true))

        lastEnd = matchRange.upperBound
    }

    // Add any trailing plain text (punctuation, etc.)
    if lastEnd < rawText.endIndex {
        let plainText = String(rawText[lastEnd...])
        if !plainText.isEmpty {
            words.append(AnnotatedWord(text: plainText, strongs: [], morphology: nil, isAnnotated: false))
        }
    }

    // If no annotations found, return whole text as unannotated
    if words.isEmpty {
        return [AnnotatedWord(text: rawText, strongs: [], morphology: nil, isAnnotated: false)]
    }

    return words
}

/// Check if a verse text contains Strong's annotations
func hasStrongsAnnotations(_ text: String) -> Bool {
    return text.contains("{") && text.contains("|")
}

/// Strip Strong's annotations from text, returning plain text
func stripStrongsAnnotations(_ text: String) -> String {
    guard hasStrongsAnnotations(text) else { return text }

    let words = parseAnnotatedVerse(text)
    return words.map { $0.text }.joined()
}

// MARK: - Offsets into a translation verse

extension LampVerseOffsets {
    /// The code points of every Character a stored range touches: its start
    /// moved back to the start of the Character it falls in, its end on to
    /// the end of its own, so a range never splits a letter from its points.
    /// Core's collector writes ranges on Character boundaries; only outside
    /// data falls inside one. Nil where either end is outside the text or
    /// they are out of order.
    func scalarsCoveringCharacters(from start: Int, to end: Int) -> Range<Int>? {
        guard start <= end,
              let first = characterOffset(ofScalar: start),
              let lower = scalarOffset(ofCharacter: first),
              let last = characterOffset(ofScalar: end)
        else { return nil }
        if isCharacterBoundary(scalar: end) { return lower..<end }
        guard let upper = scalarOffset(ofCharacter: last + 1) else { return nil }
        return lower..<upper
    }

    /// The UTF-16 range of every Character a stored range of code points
    /// touches (`scalarsCoveringCharacters`), for an attributed string.
    func utf16RangeCoveringCharacters(from start: Int, to end: Int) -> NSRange? {
        guard let scalars = scalarsCoveringCharacters(from: start, to: end),
              let lower = utf16Offset(ofScalar: scalars.lowerBound),
              let upper = utf16Offset(ofScalar: scalars.upperBound)
        else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    /// The UTF-16 place of an insertion point at `offset` code points: after
    /// the whole letter where it falls inside one, never between a letter
    /// and its marks. Nil outside the text.
    func utf16InsertionPoint(atScalar offset: Int) -> Int? {
        guard offset >= 0, offset <= scalarCount else { return nil }
        if isCharacterBoundary(scalar: offset) { return utf16Offset(ofScalar: offset) }
        guard let character = characterOffset(ofScalar: offset),
              let after = scalarOffset(ofCharacter: character + 1) else { return nil }
        return utf16Offset(ofScalar: after)
    }

    /// The text of a range of code points.
    ///
    /// By its UTF-16 places, which the table gives at once: core's
    /// `substring(fromScalar:to:)` walks from the verse's start, and a run
    /// for each of a dense verse's tags made that quadratic (LXX 1 Kgs 12:24,
    /// 985 tags: 311 ms).
    func string(_ scalars: Range<Int>) -> String {
        guard let lower = utf16Offset(ofScalar: scalars.lowerBound),
              let upper = utf16Offset(ofScalar: scalars.upperBound), lower <= upper
        else { return "" }
        return (text as NSString).substring(with: NSRange(location: lower, length: upper - lower))
    }

    /// A stored offset held to the text, as the reader always has: one past
    /// the end is the end.
    func clamped(_ offset: Int) -> Int {
        min(max(offset, 0), scalarCount)
    }
}

/// A piece of a translation verse as the reader draws it: plain, or one
/// annotation's words, with whether it falls in the words of Christ.
struct TranslationVerseRun: Equatable {
    enum Kind: Equatable {
        case plain
        /// Words tagged with Strong's numbers; every tag that starts with
        /// them, so a word tagged twice opens both.
        case strongs([String], morphology: String?)
        case added
        case divineName
        /// A footnote's, a selah's or a variant's words, drawn as text.
        case other
    }

    let text: String
    let kind: Kind
    let isRedLetter: Bool
    /// A Strong's run's English in this verse, where its tags give one
    /// (TAHOT, TAGNT): the first tag's that does.
    var gloss: String? = nil
    /// A Strong's run's lettered numbers (H1254A), one per key of its tags
    /// that has one (`LampSubMeaning.key`), the letter's case kept.
    var subKeys: [String] = []

    /// The word the reader opens when this run is tapped: its keys apart and
    /// as written (`readerWordKeys`; "H9002,H1719" is two). Nil for a run
    /// that isn't tagged, or whose only key is one the reader never looks up
    /// (H853), as on the Mac: drawn as plain text, it opens no empty sheet.
    var readerWord: AnnotatedWord? {
        guard case .strongs(let strongs, let morphology) = kind else { return nil }
        let keys = readerWordKeys(strongs.joined(separator: ","))
        guard !keys.isEmpty else { return nil }
        return AnnotatedWord(
            text: text, strongs: keys, morphology: morphology, isAnnotated: true,
            gloss: gloss, subKeys: subKeys
        )
    }
}

enum TranslationVerseText {
    /// A verse's text in the pieces the reader draws, each annotation's
    /// words sliced where its offsets put them. The offsets count code
    /// points (`LampVerseOffsets`); counted as Characters they landed words
    /// early in pointed Hebrew and decomposed Greek, and a tap opened the
    /// wrong word. One inside a Character takes in the whole Character.
    /// The pieces read as the verse's text, every code point once.
    static func runs(of text: String, annotations: [VerseAnnotation]) -> [TranslationVerseRun] {
        let offsets = LampVerseOffsets(text)
        let annotations = inCodePoints(annotations, of: offsets)
        func covering(_ annotation: VerseAnnotation) -> Range<Int>? {
            offsets.scalarsCoveringCharacters(from: offsets.clamped(annotation.start), to: offsets.clamped(annotation.end))
        }

        // By where they start; rounded onto the same letter, by where they
        // start as stored, so the list's order never decides which keeps the
        // letter (found by Codex); at the same place a Strong's tag first,
        // which can be tapped, before a styling one.
        let placed = annotations.compactMap { annotation in covering(annotation).map { (annotation, $0) } }
            .sorted { a, b in
                if a.1.lowerBound != b.1.lowerBound { return a.1.lowerBound < b.1.lowerBound }
                let storedA = offsets.clamped(a.0.start), storedB = offsets.clamped(b.0.start)
                if storedA != storedB { return storedA < storedB }
                return (a.0.type == .strongs ? 0 : 1) < (b.0.type == .strongs ? 0 : 1)
            }

        let redLetter = placed.filter { $0.0.type == .redLetter }.map(\.1)
        func isRedLetter(_ offset: Int) -> Bool {
            redLetter.contains { $0.contains(offset) }
        }

        // Every Strong's number tagged on the words starting at one place,
        // as stored: two tags that only meet inside a letter keep their own.
        var strongsByStart: [Int: (strongs: [String], morphology: String?, gloss: String?, subKeys: [String])] = [:]
        for (annotation, _) in placed where annotation.type == .strongs {
            let start = offsets.clamped(annotation.start)
            let data = annotation.data
            let subKeys = readerWordKeys(data?.strongs).compactMap {
                LampSubMeaning.key(for: $0, strongs: data?.strongs, subKey: data?.subKey)
            }
            if var existing = strongsByStart[start] {
                if let strongs = data?.strongs { existing.strongs.append(strongs) }
                existing.gloss = existing.gloss ?? data?.gloss
                existing.subKeys += subKeys.filter { !existing.subKeys.contains($0) }
                strongsByStart[start] = existing
            } else {
                strongsByStart[start] = (
                    data?.strongs.map { [$0] } ?? [],
                    data?.morphology,
                    data?.gloss,
                    subKeys
                )
            }
        }

        var runs: [TranslationVerseRun] = []
        // Plain text, split where the words of Christ begin and end
        func appendPlain(_ range: Range<Int>) {
            var start = range.lowerBound
            while start < range.upperBound {
                var next = range.upperBound
                for words in redLetter {
                    if words.lowerBound > start, words.lowerBound < next { next = words.lowerBound }
                    if words.upperBound > start, words.upperBound < next { next = words.upperBound }
                }
                runs.append(TranslationVerseRun(text: offsets.string(start..<next), kind: .plain, isRedLetter: isRedLetter(start)))
                start = next
            }
        }

        var current = 0
        // Where the last annotation drawn ends as stored, before rounding
        var storedEnd = 0
        for (annotation, covered) in placed where annotation.type != .redLetter {
            var range = covered
            if range.lowerBound < current {
                // One overlapping words already drawn is passed over. One
                // that only meets them inside a letter, rounded onto it,
                // keeps the rest of its words.
                guard offsets.clamped(annotation.start) >= storedEnd, range.upperBound > current else { continue }
                range = current..<range.upperBound
            }
            appendPlain(current..<range.lowerBound)
            let kind: TranslationVerseRun.Kind
            var grouped: (strongs: [String], morphology: String?, gloss: String?, subKeys: [String])?
            switch annotation.type {
            case .strongs:
                grouped = strongsByStart[offsets.clamped(annotation.start)]
                kind = .strongs(grouped?.strongs ?? [], morphology: grouped?.morphology)
            case .added: kind = .added
            case .divineName: kind = .divineName
            default: kind = .other
            }
            if !range.isEmpty {
                runs.append(TranslationVerseRun(
                    text: offsets.string(range), kind: kind, isRedLetter: isRedLetter(range.lowerBound),
                    gloss: grouped?.gloss, subKeys: grouped?.subKeys ?? []
                ))
            }
            current = range.upperBound
            storedEnd = offsets.clamped(annotation.end)
        }
        appendPlain(current..<offsets.scalarCount)
        return runs
    }

    /// The annotations with offsets that count code points. A Bible imported
    /// before core's collector counted them (decision 0090) keeps offsets in
    /// Characters until it is imported again, and its tags' own `text` says
    /// so: cut by Characters it reads as each tag's words, cut by code points
    /// it doesn't. Such a verse's offsets are moved to code points; any
    /// other verse is read as written.
    static func inCodePoints(_ annotations: [VerseAnnotation], of offsets: LampVerseOffsets) -> [VerseAnnotation] {
        guard offsets.characterCount != offsets.scalarCount else { return annotations }
        func byCharacters(_ offset: Int) -> Int? {
            offsets.scalarOffset(ofCharacter: offset)
        }
        let texted = annotations.filter { !($0.text ?? "").isEmpty }
        guard !texted.isEmpty,
              !texted.allSatisfy({ offsets.string(offsets.clamped($0.start)..<max(offsets.clamped($0.start), offsets.clamped($0.end))) == $0.text }),
              texted.allSatisfy({ annotation in
                  guard let start = byCharacters(annotation.start), let end = byCharacters(annotation.end) else { return false }
                  return start <= end && offsets.string(start..<end) == annotation.text
              })
        else { return annotations }
        func inScalars(_ offset: Int) -> Int {
            byCharacters(min(max(offset, 0), offsets.characterCount)) ?? offset
        }
        return annotations.map { annotation in
            var moved = annotation
            moved.start = inScalars(annotation.start)
            moved.end = inScalars(annotation.end)
            return moved
        }
    }

    /// A verse's text in pieces, the words of `annotations` marked: a Strong's
    /// search's hits. Overlapping ones are marked as one.
    static func pieces(of text: String, marking annotations: [VerseAnnotation]) -> [(text: String, isMarked: Bool)] {
        pieces(of: text, annotations: annotations, marking: { _ in true })
    }

    /// A verse's text in pieces, the words of its Strong's tags for `key`
    /// marked, each number a tag lists on its own: a Strong's search's hits.
    static func pieces(of text: String, annotations: [VerseAnnotation], markingStrongs key: String) -> [(text: String, isMarked: Bool)] {
        pieces(of: text, annotations: annotations, marking: { annotation in
            annotation.data?.strongs?
                .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "|" || $0.isWhitespace })
                .contains(where: { LampStrongsKey.matches(String($0), key) }) == true
        })
    }

    /// A verse's text in pieces, the words of the annotations `isMarked`
    /// picks marked. Their offsets are read in the unit the verse's whole
    /// list says (`inCodePoints`), before any is picked: a few tags alone
    /// can read as code points at another word's place in a Bible imported
    /// with Character offsets (found by Codex).
    static func pieces(of text: String, annotations: [VerseAnnotation], marking isMarked: (VerseAnnotation) -> Bool) -> [(text: String, isMarked: Bool)] {
        let offsets = LampVerseOffsets(text)
        let ranges = zip(annotations, inCodePoints(annotations, of: offsets))
            .filter { isMarked($0.0) }
            .map(\.1)
            .compactMap { offsets.scalarsCoveringCharacters(from: offsets.clamped($0.start), to: offsets.clamped($0.end)) }
            .sorted { $0.lowerBound < $1.lowerBound }
        var pieces: [(text: String, isMarked: Bool)] = []
        var current = 0
        for range in ranges {
            let lower = max(range.lowerBound, current)
            guard range.upperBound > lower else { continue }
            if lower > current { pieces.append((offsets.string(current..<lower), false)) }
            pieces.append((offsets.string(lower..<range.upperBound), true))
            current = range.upperBound
        }
        if current < offsets.scalarCount { pieces.append((offsets.string(current..<offsets.scalarCount), false)) }
        return pieces
    }
}

// MARK: - A translation verse's poetry lines

extension TranslationVerse {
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
}

/// A translation verse set by its poetry lines, as the reader draws it.
///
/// Each line after the verse's first starts a paragraph of its own: the space
/// that joins it to the line before is drawn as a newline, one character for
/// one, so the drawn verse is as long as its text in Characters, code points
/// and UTF-16, and its highlights, selection and Strong's tags land where
/// they did. The line's indent and stanza break are its paragraph's.
struct TranslationVerseLineLayout: Equatable {
    /// A line that starts a paragraph inside the verse.
    struct Break: Equatable {
        /// The UTF-16 offset in the verse's text of the line's first
        /// character.
        let lineStart: Int
        /// Whether the UTF-16 unit before it, the space that joins it to the
        /// line before, is drawn as a newline. Not where it is one already,
        /// or follows a "\r", which ends the paragraph.
        let replacesJoiningSpace: Bool
        let indent: Int
        let stanzaBreak: Bool
    }

    /// Whether the verse's first words start a line, set by `indent` and
    /// `stanzaBreak`; if not, they carry on the line before, from the verse
    /// before.
    let beginsLine: Bool
    let indent: Int
    let stanzaBreak: Bool
    /// The lines inside the verse, in order.
    let breaks: [Break]
    /// Whether the verse's last line is a poetry line (indent 1 and up); a
    /// flush line (0) carries on into a verse of prose after it.
    let endsInPoetryLine: Bool

    /// The verse's layout by its usable lines (`TranslationVerse.poetryLines`),
    /// laid out by core (`LampVerseLayout.runs`); nil where it has none, or
    /// none that can start a paragraph, when it is drawn as before lines.
    init?(_ verse: TranslationVerse) {
        guard let lines = verse.poetryLines else { return nil }
        self.init(text: verse.text, poetry: verse.poetry, lines: lines)
    }

    init?(text: String, poetry: VersePoetry?, lines: [LampVerseLine]) {
        let offsets = LampVerseOffsets(text)
        // One run, and so no line inside the verse, where they aren't usable
        let runs = LampVerseLayout.runs(
            offsets, lines: lines,
            indent: poetry?.indent ?? 0, stanzaBreak: poetry?.stanzaBreak ?? false
        )
        guard let first = runs.first else { return nil }
        let scalars = Array(text.unicodeScalars)
        var breaks: [Break] = []
        for (previous, run) in zip(runs, runs.dropFirst()) {
            // What parts the line from the one before: whole whitespace
            // Characters, one space in a verse core wrote.
            let gap = previous.drawnRange.upperBound..<previous.scalarRange.upperBound
            // A line that meets the one before with no space carries on it:
            // there is no character to draw as the break.
            guard !gap.isEmpty, let lineStart = offsets.utf16Offset(ofScalar: run.scalarRange.lowerBound) else { continue }
            // Its last code point, just before the line, is a Character of
            // its own and one UTF-16 unit, as whitespace is: drawn as "\n"
            // it keeps every count. Not where it is "\n" already, nor after
            // a "\r", which would join it into one Character "\r\n" and
            // which ends the paragraph already. A soft line break (U+2028)
            // is drawn as "\n" too, so the line has a paragraph of its own
            // (found by Codex).
            let last = scalars[gap.upperBound - 1]
            let afterReturn = gap.count > 1 && scalars[gap.upperBound - 2] == "\r"
            breaks.append(Break(
                lineStart: lineStart, replacesJoiningSpace: last != "\n" && !afterReturn,
                indent: Self.drawnIndent(run.indent), stanzaBreak: run.stanzaBreak
            ))
        }
        guard !breaks.isEmpty else { return nil }
        beginsLine = first.beginsLine
        indent = first.beginsLine ? Self.drawnIndent(first.indent) : 0
        stanzaBreak = first.stanzaBreak
        self.breaks = breaks
        endsInPoetryLine = (breaks.last?.indent ?? 0) > 0
    }

    /// The deepest indent drawn. Core keeps any indent from 0 up; one
    /// deeper than a phone has room for is drawn at this one, and one from
    /// a broken module never asks the reader for a page of spaces (found by
    /// Codex).
    static let deepestIndent = 4

    /// `indent` as the reader draws it: from 0 to `deepestIndent`.
    static func drawnIndent(_ indent: Int) -> Int {
        min(max(indent, 0), deepestIndent)
    }
}

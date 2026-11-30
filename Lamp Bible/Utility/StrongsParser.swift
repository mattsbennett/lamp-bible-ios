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

    /// The text of a range of code points.
    func string(_ scalars: Range<Int>) -> String {
        substring(fromScalar: scalars.lowerBound, to: scalars.upperBound) ?? ""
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

        // By where they start; at the same place a Strong's tag first, which
        // can be tapped, before a styling one.
        let placed = annotations.compactMap { annotation in covering(annotation).map { (annotation, $0) } }
            .sorted { a, b in
                if a.1.lowerBound != b.1.lowerBound { return a.1.lowerBound < b.1.lowerBound }
                return (a.0.type == .strongs ? 0 : 1) < (b.0.type == .strongs ? 0 : 1)
            }

        let redLetter = placed.filter { $0.0.type == .redLetter }.map(\.1)
        func isRedLetter(_ offset: Int) -> Bool {
            redLetter.contains { $0.contains(offset) }
        }

        // Every Strong's number tagged on the words starting at one place,
        // as stored: two tags that only meet inside a letter keep their own.
        var strongsByStart: [Int: (strongs: [String], morphology: String?)] = [:]
        for (annotation, _) in placed where annotation.type == .strongs {
            let start = offsets.clamped(annotation.start)
            if var existing = strongsByStart[start] {
                if let strongs = annotation.data?.strongs { existing.strongs.append(strongs) }
                strongsByStart[start] = existing
            } else {
                strongsByStart[start] = (
                    annotation.data?.strongs.map { [$0] } ?? [],
                    annotation.data?.morphology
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
            switch annotation.type {
            case .strongs:
                let grouped = strongsByStart[offsets.clamped(annotation.start)]
                kind = .strongs(grouped?.strongs ?? [], morphology: grouped?.morphology)
            case .added: kind = .added
            case .divineName: kind = .divineName
            default: kind = .other
            }
            if !range.isEmpty {
                runs.append(TranslationVerseRun(text: offsets.string(range), kind: kind, isRedLetter: isRedLetter(range.lowerBound)))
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
              !texted.allSatisfy({ offsets.substring(fromScalar: $0.start, to: $0.end) == $0.text }),
              texted.allSatisfy({ annotation in
                  guard let start = byCharacters(annotation.start), let end = byCharacters(annotation.end) else { return false }
                  return offsets.substring(fromScalar: start, to: end) == annotation.text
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
        let offsets = LampVerseOffsets(text)
        let ranges = inCodePoints(annotations, of: offsets)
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

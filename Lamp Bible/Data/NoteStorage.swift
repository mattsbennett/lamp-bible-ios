//
//  NoteStorage.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-27.
//

import Foundation
import LampCore
import LampModuleKit

// MARK: - Note Media

/// A note's pictures, kept as core keys them (`LampLibrary.noteMediaOwnerID`)
/// and at the path they sync under. The reader's own notes keep each note's
/// in a folder named for its verse, NoteMedia/notes/<verse>/<file>: one note
/// a verse, and the id's colon has no place in a path. A notes module
/// declares its pictures once for the module and its notes point at them,
/// so they are the module's, NoteMedia/<module>/<file>.
enum NoteMedia {
    static func owner(_ verseId: Int) -> String {
        LampLibrary.noteMediaOwnerID(verseId)
    }

    /// Whether a module's notes keep their pictures by verse: only the
    /// reader's own collection does, whatever a module says of editing.
    static func isKeptByVerse(_ moduleId: String) -> Bool {
        LampExactID.same(moduleId, LampSyncLocalDeletion.notesCollectionID)
    }

    /// Where a note's pictures are kept on this device.
    static func folder(moduleId: String, verseId: Int, documents: URL) -> URL {
        let module = documents.appendingPathComponent(LampMediaScope.note.remoteDirectory).appendingPathComponent(moduleId)
        return isKeptByVerse(moduleId) ? module.appendingPathComponent(owner(verseId)) : module
    }

    /// Where a note's picture syncs.
    static func remotePath(filename: String, moduleId: String, verseId: Int) throws -> String {
        isKeptByVerse(moduleId)
            ? try LampSyncFolderLayout.noteMediaPath(moduleID: moduleId, noteOwnerID: owner(verseId), filename: filename)
            : try LampSyncFolderLayout.noteModuleMediaPath(moduleID: moduleId, filename: filename)
    }

    static func remotePath(for ref: DevotionalMediaReference, moduleId: String, verseId: Int) throws -> String {
        try remotePath(filename: ref.filename, moduleId: moduleId, verseId: verseId)
    }

    static func expectedURL(filename: String, moduleId: String, verseId: Int, documents: URL) -> URL {
        folder(moduleId: moduleId, verseId: verseId, documents: documents).appendingPathComponent(filename)
    }

    static func expectedURL(for ref: DevotionalMediaReference, moduleId: String, verseId: Int, documents: URL) -> URL {
        expectedURL(filename: ref.filename, moduleId: moduleId, verseId: verseId, documents: documents)
    }

    static func url(for ref: DevotionalMediaReference, moduleId: String, verseId: Int, documents: URL) -> URL? {
        let url = expectedURL(for: ref, moduleId: moduleId, verseId: verseId, documents: documents)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The note's list with one more picture. Every entry already there is
    /// kept whole, including fields this version doesn't know.
    static func appending(_ ref: DevotionalMediaReference, to mediaJson: String?) throws -> String {
        var list = mediaJson
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] } ?? []
        list.append(try JSONSerialization.jsonObject(with: JSONEncoder().encode(ref)))
        return String(decoding: try JSONSerialization.data(withJSONObject: list, options: [.sortedKeys]), as: UTF8.self)
    }

    /// A note moved to another verse takes its pictures with it, where the
    /// folder is named for the verse.
    static func move(moduleId: String, from oldVerseId: Int, to newVerseId: Int, documents: URL) throws {
        guard isKeptByVerse(moduleId), oldVerseId != newVerseId else { return }
        let source = folder(moduleId: moduleId, verseId: oldVerseId, documents: documents)
        let destination = folder(moduleId: moduleId, verseId: newVerseId, documents: documents)
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { return }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for file in files {
            let target = destination.appendingPathComponent(file.lastPathComponent)
            try? manager.removeItem(at: target)
            try manager.moveItem(at: file, to: target)
        }
        try? manager.removeItem(at: source)
    }
}

// MARK: - Note Section Model

enum NoteRange {
    static func endVerse(reference: Int, references: [Int]?) -> Int {
        let start = reference % 1_000
        guard start > 0 else { return 0 }
        return (references ?? []).reduce(start) { end, value in
            guard value < 1_000 || value / 1_000 == reference / 1_000 else { return end }
            return max(end, value % 1_000)
        }
    }

    static func references(from reference: Int, through end: Int) -> [Int] {
        let start = reference % 1_000
        guard start > 0, end > start, end < 1_000 else { return [reference] }
        return Array(reference...(reference - start + end))
    }

    /// Core's exports ignore a bare verse number, which is how this app used
    /// to store a range's end. Any other list stays as another app wrote it.
    static func rewritingBareEnd(reference: Int, references: [Int]?) -> [Int]? {
        guard let references, references.contains(where: { $0 < 1_000 }) else { return references }
        return Self.references(from: reference, through: endVerse(reference: reference, references: references))
    }
}

extension NoteEntry {
    var endVerse: Int {
        NoteRange.endVerse(reference: verseId, references: verseRefs)
    }

    mutating func rewriteBareEnd() {
        let full = NoteRange.rewritingBareEnd(reference: verseId, references: verseRefs)
        if full != verseRefs { verseRefsJson = full.flatMap { StoredJSON.string($0) } }
    }

    /// A range another device set while this note was being written stays,
    /// unless the range was changed here too.
    mutating func keepRange(of current: NoteEntry, unlessChangedFrom base: NoteEntry?) {
        guard var base else { return }
        base.rewriteBareEnd()
        guard verseRefs == base.verseRefs else { return }
        verseRefsJson = current.verseRefsJson
        rewriteBareEnd()
    }

    var titleForEditing: String? {
        guard let title else { return nil }
        if verse == 0 { return title == "General Notes" ? nil : title }
        if title == "v.\(verse)" && endVerse == verse { return nil }
        if title == "vv.\(verse)-\(endVerse)" && endVerse > verse { return nil }
        // Keeping both copies can reorder the references behind an old label.
        let prefix = "vv.\(verse)-"
        if title.hasPrefix(prefix), let raw = Int(title.dropFirst(prefix.count)), raw >= 1_000,
           title == "\(prefix)\(raw)", verseRefs?.contains(raw) == true { return nil }
        return title
    }

    /// What a note says, to tell whether a stored row is still the one the
    /// pane showed, however it was stored since. Its pictures and verses are
    /// left out: a save can keep the stored ones over the pane's.
    struct Shown: Equatable {
        let title: LampExactID?
        let content: LampExactID
        let footnotes: [[LampExactID]]
    }

    var shown: Shown {
        func trimmed(_ text: String) -> LampExactID? {
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return words.isEmpty ? nil : LampExactID(words)
        }
        let title = titleForEditing.flatMap { trimmed($0) == nil ? nil : LampExactID($0) }
        // Core gives a footnote back trimmed, and drops a blank one.
        let footnotes = (footnotes ?? []).compactMap { note in
            trimmed(note.plainText).map { [LampExactID(note.id), $0] }
        }
        return Shown(title: title, content: LampExactID(content), footnotes: footnotes)
    }
}

/// A section of notes within a chapter (introduction, verse-specific, or verse range)
struct NoteSection: Identifiable {
    let id: String  // "general" or "v3" or "v16-17"
    let verseStart: Int?
    let verseEnd: Int?
    var content: String
    var footnotes: [UserNotesFootnote]?  // Optional footnotes for this section
    /// The note's pictures as stored, carried from load to save: the chapter
    /// is saved by writing its notes again, so a note that dropped this
    /// would lose its pictures at the next keystroke.
    var mediaJson: String? = nil

    // A stored note can have no references. Only a new note lacks this snapshot.
    struct Stored: Equatable {
        /// The verse the row is stored under, which a section whose verses
        /// change leaves behind.
        var reference: Int
        let title: String?
        var references: [Int]?
        let isLabel: Bool
        /// The title it was given, not one that only names its verses.
        var ownTitle: String? { isLabel ? nil : title }

        init(entry: NoteEntry) {
            reference = entry.verseId
            title = entry.title
            references = entry.verseRefs
            isLabel = title != nil && entry.titleForEditing == nil
        }

        var chapterReference: Int { reference / 1_000 * 1_000 }
    }
    var stored: Stored?
    /// The verses it was moved from since it was read, first to last. Its row
    /// is at one of them until a save moves it.
    var movedFrom: [Int] = []

    func changingVerses(start: Int, end: Int) -> NoteSection {
        var section: NoteSection = end > start
            ? .verseRange(start: start, end: end, content: content, footnotes: footnotes, mediaJson: mediaJson)
            : .verse(start, content: content, footnotes: footnotes, mediaJson: mediaJson)
        section.stored = stored
        section.movedFrom = movedFrom + [verseStart].compactMap(\.self)
        if section.id != id, let chapter = stored?.chapterReference {
            section.stored?.references = NoteRange.references(from: chapter + start, through: end)
        }
        return section
    }

    var displayTitle: String {
        if let start = verseStart {
            if let end = verseEnd, end != start {
                return "vv. \(start)–\(end)"
            }
            return "v. \(start)"
        }
        return "General Notes"
    }

    var isGeneral: Bool {
        verseStart == nil
    }

    /// Check if this section has any footnotes
    var hasFootnotes: Bool {
        guard let notes = footnotes else { return false }
        return !notes.isEmpty
    }

    /// Whether there is anything in it to store. White space alone isn't,
    /// in its words or a footnote's: core takes such a save as a deletion.
    var holdsText: Bool {
        ([content] + (footnotes ?? []).map(\.plainText))
            .contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The section of `base` whose stored row this one, with nothing in it,
    /// still stands for: the row it came from, if that had nothing to show
    /// either, as one with only a title. Any other row has been cleared.
    func emptyRow(in base: [NoteSection]) -> NoteSection? {
        guard !holdsText, let row = stored?.reference else { return nil }
        return base.first { !$0.holdsText && $0.stored?.reference == row }
    }

    /// The stored rows a draft still stands for. A section with something in
    /// it has the row at its own verses, wherever it was moved from.
    static func rowsHeld(by draft: [NoteSection], of base: [NoteSection], in scope: NotesScope) -> Set<Int> {
        Set(draft.compactMap {
            $0.holdsText ? scope.verseId($0.verseStart ?? 0) : $0.emptyRow(in: base)?.stored?.reference
        })
    }

    static func general(content: String, footnotes: [UserNotesFootnote]? = nil, mediaJson: String? = nil) -> NoteSection {
        NoteSection(id: "general", verseStart: nil, verseEnd: nil, content: content, footnotes: footnotes, mediaJson: mediaJson)
    }

    static func verse(_ verse: Int, content: String, footnotes: [UserNotesFootnote]? = nil, mediaJson: String? = nil) -> NoteSection {
        NoteSection(id: "v\(verse)", verseStart: verse, verseEnd: verse, content: content, footnotes: footnotes, mediaJson: mediaJson)
    }

    static func verseRange(start: Int, end: Int, content: String, footnotes: [UserNotesFootnote]? = nil, mediaJson: String? = nil) -> NoteSection {
        NoteSection(id: "v\(start)-\(end)", verseStart: start, verseEnd: end, content: content, footnotes: footnotes, mediaJson: mediaJson)
    }
}

extension NoteSection {
    /// The section an ID names: "general", "v3" or "v16-17".
    init?(id: String, content: String, footnotes: [UserNotesFootnote]? = nil) {
        if id == "general" {
            self = .general(content: content, footnotes: footnotes)
            return
        }
        guard id.hasPrefix("v") else { return nil }
        let verses = id.dropFirst().split(separator: "-").compactMap { Int($0) }
        switch verses.count {
        case 1: self = .verse(verses[0], content: content, footnotes: footnotes)
        case 2: self = .verseRange(start: verses[0], end: verses[1], content: content, footnotes: footnotes)
        default: return nil
        }
    }
}

// MARK: - Verse Action

/// Actions available when selecting a verse
enum VerseAction {
    case addNote
    case highlight
}

// MARK: - Save State

/// Tracks the current save state for note editing
enum SaveState: Equatable {
    case idle
    case saving
    case saved
    case error(String)
}

// MARK: - Note Sync Conflict

/// Represents a conflict between local and cloud versions of a note entry
struct NoteConflict: Codable, Identifiable {
    let id: String  // verseId as string
    let verseId: Int
    let localEntry: NoteEntry
    let cloudEntry: NoteEntry

    enum CodingKeys: String, CodingKey {
        case id, verseId, localEntry, cloudEntry
    }

    // Filled when loading the list, never when rendering or decoding a payload.
    var locationDescription = ""
    // Keep the exact copies the reader saw. A newer pair can have the same ID and dates.
    var libraryID: String?
    var libraryCopies: LampSyncConflictCopies?

    mutating func loadLocation() {
        let book = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000

        let bookName = (try? BundledModuleDatabase.shared.getBook(id: book))?.name ?? "Book \(book)"

        locationDescription = verse == 0
            ? "\(bookName) \(chapter) - Introduction"
            : "\(bookName) \(chapter):\(verse)"
    }

    /// Local modification date
    var localDate: Date? {
        guard let ts = localEntry.lastModified else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(ts))
    }

    /// Cloud modification date
    var cloudDate: Date? {
        guard let ts = cloudEntry.lastModified else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(ts))
    }
}

/// Result of a sync merge operation
struct NoteSyncMergeResult {
    /// Entries to save to local database (merged result)
    var entriesToSave: [NoteEntry]
    /// Entries that had conflicts requiring user resolution
    var conflicts: [NoteConflict]
    /// Count of entries auto-merged from cloud
    var cloudMergeCount: Int
    /// Count of entries kept from local (newer than cloud)
    var localKeptCount: Int
    /// Copies dropped because they predate a recorded deletion.
    var deletedCount = 0
    /// The server copy differs from what this device now holds.
    var needsPublish: Bool { localKeptCount > 0 || deletedCount > 0 }
}

/// User's resolution choice for a conflict
enum ConflictResolution {
    case keepLocal
    case keepCloud
    case keepBoth
}

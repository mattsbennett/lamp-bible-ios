import Foundation
import LampCore

struct NotesImportExportManager {
    let store: NotesStore

    private let bookNames = Dictionary(uniqueKeysWithValues: (1...66).map {
        ($0, LampBibleReferenceFormatter.bookName($0))
    })

    func parseMarkdownToNotes(content: String, filename: String) throws -> UserNotesBook {
        let books = try parsedMarkdownBooks(
            content: content,
            filename: URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        )
        guard books.count == 1, let book = books.first else {
            throw ImportError.parseError("Expected notes for one book")
        }
        return book
    }

    /// Core owns headings, ranges and footnotes; this adapter builds the iOS
    /// book/chapter records used by its database.
    private func parsedMarkdownBooks(content: String, filename: String) throws -> [UserNotesBook] {
        let metadata = LampPersonalMarkdownDocument.frontmatter(in: content).metadata
        let drafts = try LampPersonalMarkdownParser.notes(from: content, filename: filename)
            .map { $0.withNumberedFootnotes() }
        let groups = Dictionary(grouping: drafts) { $0.reference / 1_000_000 }
        var seen = Set<Int>()
        let bookNumbers = drafts.map { $0.reference / 1_000_000 }.filter { seen.insert($0).inserted }
        return bookNumbers.map { bookNumber in
            let chapters = Dictionary(grouping: groups[bookNumber] ?? []) {
                ($0.reference / 1_000) % 1_000
            }.sorted { $0.key < $1.key }.map { chapter, drafts in
                let introduction = drafts.first { $0.reference % 1_000 == 0 }
                let verses = drafts.filter { $0.reference % 1_000 != 0 }.map { draft in
                    // iOS's portable note model carries titles in the body.
                    let body = draft.title.map { "**Title:** \($0)\n\n" } ?? ""
                    let end = draft.verseReferences.last.flatMap { $0 == draft.reference ? nil : $0 }
                    return UserNotesVerse(
                        sv: draft.reference, ev: end,
                        commentary: .text(body + draft.content),
                        footnotes: draft.footnotes.isEmpty ? nil : draft.footnotes.map {
                            UserNotesFootnote(id: $0.id, content: .text($0.content))
                        // Markdown gives a note no time: it's dated as saved
                        // here when it's imported.
                        }, lastModified: nil
                    )
                }
                return UserNotesChapter(
                    chapter: chapter,
                    introduction: introduction.map { .text($0.content) },
                    verses: verses.isEmpty ? nil : verses,
                    footnotes: introduction.flatMap { draft in
                        draft.footnotes.isEmpty ? nil : draft.footnotes.map {
                            UserNotesFootnote(id: $0.id, content: .text($0.content))
                        }
                    }
                )
            }
            return UserNotesBook(
                meta: UserNotesMeta(id: metadata["id"] ?? "notes", name: metadata["name"], author: metadata["author"]),
                book: bookName(bookNumber, metadata: metadata, isSingleBook: groups.count == 1),
                bookNumber: bookNumber, chapters: chapters
            )
        }
    }

    private func bookName(_ number: Int, metadata: [String: String], isSingleBook: Bool) -> String {
        isSingleBook ? metadata["book"] ?? LampBibleReferenceFormatter.bookName(number)
            : LampBibleReferenceFormatter.bookName(number)
    }

    func generateMarkdown(from notesBook: UserNotesBook) -> String {
        var lines: [String] = []

        // YAML frontmatter
        lines.append("---")
        lines.append("id: \(notesBook.meta.id)")
        lines.append("type: notes")
        if let name = notesBook.meta.name {
            lines.append("name: \"\(name)\"")
        }
        if let author = notesBook.meta.author {
            lines.append("author: \"\(author)\"")
        }
        lines.append("book: \(notesBook.book)")
        lines.append("bookNumber: \(notesBook.bookNumber)")
        lines.append("---")
        lines.append("")

        // Book title
        let bookName = bookNames[notesBook.bookNumber] ?? notesBook.book
        lines.append("# \(bookName)")
        lines.append("")

        // Collect all footnotes with unique IDs for end of document
        var allFootnotes: [(uniqueId: String, content: String)] = []

        // Process chapters
        for chapter in notesBook.sortedChapters {
            lines.append("## Chapter \(chapter.chapter)")
            lines.append("")

            // Chapter introduction
            if let intro = chapter.introduction, !intro.isEmpty {
                lines.append("### Introduction")
                lines.append("")
                // Replace local footnote markers with unique IDs
                let introContent = replaceFootnoteMarkers(
                    content: intro,
                    prefix: "\(chapter.chapter):0",
                    footnotes: chapter.footnotes,
                    allFootnotes: &allFootnotes
                )
                lines.append(introContent)
                lines.append("")
            }

            // Verse notes
            for verse in chapter.sortedVerses {
                let verseRef = verseRefToString(sv: verse.sv, ev: verse.ev)
                lines.append("### \(verseRef)")
                lines.append("")
                // Replace local footnote markers with unique IDs
                let verseContent = replaceFootnoteMarkers(
                    content: verse.commentary,
                    prefix: verseRef,
                    footnotes: verse.footnotes,
                    allFootnotes: &allFootnotes
                )
                lines.append(verseContent)
                lines.append("")
            }
        }

        // Add all footnotes at the end of the document
        if !allFootnotes.isEmpty {
            lines.append("")
            lines.append("---")
            lines.append("")
            for (uniqueId, content) in allFootnotes {
                let contentLines = content.components(separatedBy: "\n")
                if contentLines.count == 1 {
                    lines.append("[^\(uniqueId)]: \(content)")
                } else {
                    lines.append("[^\(uniqueId)]: \(contentLines[0])")
                    for line in contentLines.dropFirst() {
                        lines.append("    \(line)")
                    }
                }
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Replace local footnote markers [^1] with unique IDs [^1:5-1] and collect footnote definitions
    private func replaceFootnoteMarkers(
        content: AnnotatedTextField,
        prefix: String,
        footnotes: [UserNotesFootnote]?,
        allFootnotes: inout [(uniqueId: String, content: String)]
    ) -> String {
        let rewritten = LampPersonalMarkdownWriter.rewritingFootnoteMarkers(
            in: content.plainText, prefix: prefix,
            footnotes: (footnotes ?? []).map { (id: $0.id, content: $0.content.plainText) }
        )
        allFootnotes += rewritten.definitions.map { (uniqueId: $0.id, content: $0.content) }
        return rewritten.content
    }

    /// Convert BBCCCVVV verse reference to string like "1:1" or "1:2-5"
    private func verseRefToString(sv: Int, ev: Int?) -> String {
        LampPersonalMarkdownWriter.noteHeading(reference: sv, endReference: ev)
    }

    @concurrent nonisolated func importNotesFromMarkdownString(_ content: String, moduleId: String, since: Int) async throws -> Int {
        let books = try parsedMarkdownBooks(content: content, filename: "import")
        for book in books {
            var notes: [NotesStore.Imported] = []
            for chapter in book.chapters {
                if let intro = chapter.introduction, !intro.isEmpty {
                    let reference = book.bookNumber * 1_000_000 + chapter.chapter * 1_000
                    notes.append(.init(
                        verseId: reference, content: intro.plainText, verseRefs: [reference],
                        footnotes: chapter.footnotes.flatMap { $0.isEmpty ? nil : $0 }
                    ))
                }
                for verse in chapter.verses ?? [] {
                    let references: [Int]
                    if let end = verse.ev, end / 1_000 != verse.sv / 1_000 {
                        // Keep the imported endpoint even when the panel cannot display it.
                        references = [end]
                    } else {
                        references = NoteRange.references(from: verse.sv, through: (verse.ev ?? verse.sv) % 1_000)
                    }
                    notes.append(.init(
                        verseId: verse.sv, content: verse.plainText, verseRefs: references,
                        lastModified: verse.lastModified, footnotes: verse.footnotes
                    ))
                }
            }
            _ = try await store.importNotes(notes, into: moduleId, named: book.meta.name ?? "My Notes", since: since)
        }
        // The import summary counts headings even when an introduction
        // has no body to save.
        return books.flatMap(\.chapters).reduce(0) {
            $0 + ($1.verses?.count ?? 0) + ($1.introduction == nil ? 0 : 1)
        }
    }

    enum ImportError: LocalizedError {
        case unknownBook(String)
        case parseError(String)

        var errorDescription: String? {
            switch self {
            case .unknownBook(let book):
                return "Unknown book: \(book)"
            case .parseError(let message):
                return "Parse error: \(message)"
            }
        }
    }
}

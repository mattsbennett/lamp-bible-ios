import LampCore
import LampModuleKit
import SwiftUI

typealias WritingDocument = LampWritingDocumentStore.Document

/// Keep the exact bytes even when there's no editable text. A page replaces
/// the pair together, never by re-encoding the text the editor shows.
struct WritingDocumentContents: Sendable {
    let bytes: Data
    let decoded: LampWritingDocumentText?
    /// The writing it was read or saved beside.
    let beside: String?

    init(_ bytes: Data, beside writingID: String? = nil) {
        self.bytes = bytes
        beside = writingID
        decoded = LampWritingDocumentText(opening: bytes)
    }

    fileprivate func editableText(named name: String) throws -> LampWritingDocumentText {
        guard let decoded else { throw LampWritingDocumentText.notText(named: name) }
        return decoded
    }

    func editable(canEdit: Bool) -> Bool { canEdit && decoded != nil }

    /// Neither the file as stored nor the editor's spelling of it. With
    /// neither available, even an empty page would otherwise look edited.
    func isEdit(_ candidate: String, baseline: String?, canEdit: Bool) -> Bool {
        editable(canEdit: canEdit) && candidate != decoded?.text && candidate != baseline
    }
}

/// Decode once when loading the sheet, for the row, review and reader.
struct WritingFile: Identifiable, Sendable {
    let document: WritingDocument
    let contents: WritingDocumentContents
    var id: String { document.name }

    init(_ document: WritingDocument, beside writingID: String? = nil) {
        self.document = document
        contents = WritingDocumentContents(document.data, beside: writingID)
    }
}

/// A writing's other files, its outline, notes and sources, as the Mac keeps
/// them beside the prose: read and written through core's store, so a save
/// never writes over a copy sync took in meanwhile.
enum WritingDocuments {
    /// The writing's documents, read off the main thread. Each text read is
    /// one its marks may be anchored in, so it's remembered for their carry.
    @MainActor
    static func load(writingID: String, store: WritingStore = .shared) async -> [WritingFile] {
        let files = await Task.detached(priority: .userInitiated) {
            (try? store.database.readRoots.documentStore.documents(writingID: writingID).map {
                WritingFile($0, beside: writingID)
            }) ?? []
        }.value
        for file in files {
            if let text = file.contents.decoded?.text {
                WritingReviewTexts.shared.remember(text, for: writingID, document: file.id)
            }
        }
        return files
    }

    /// Writes the editor's text over what it opened (`opened`, nil for a new
    /// file). Returns the stored copy, or nil if the file changed meanwhile.
    ///
    /// The document's marks are carried onto what's written, from the texts
    /// of it held here (`LampWritingDocumentReview.carry`): without that,
    /// the first word typed after a mark would stray every one.
    ///
    /// `line` is the open writing's, which alone can put the writing back if
    /// another device deleted it. So for each of the person's saves here.
    /// Where that gives the writing another ID, what's saved goes with it.
    @MainActor
    static func save(
        _ text: String, writingID: String, name: String, opened: WritingDocumentContents?,
        store: WritingStore = .shared, beside line: WritingSaveLine?, since: Int, renewed: Bool = false
    ) async throws -> WritingDocumentContents? {
        let opener = opened?.beside ?? writingID
        let files = OpenFiles.Hold(writing: writingID)
        defer { files.end() }
        let source = try opened?.editableText(named: name)
        if let source {
            WritingReviewTexts.shared.remember(source.text, for: opener, document: name)
        }
        let write = try await store.database.personalWrites.entry(since: since)
        defer { write.end() }
        // Recovered since it was opened, so it isn't there yet, unless
        // another view of it saved it there.
        let writingID = line?.home(of: writingID) ?? writingID
        let taking = source == nil ? nil : takingAlong(name, from: opener, line)
        // The links are core's to change then, as they were opened.
        let typed = text, text = line?.documentText(text) ?? text
        let known = WritingReviewTexts.shared.known(for: writingID, document: name)
            + (taking.map { WritingReviewTexts.shared.known(for: opener, document: name).map($0.links.relinked) } ?? [])
        let ((saved, carried), home): ((WritingDocumentContents?, Bool), String) = try await saving(
            name, beside: writingID, line, store: store, in: write
        ) {
            // Written and carried as one, under the lock a pass takes a
            // download in under: a body sync put in between would have its
            // marks carried onto text that's no longer the document's.
            try LibrarySyncPass.documentChanges.withLock {
                let bytes = try LampWritingDocumentText.encode(
                    taking == nil ? text : typed, keepingSignature: source?.hasSignature == true
                )
                guard let (stored, outcome) = try put(
                    bytes, writingID: writingID, name: name, replacing: source?.bytes, taking, store: store, in: write
                ) else { return ((nil, false), .nothingToRecord) }
                let carried = (try? LampWritingDocumentReview.carry(
                    text, ofDocument: name, writingID: writingID, from: known, in: store.database.roots.reviewStore
                )) ?? false
                return ((WritingDocumentContents(stored, beside: writingID), carried), outcome)
            }
        }
        guard let saved else {
            guard source != nil, !renewed, await fits(taking, from: opener, line, store: store), let inside = write.handOn()
            else { return nil }
            return try await store.database.personalWrites.run(as: inside) {
                try await save(
                    typed, writingID: writingID, name: name, opened: opened, store: store, beside: line, since: since,
                    renewed: taking != nil
                )
            }
        }
        if taking != nil { store.database.unrecordedDocumentSaves.forget(opener, movedWith: name) }
        let written = await following(saved, to: home, line)
        WritingReviewTexts.shared.remember(line?.documentText(text) ?? text, for: home, document: name)
        if carried { NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil) }
        await store.manager.scheduleLibraryPass()
        return written
    }

    /// A restore the page made, written over the file as it was stored
    /// (`opened`) and recorded with it, under the lock a pass takes a
    /// download in under, the file's other marks carried onto it as a save
    /// carries them. Returns nil if the file changed meanwhile. It goes with
    /// a recovered writing as `save` does.
    @MainActor
    static func saveRestored(
        _ restored: String, writingID: String, name: String, opened: WritingDocumentContents,
        plan: LampWritingReview.RestorePlan, base: String, known: [String], store: WritingStore = .shared,
        beside line: WritingSaveLine?, since: Int, renewed: Bool = false
    ) async throws -> WritingDocumentContents? {
        let files = OpenFiles.Hold(writing: writingID)
        defer { files.end() }
        let write = try await store.database.personalWrites.entry(since: since)
        defer { write.end() }
        let opener = opened.beside ?? writingID, writingID = line?.home(of: writingID) ?? writingID
        let taking = takingAlong(name, from: opener, line)
        let (saved, home): (WritingDocumentContents?, String) = try await saving(
            name, beside: writingID, line, store: store, in: write
        ) {
            guard let (stored, outcome) = try writeRestored(
                restored, writingID: writingID, name: name, opened: opened,
                plan: plan, base: base, known: known, taking, store: store, in: write
            ) else { return (nil, .nothingToRecord) }
            return (WritingDocumentContents(stored, beside: writingID), outcome)
        }
        guard let saved else {
            guard !renewed, await fits(taking, from: opener, line, store: store), let inside = write.handOn() else { return nil }
            return try await store.database.personalWrites.run(as: inside) {
                try await saveRestored(
                    restored, writingID: writingID, name: name, opened: opened, plan: plan, base: base, known: known,
                    store: store, beside: line, since: since, renewed: taking != nil
                )
            }
        }
        if taking != nil { store.database.unrecordedDocumentSaves.forget(opener, movedWith: name) }
        let written = await following(saved, to: home, line)
        WritingReviewTexts.shared.remember(line?.documentText(restored) ?? restored, for: home, document: name)
        NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil)
        await store.manager.scheduleLibraryPass()
        return written
    }

    /// Both views put back the exact file they opened if recording fails.
    /// The plain view also reports the error to the writer. `restored` and
    /// the rest have the links they were opened with.
    fileprivate static func writeRestored(
        _ restored: String, writingID: String, name: String, opened: WritingDocumentContents,
        plan: LampWritingReview.RestorePlan, base: String, known: [String], _ taking: TakingAlong?, store: WritingStore,
        in write: PersonalWriteDoor.Entry
    ) throws -> (stored: Data, outcome: LampDocumentSaveOutcome)? {
        let reviews = store.database.roots.reviewStore
        return try LibrarySyncPass.documentChanges.withLock {
            let bytes = try opened.editableText(named: name).encode(restored)
            guard let (stored, outcome) = try put(
                bytes, writingID: writingID, name: name, replacing: opened.bytes, taking, store: store, in: write
            ) else { return nil }
            do {
                _ = try reviews.update(writingID: writingID, document: name) {
                    $0.restoringWording(plan, from: base, to: restored, carryingFrom: known)
                }
            } catch {
                // Not the person's save: nobody chose these bytes again.
                _ = try? store.database.roots.documentStore.write(
                    taking?.links.relinked(opened.bytes) ?? opened.bytes, writingID: writingID, name: name, replacing: stored
                )
                throw error
            }
            var from = known + [base]
            if let links = taking?.links { from += from.map(links.relinked) + [restored] }
            _ = try? LampWritingDocumentReview.carry(
                taking?.links.relinked(restored) ?? restored, ofDocument: name, writingID: writingID, from: from, in: reviews
            )
            return (stored, outcome)
        }
    }

    /// The writer's text kept beside a file that changed while they edited
    /// it, under a copy's name, as sync keeps one. Returns the name.
    @MainActor
    static func saveAsCopy(
        _ text: String, writingID: String, of name: String, source: LampWritingDocumentText,
        store: WritingStore = .shared, beside line: WritingSaveLine?, since: Int
    ) async throws -> String {
        let files = OpenFiles.Hold(writing: writingID)
        defer { files.end() }
        let write = try await store.database.personalWrites.entry(since: since)
        defer { write.end() }
        let device = LibrarySyncPass.deviceName
        let writingID = line?.home(of: writingID) ?? writingID
        let text = line?.documentText(text) ?? text
        let copy = await Task.detached(priority: .userInitiated) {
            let folder = store.database.roots.documentStore.folderURL(writingID: writingID)
            return LampWritingWorkspaceLayout.keptCopyName(
                of: name, device: device, at: Date(),
                taken: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            )
        }.value
        _ = try await saving(copy, beside: writingID, line, store: store, in: write) {
            // A name taken in the moment since it was chosen: nothing written.
            guard let (_, outcome) = try put(
                source.encode(text), writingID: writingID, name: copy, replacing: nil, store: store, in: write
            ) else { throw CocoaError(.fileWriteFileExists) }
            return ((), outcome)
        }
        return copy
    }

    /// Writes a document as the person's own save, which core records against
    /// a deletion of its writing made earlier on another device. Nil if the
    /// file changed meanwhile. Before the library holds writing there is
    /// nowhere to record it. Gives what's stored, which has other links than
    /// `data` where it was `taking` it along.
    nonisolated private static func put(
        _ data: Data, writingID: String, name: String, replacing expected: Data?, _ taking: TakingAlong? = nil,
        store: WritingStore, in write: PersonalWriteDoor.Entry
    ) throws -> (stored: Data, outcome: LampDocumentSaveOutcome)? {
        let documents = store.database.roots.documentStore
        if let taking, let expected {
            guard !taking.wasDeleted(name, documents) else { return nil }
            return try documents.takeAlong(name, taking.links, saving: data, over: expected, takingOld: taking.old)
                .map { ($0.data, $0.outcome) }
        }
        guard store.usesLibrary else {
            return try documents.write(data, writingID: writingID, name: name, replacing: expected)
                ? (data, .nothingToRecord) : nil
        }
        return try documents.write(
            data, writingID: writingID, name: name, replacing: expected,
            savedBy: .person(writingID: writingID, inLibraryAt: store.database.phone.library.rootURL)
        ).map { (data, $0) }
    }

    /// How a document opened before its writing was recovered goes with it.
    fileprivate struct TakingAlong: Sendable {
        let links: LampDocumentLinks
        /// Whether the old file goes too.
        let old: Bool
        /// It has been at the new writing.
        let wasThere: Bool

        /// Core can't tell one that has yet to go there from one deleted
        /// there since, and would put it back unasked.
        func wasDeleted(_ name: String, _ documents: LampWritingDocumentStore) -> Bool {
            func isThere(_ id: String) -> Bool {
                FileManager.default.fileExists(atPath: documents.folderURL(writingID: id).appendingPathComponent(name).path)
            }
            // The old one first: one taken along is there before that goes.
            let isLeft = isThere(links.old)
            return !isThere(links.new) && (wasThere || !isLeft)
        }
    }

    @MainActor
    fileprivate static func takingAlong(_ name: String, from opener: String, _ line: WritingSaveLine?) -> TakingAlong? {
        guard let line, let links = line.links(from: opener) else { return nil }
        return .init(links: links, old: line.takesOld(links), wasThere: line.hasSavedAtHome(document: name))
    }

    /// Whether a save refused is worth another try: the document went with
    /// its writing meanwhile, or the links it was `taking` are made again.
    @MainActor
    fileprivate static func fits(
        _ taking: TakingAlong?, from opener: String, _ line: WritingSaveLine?, store: WritingStore
    ) async -> Bool {
        guard let taking else { return line?.links(from: opener) != nil }
        await line?.renewLinks(taking.links, store: store)
        return true
    }

    /// What was just saved, as it is beside its writing now. Never read back
    /// from there: another view's words can stand there, and a page that held
    /// those as its own would save over them unasked.
    @MainActor
    private static func following(
        _ saved: WritingDocumentContents, to home: String, _ line: WritingSaveLine?
    ) async -> WritingDocumentContents {
        guard let beside = saved.beside, let links = line?.links(from: beside), LampExactID.same(home, links.new) else { return saved }
        return await Task.detached { WritingDocumentContents(links.relinked(saved.bytes), beside: links.new) }.value
    }

    /// Runs one of the person's saves of `name` off the main thread, then does
    /// what core's answer asks for, all as part of `write`: a wipe waits for
    /// the file, its record and the writing put back, or refuses all three.
    /// Gives the writing it's saved beside in the end. Throws, though it's
    /// written, if the writing couldn't be put back or the file couldn't go
    /// with it.
    @MainActor
    fileprivate static func saving<Written: Sendable>(
        _ name: String, beside writingID: String, _ line: WritingSaveLine?, store: WritingStore,
        in write: PersonalWriteDoor.Entry, _ body: sending @escaping () throws -> (Written, LampDocumentSaveOutcome)
    ) async throws -> (Written, home: String) {
        line?.began(document: name)
        defer { line?.ended(document: name) }
        // A save ahead in the writing's line shares this way in. Left at a
        // door shut meanwhile, it would hold up what the wipe waits for.
        let place = line.flatMap { line in write.handOn().map(line.hold) }
        defer { if let place { line?.release(place) } }
        let unrecorded = store.database.unrecordedDocumentSaves
        let turn = unrecorded.begin()
        let (written, outcome) = try await Task.detached(priority: .userInitiated, operation: body).value
        switch outcome {
        case .nothingToRecord: return (written, writingID)
        case .recorded(let fate):
            unrecorded.forget(writingID, upTo: turn)
            guard fate.asksForItsWriting else { break }
            if await line?.bringBack(writingID, in: write) == .failed { line?.waits(document: name) }
            if let stopped = line?.access.stopped { throw WritingDocumentProblem.stopped(stopped) }
        case .notRecorded(let save):
            line?.waits(document: name)
            unrecorded.keep(save, of: name, beside: writingID, line, store: store, since: write.count, turn: turn)
        }
        line?.saved(document: name, beside: writingID)
        return (written, try await follow(name, from: writingID, line, store: store, in: write))
    }

    /// As `saving` ends, for one that could be recorded only later.
    @MainActor
    fileprivate static func bringBack(
        _ name: String, beside writingID: String, _ line: WritingSaveLine, store: WritingStore, in write: PersonalWriteDoor.Entry
    ) async {
        line.began(document: name)
        defer { line.ended(document: name) }
        if await line.bringBack(writingID, in: write) == .failed { line.waits(document: name) }
        do {
            guard try await follow(name, from: writingID, line, store: store, in: write) != writingID else { return }
            NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
        } catch { NSLog("%@", "[Writing] A document couldn't go with its writing: \(error)") }
    }

    /// Takes a document just saved to its writing's new ID, if a recovery
    /// gave it one meanwhile.
    @MainActor
    private static func follow(
        _ name: String, from writingID: String, _ line: WritingSaveLine?, store: WritingStore, in write: PersonalWriteDoor.Entry
    ) async throws -> String {
        guard let line, let home = line.links(from: writingID)?.new else { return writingID }
        guard await take(name, from: writingID, line, store: store, in: write)
        else { throw WritingDocumentProblem.leftBehind }
        return home
    }

    /// Takes a document saved earlier with its writing, as that is recovered.
    @MainActor
    static func takeAlong(
        _ name: String, from writingID: String, _ line: WritingSaveLine, store: WritingStore, since: Int
    ) async -> Bool {
        guard let write = try? await store.database.personalWrites.entry(since: since) else { return false }
        defer { write.end() }
        return await take(name, from: writingID, line, store: store, in: write)
    }

    /// False if it couldn't be, or another file has its name there.
    @MainActor
    private static func take(
        _ name: String, from old: String, _ line: WritingSaveLine, store: WritingStore, in write: PersonalWriteDoor.Entry
    ) async -> Bool {
        enum Took {
            case taken(LampDocumentSaveOutcome), already, refused, gone
        }
        for isLast in [false, true] {
            guard let links = line.links(from: old) else { return false }
            let files = OpenFiles.Hold(writing: links.new), takingOld = line.takesOld(links)
            defer { files.end() }
            let turn = store.database.unrecordedDocumentSaves.begin()
            let took = try? await Task.detached(priority: .userInitiated) { () -> Took? in
                let documents = store.database.roots.documentStore
                do {
                    return try documents.takeAlong(name, links, takingOld: takingOld).map { .taken($0.outcome) } ?? .refused
                } catch CocoaError.fileReadNoSuchFile {
                    // Another save of it, or a pass, took it already. Its words
                    // there may differ, and arrive as any others do.
                    let there = documents.folderURL(writingID: links.new).appendingPathComponent(name)
                    return FileManager.default.fileExists(atPath: there.path) ? .already : .gone
                }
            }.value
            switch took {
            case nil: return false
            case .refused, .gone:
                await line.renewLinks(links, store: store)
                if case .refused = took, !isLast { continue }
                return false
            case .already: await line.renewLinks(links, store: store)
            case .taken: break
            }
            line.saved(document: name, beside: links.new)
            store.database.unrecordedDocumentSaves.forget(links.old, movedWith: name)
            if case .taken(.notRecorded(let save)) = took {
                store.database.unrecordedDocumentSaves.keep(
                    save, of: name, beside: links.new, line, store: store, since: write.count, turn: turn
                )
            }
            return true
        }
        return false
    }

    /// Whether a file no longer listed has really gone from its writing: one
    /// being saved as the writing is recovered is on its way there.
    @MainActor
    static func hasGone(
        _ name: String, from writingID: String, beside line: WritingSaveLine?, store: WritingStore
    ) async -> Bool {
        while true {
            while line?.isSaving(document: name) == true { try? await Task.sleep(for: .milliseconds(50)) }
            let home = line?.home(of: writingID) ?? writingID
            if await load(writingID: home, store: store).contains(where: { $0.id == name }) { return false }
            // It can have gone to a home it was given as the old one was read.
            if line?.isSaving(document: name) != true, LampExactID.same(line?.home(of: writingID) ?? writingID, home) { return true }
        }
    }

    /// Removes a file everywhere, as the writer saw it (`seen`): here, and
    /// by a deletion the next pass carries to the server this device syncs
    /// with. A copy sync brought in since is kept under a copy's name, which
    /// is returned.
    @MainActor
    static func delete(
        writingID: String, name: String, seen: Data, store: WritingStore = .shared, beside line: WritingSaveLine?, since: Int
    ) async throws -> String? {
        let files = OpenFiles.Hold(writing: line?.home(of: writingID) ?? writingID)
        defer { files.end() }
        let write = try await store.database.personalWrites.entry(since: since)
        defer { write.end() }
        let source = libraryEndpoint(for: store.manager.getStorage())?.librarySource
        let device = LibrarySyncPass.deviceName
        // The file may have gone with its writing since it was opened.
        func look() async -> (writingID: String, seen: Data, isSeen: Bool) {
            guard let links = line?.links(from: writingID) else { return (writingID, seen, true) }
            return await Task.detached(priority: .userInitiated) {
                let documents = try? store.database.readRoots.documentStore.documents(writingID: links.new)
                guard let there = documents?.first(where: { $0.name == name })?.data else { return (links.old, seen, true) }
                let relinked = links.relinked(seen)
                return (links.new, relinked, there == relinked)
            }.value
        }
        var kept: String?
        while true {
            var place = await look()
            if !place.isSeen, let links = line?.links(from: writingID) {
                await line?.renewLinks(links, store: store)
                place = await look()
            }
            let copy = try await Task.detached(priority: .userInitiated) { [place] in
                try LibrarySyncPass.deleteDocument(
                    writingID: place.writingID, name: name, seen: place.seen, source: source, device: device,
                    database: store.database, in: write
                )
            }.value
            kept = copy ?? kept
            // A pass can take it to the new writing just before that.
            guard let links = line?.links(from: writingID), LampExactID.same(place.writingID, links.old),
                  await !LampExactID.same(look().writingID, links.old) else { break }
        }
        await store.manager.scheduleLibraryPass()
        return kept
    }

    /// A name typed for a new file, given `.md` when it has no extension a
    /// document takes; nil when no document can be called that.
    static func newName(from typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        let name = LampWritingWorkspaceLayout.documentExtensions.contains(ext) ? trimmed : "\(trimmed).md"
        return LampWritingWorkspaceLayout.isDocumentName(name) ? name.precomposedStringWithCanonicalMapping : nil
    }
}

private extension LampDocumentSaveFate {
    /// The row has gone, so a view still holding the text is to put it back.
    /// Deleted here, it can't, and is the one to say so.
    var asksForItsWriting: Bool { self != .kept }
}

/// A document's save that went no further than its own file.
enum WritingDocumentProblem: LocalizedError {
    /// Its writing can't be saved any more, for the reason given.
    case stopped(String)
    /// Its writing was recovered under another ID, where this couldn't go.
    case leftBehind

    var errorDescription: String? {
        switch self {
        case .stopped(let why): why
        case .leftBehind: "This writing’s module was deleted on another device, so the writing was saved in My Writing. This file couldn’t be saved there with it."
        }
    }
}

/// Saves of documents that the library was too busy to record, the newest for
/// each writing. Tried again as each pass begins, one round at a time and a
/// few times each. A wipe drops them all. Newer is by when each save began:
/// two of one writing can end in either order.
@MainActor
final class UnrecordedDocumentSaves {
    private final class Kept {
        let save: LampUnrecordedDocumentSave
        let name: String
        let store: WritingStore
        weak var line: WritingSaveLine?
        /// What this device had ended as the document was saved.
        let since: Int
        let turn: Int
        /// A pass can take the writing before the library hears of the save.
        let files: OpenFiles.Hold
        var triesLeft = 5

        init(
            _ save: LampUnrecordedDocumentSave, of name: String, beside writingID: String, _ line: WritingSaveLine?,
            store: WritingStore, since: Int, turn: Int
        ) {
            self.save = save
            self.name = name
            self.store = store
            self.line = line
            self.since = since
            self.turn = turn
            files = .init(writing: writingID)
        }
    }
    private var kept: [LampExactID: Kept] = [:]
    private var round: Task<Void, Never>?
    private var turns = 0

    nonisolated init() {}

    var count: Int { kept.count }

    /// A save is beginning. What it gives says which came first.
    func begin() -> Int {
        turns += 1
        return turns
    }

    func keep(
        _ save: LampUnrecordedDocumentSave, of name: String, beside writingID: String, _ line: WritingSaveLine?,
        store: WritingStore, since: Int, turn: Int
    ) {
        let id = LampExactID(writingID)
        if let other = kept[id], other.turn > turn { return }
        kept[id] = Kept(save, of: name, beside: writingID, line, store: store, since: since, turn: turn)
    }

    /// The save that began at `turn` was recorded, and stands for any before it.
    func forget(_ writingID: String, upTo turn: Int) {
        let id = LampExactID(writingID)
        if let other = kept[id], other.turn <= turn { kept[id] = nil }
    }

    /// The file is beside its recovered writing now, whose own save of it
    /// stands for this one. Tried again, this would copy it there again,
    /// deleted there since or not.
    func forget(_ writingID: String, movedWith name: String) {
        let id = LampExactID(writingID)
        if kept[id]?.name == name { kept[id] = nil }
    }

    func forgetAll() { kept = [:] }

    /// Tries each once, after any round under way: a pass is about to weigh
    /// deletions against what these record.
    func retry(through door: PersonalWriteDoor) async {
        while let round { await round.value }
        let next = Task {
            defer { round = nil }
            for id in kept.keys { await retry(id, through: door) }
        }
        round = next
        await next.value
    }

    /// It's in its file, but a deletion made elsewhere can still take that.
    /// Nothing is copied once a wipe has taken it.
    private static func offer(_ text: String, of name: String, while isHere: @escaping () -> Bool) {
        TopAlert(
            title: "File Not Fully Saved",
            message: "Lamp couldn’t finish saving “\(name)”. If its writing was deleted on another device, the file may be deleted here too. Copy your text to keep it.",
            buttons: [
                ("Copy Text", .default, { if isHere() { UIPasteboard.general.string = text } }),
                ("OK", .cancel, {}),
            ]
        ).show()
    }

    private func retry(_ id: LampExactID, through door: PersonalWriteDoor) async {
        guard let item = kept[id] else { return }
        let write: PersonalWriteDoor.Entry
        switch door.enterAlone(since: item.since) {
        case .enter(let entry): write = entry
        case .refused(.wiped): return kept[id] = nil
        // Not now.
        case .wait, .refused(.unfinished): return
        }
        // Shared with what's ahead in line until all this ends, as in `saving`.
        let line = item.line
        let place = line.flatMap { line in write.handOn().map(line.hold) }
        func leave() {
            if let place { line?.release(place) }
            write.end()
        }
        let save = item.save
        let outcome = await Task.detached(priority: .userInitiated) { save.retry() }.value
        // A newer save stands for this one, whatever came of it.
        guard kept[id] === item else { return leave() }
        switch outcome {
        case .notRecorded where item.triesLeft > 1:
            item.triesLeft -= 1
        case .notRecorded(let save):
            NSLog("%@", "[Writing] Gave up recording a document's save: \(save.reason)")
            let documents = item.store.database.readRoots.documentStore, name = item.name
            let text = await Task.detached(priority: .userInitiated) {
                (try? documents.documents(writingID: id.string))?.first { $0.name == name }?.text
            }.value
            guard kept[id] === item else { return leave() }
            kept[id] = nil
            // Not `item`, which would hold the writing open to sync until the
            // offer is answered.
            if let text { Self.offer(text, of: name) { [since = item.since] in (try? door.check(since: since)) != nil } }
        case .nothingToRecord:
            kept[id] = nil
        case .recorded(let fate):
            kept[id] = nil
            guard fate.asksForItsWriting, let line else { break }
            // The pass doesn't wait on the view's line.
            Task {
                await WritingDocuments.bringBack(item.name, beside: id.string, line, store: item.store, in: write)
                leave()
            }
            return
        }
        leave()
    }
}

/// A writing's files, as the Mac's workspace keeps them: the writing, and
/// beside it its outline, notes and sources. Opened over the writing in any
/// mode, so a file can be read while the writing is written or presented.
struct WritingFilesSheet: View {
    let writingID: String
    let writingTitle: String
    let canEdit: Bool
    /// Whether the assistant's changes are marked (`AIFeatures.marksReviews`
    /// and the writing the writer's to change), as in the writing itself.
    var showsMarks = false
    /// The writing's reading size, which a file is read at too.
    let fontSize: CGFloat
    var store: WritingStore = .shared
    /// The open writing's saves, for one that has to put the writing back.
    let line: WritingSaveLine?
    /// What this device had ended before the writing was read. Everything
    /// saved from here gives it.
    let since: Int
    @Environment(\.dismiss) private var dismiss
    @State private var files: [WritingFile] = []
    @State private var loaded = false
    @State private var editing: WritingDocumentEditing?
    @State private var deleting: WritingDocument?
    @State private var notice: String?
    /// How many of the assistant's changes each file holds still to read.
    @State private var toReview: [String: Int] = [:]
    @State private var countReads = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    // The writing itself, which is where the sheet goes back to.
                    Button { dismiss() } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.richtext")
                                .foregroundStyle(LampTheme.caption)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(writingTitle.isEmpty ? "Untitled" : writingTitle)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Text("This writing")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tint)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Section {
                    ForEach(files) { file in
                        let document = file.document
                        NavigationLink(value: document.name) {
                            fileRow(file)
                        }
                        .swipeActions {
                            if canEdit {
                                Button(role: .destructive) { deleting = document } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    if loaded && files.isEmpty {
                        Text("No other files yet.")
                            .foregroundStyle(.secondary)
                    }
                    if canEdit {
                        Button {
                            editing = WritingDocumentEditing(writingID: writingID, file: nil, since: since)
                        } label: {
                            Label("Add File", systemImage: "doc.badge.plus")
                        }
                    }
                } header: {
                    Text("Other Files")
                } footer: {
                    Text("The outline, notes and sources kept beside this writing, on the Mac and here.")
                }
            }
            .navigationTitle("Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .navigationDestination(for: String.self) { name in
                let file = files.first { $0.id == name }
                if WritingDocumentText.isMarkdown(name) {
                    WritingDocumentPage(
                        writingID: writingID,
                        name: name,
                        file: file,
                        canEdit: canEdit,
                        showsMarks: showsMarks,
                        fontSize: fontSize,
                        store: store,
                        line: line,
                        since: since
                    )
                } else {
                    WritingFileView(
                        writingID: writingID,
                        name: name,
                        file: file,
                        canEdit: canEdit,
                        showsMarks: showsMarks,
                        fontSize: fontSize,
                        store: store,
                        line: line,
                        since: since,
                        onEdit: { editing = WritingDocumentEditing(writingID: writingID, file: $0, since: since) },
                        onDelete: { deleting = $0 }
                    )
                }
            }
        }
        // A recovery gives the writing another ID.
        .task(id: writingID) { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
            editing = nil
            files = []
            dismiss()
        }
        .onReceive(NotificationCenter.default.publisher(for: .writingDocumentsDidChange)) { _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .writingReviewsDidChange)) { _ in
            Task { await reload() }
        }
        .onChange(of: showsMarks) { Task { await reload() } }
        .opensLinksOver()
        .lampSheet(item: $editing) { editing in
            let current = files.first { $0.id == editing.document?.name }
            WritingDocumentEditor(editing: editing, current: current, store: store, line: line) {
                Task { await reload() }
            }
        }
        .confirmationDialog(
            "Delete \(deleting?.name ?? "this file")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { document in
            Button("Delete File", role: .destructive) { Task { await delete(document) } }
        } message: { _ in
            Text("It's deleted on your other devices too.")
        }
        .alert(
            "Kept a Copy",
            isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func fileRow(_ file: WritingFile) -> some View {
        let document = file.document
        let isText = file.contents.decoded != nil
        let icon = WritingDocumentText.isMarkdown(document.name) ? "doc.text" : "doc.plaintext"
        return HStack(spacing: 12) {
            Image(systemName: isText ? icon : "doc.questionmark")
                .foregroundStyle(LampTheme.caption)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(document.name)
                        .lineLimit(2)
                    if document.isKeptCopy {
                        Text("Kept copy")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
                if let modified = document.modified {
                    Text("Edited \(modified, format: .relative(presentation: .named))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !isText {
                    Text("Can't be edited here")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let count = toReview[document.name], count > 0 {
                    Label("\(count) to review", systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color(uiColor: WritingDocumentText.markEdge))
                        .labelStyle(TightDotLabelStyle())
                }
            }
        }
    }

    private func reload() async {
        countReads += 1
        let read = countReads
        let loaded = await WritingDocuments.load(writingID: writingID, store: store)
        guard read == countReads, !Task.isCancelled else { return }
        files = loaded
        self.loaded = true
        guard showsMarks else {
            toReview = [:]
            return
        }
        let writingID = writingID
        let known = Dictionary(uniqueKeysWithValues: loaded.map {
            ($0.id, WritingReviewTexts.shared.known(for: writingID, document: $0.id))
        })
        let counts = await Task.detached(priority: .utility) { [store] in
            Dictionary(uniqueKeysWithValues: loaded.map { file in
                guard let text = file.contents.decoded?.text else { return (file.id, 0) }
                return (file.id, WritingDocumentMarks.load(
                    writingID: writingID, document: file.id, text: text, known: known[file.id] ?? [],
                    reviews: store.database.readRoots.reviewStore
                )?.count ?? 0)
            })
        }.value
        guard read == countReads else { return }
        if toReview != counts { toReview = counts }
    }

    private func delete(_ document: WritingDocument) async {
        do {
            // A copy sync brought in since it was shown is kept.
            if let kept = try await WritingDocuments.delete(
                writingID: writingID, name: document.name, seen: document.data, store: store, beside: line, since: since
            ) {
                notice = "It changed on another device meanwhile, so that version is kept as \(kept)."
            }
        } catch PersonalWriteEnded.wiped {
        } catch {
            notice = error.localizedDescription
        }
        await reload()
    }
}

/// A small dot before a caption, in the caption's colour.
private struct TightDotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 6))
            configuration.title
        }
    }
}

/// A document's review marks as its reader draws them: carried to the text
/// it shows, that text with a marker at each passage's edges, and for each
/// passage in order its range there and what restoring it would put back.
struct WritingDocumentMarks: Equatable, Sendable {
    let text: String
    let marked: String
    let ranges: [NSRange]
    let changes: [LampWritingReview.Change?]
    /// How many passages are still to read, places words were taken out
    /// among them: one for each range, as the reader lists and clears each
    /// on its own.
    let count: Int

    /// Nil where the document has none to draw. Off the main actor: the
    /// whole document is compared.
    nonisolated static func load(
        writingID: String, document: String, text: String, known: [String],
        reviews: LampWritingReviewStore = ModuleDatabase.shared.readRoots.reviewStore
    ) -> Self? {
        guard let review = try? reviews.review(writingID: writingID, document: document),
              !review.isEmpty else { return nil }
        let live = review.carryingToText(text, from: known)
        let drawing = live.drawing(in: text)
        guard let marked = drawing.markedMarkdown else { return nil }
        return Self(text: text, marked: marked, ranges: drawing.ranges, changes: drawing.changes, count: drawing.ranges.count)
    }
}

/// One of a writing's Markdown files in the writing's own editor: read and
/// written there as the writing is, so it reads exactly as the editor reads
/// it, and its review marks are the editor's own, cleared a paragraph at a
/// time with its ✓, put back with its preview, counted and stepped through
/// from the bar. Opened to read, where links open, and edited from Edit.
///
/// Only what the writer changed is saved. The editor writes Markdown back in
/// its own spelling, so what it makes of the file untouched (`baseline`) is
/// taken as the file, and a text that's neither that nor what's stored is an
/// edit. A file opened and left is never rewritten, and what it holds that
/// the editor can't show (an HTML comment) stays until it's edited visually;
/// Edit Markdown Source edits it as written. Each save is over the copy it
/// was built on: one that changed elsewhere meanwhile is the writer's to
/// keep beside it or let go. Plain text keeps its own reader
/// (`WritingFileView`).
struct WritingDocumentPage: View {
    let writingID: String
    let name: String
    /// The file as it's stored now, nil once it's deleted.
    let file: WritingFile?
    let canEdit: Bool
    /// Whether marks are drawn (`AIFeatures.marksReviews` and the writing
    /// the writer's to change).
    let showsMarks: Bool
    let fontSize: CGFloat
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.positions) private var positions
    @SceneStorage("readerTranslationId") private var readerTranslation = ""
    private let store: WritingStore
    private let line: WritingSaveLine?
    @StateObject private var review: WritingReviewSession
    @State private var text = ""
    /// The stored copy the page's text is built on, which a save replaces.
    @State private var held: WritingDocumentContents?
    /// The writing that copy is beside. A recovery can give the writing
    /// another ID, and this file goes with it once it's saved again.
    @State private var heldBeside: String
    private var home: String { line?.home(of: writingID) ?? writingID }
    private var opened: Data? { held?.bytes }
    private var storedText: String? { held?.decoded?.text }
    private var editable: Bool {
        ended == nil && line?.access.isStopped != true && held?.editable(canEdit: canEdit) == true
    }
    /// The editor's own Markdown for the copy it holds, untouched.
    @State private var baseline: String?
    @State private var editing = false
    @State private var coordinator: TipTapEditorCoordinator?
    @State private var saveTask: Task<Void, Never>?
    @State private var saving = false
    /// The text is being kept as a copy, and the page can't be typed in.
    @State private var keeping = false
    /// A restore under way: the copy it's made from, which its write
    /// replaces, and nothing else taken in until it's written.
    @State private var restoreBase: WritingDocumentContents?
    @State private var changedMeanwhile = false
    @State private var deletedWhileEdited = false
    @State private var leftBehind = false
    @State private var leavingUnsaved = false
    /// Going back, which asks for itself what a refused save would say.
    @State private var asksOnLeaving = false
    @State private var failedOnLeaving = false
    /// To be asked what to keep once `problem` is answered.
    @State private var asksNext = false
    @State private var problem: String?
    @State private var confirmingDelete = false
    @StateObject private var alerts = AlertsKeptUp()
    /// The file's Markdown opened as written, for what the visual editor
    /// doesn't keep (an HTML comment, say), which a visual edit would drop.
    @State private var editingSource: WritingDocumentEditing?
    @State private var leaving = false
    /// The copy shown when Delete was asked for: the one the writer chose to
    /// delete, a newer one from elsewhere being kept.
    @State private var deleteSeen: Data?
    /// A copy from elsewhere being taken in, and the newest to follow it:
    /// one at a time, so each is checked against the page as the last left it.
    @State private var takingIncoming = false
    @State private var nextIncoming: WritingDocumentContents?
    /// A restore written but not recorded (its record couldn't be saved):
    /// recorded with the first save that writes its text.
    @State private var unrecordedRestore: (plan: LampWritingReview.RestorePlan, base: String, restored: String, known: [String])?
    /// What this device had ended before the file was read.
    private let since: Int
    /// Refused at the door. Nothing here is saved again, and the page can
    /// be left with its text unsaved.
    @State private var ended: PersonalWriteEnded?

    init(
        writingID: String, name: String, file: WritingFile?, canEdit: Bool, showsMarks: Bool, fontSize: CGFloat,
        store: WritingStore = .shared, line: WritingSaveLine?, since: Int
    ) {
        self.writingID = writingID
        self.name = name
        self.file = file
        self.canEdit = canEdit
        self.showsMarks = showsMarks
        self.fontSize = fontSize
        self.store = store
        self.line = line
        self.since = since
        _review = StateObject(wrappedValue: WritingReviewSession(store: store))
        // Taken from the file as it's opened: set here, not on appearing,
        // since the page isn't there to appear until they are.
        _text = State(initialValue: file?.contents.decoded?.text ?? "")
        _held = State(initialValue: file?.contents)
        _heldBeside = State(initialValue: file?.contents.beside ?? writingID)
    }

    /// What the marks are followed for.
    private struct Following: Equatable {
        let writingID: String
        let isShown: Bool?
    }

    /// Show the passages counted in Files as soon as the document opens.
    /// Only editing offers to clear a mark or put the earlier words back.
    var marksShown: Bool { showsMarks && editable }

    private func isEdit(_ candidate: String) -> Bool {
        held?.isEdit(candidate, baseline: baseline, canEdit: canEdit) == true
    }

    /// While it's edited the page can hold typing it has yet to report, and
    /// what is being saved or kept can still be refused.
    private var holdsTyping: Bool {
        editing || isSaving || holdsUnsaved
    }

    private var isSaving: Bool { leaving || saving || keeping || takingIncoming || restoreBase != nil }

    /// Words here that are stored nowhere, though the writing may have
    /// stopped taking them since they were typed.
    private var holdsUnsaved: Bool { held?.isEdit(text, baseline: baseline, canEdit: true) == true }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            if storedText != nil {
                TipTapEditorView<EmptyView>(
                    markdownContent: $text,
                    fontSize: fontSize,
                    editMode: .visual,
                    viewMode: editable && editing && !keeping ? .edit : .read,
                    header: nil,
                    showsHeader: false,
                    onCoordinatorReady: connect
                )
            } else if let opened {
                ScrollView { WritingFilePreview(data: opened, fontSize: fontSize) }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        // Left only once what was typed is saved: the page reports typing a
        // moment late, and a save refused once it had gone would have
        // nowhere to ask what to keep.
        .navigationBarBackButtonHidden(true)
        .interactiveDismissDisabled(true)
        .notesUnsaved(holdsTyping, isSaving: isSaving || asksOnLeaving)
        .keepsUp(alerts, while: alerted)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { Task { await leave() } } label: {
                    Image(systemName: "chevron.backward")
                }
                .accessibilityLabel("Files")
                .disabled(leaving || asksOnLeaving)
            }
            if editable, file != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editing ? "Done" : "Edit") {
                        if editing { Task { await finishEditing() } } else { editing = true }
                    }
                    // Not before the page is there to take the mode.
                    .disabled(coordinator == nil || leaving)
                }
            }
            if canEdit, file != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if editable {
                            Button("Edit Markdown Source", systemImage: "chevron.left.forwardslash.chevron.right") {
                                Task { await editSource() }
                            }
                        }
                        Button("Delete File", systemImage: "trash", role: .destructive) {
                            deleteSeen = opened
                            confirmingDelete = true
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More")
                }
            }
            if editing, marksShown, review.count > 0 {
                ToolbarItem(placement: .bottomBar) { reviewMenu }
            }
        }
        .lampSheet(item: $editingSource, onDismiss: {
            // The file can have gone while that was open.
            Task { await leftTheList() }
        }) { editing in
            WritingDocumentEditor(editing: editing, current: file, store: store, line: line) {
                NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
            }
        }
        .onChange(of: text) { _, now in
            guard editable else { return }
            review.textChanged(now)
            scheduleSave()
        }
        // Changed elsewhere and brought in by sync: taken in where nothing
        // typed here, reported or not, waits to be saved; otherwise the
        // writer chooses.
        .onChange(of: file?.document.data) { _, _ in
            guard let stored = file?.contents else { return }
            Task { await incoming(stored) }
        }
        .onChange(of: file == nil) { _, gone in
            guard gone else { return }
            Task { await leftTheList() }
        }
        // Lamp left with typing not yet saved: saved now, with time asked
        // for to finish.
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active, editable else { return }
            let background = UIApplication.shared.beginBackgroundTask(withName: "Save file")
            Task {
                await saveEverything()
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
        }
        .task(id: Following(writingID: writingID, isShown: editable ? marksShown : nil)) {
            await review.follow(writingID: writingID, document: name, text: text, isShown: marksShown, hasMarks: editable, since: since)
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in letGo() }
        .onAppear { SwipeBack.holds += 1 }
        .onDisappear { SwipeBack.holds = max(0, SwipeBack.holds - 1) }
        .confirmationDialog("Delete \(name)?", isPresented: alerts.up($confirmingDelete), titleVisibility: .visible) {
            Button("Delete File", role: .destructive) { Task { await delete() } }
        } message: {
            Text("It's deleted on your other devices too.")
        }
        .alert("Changed on Another Device", isPresented: alerts.up($changedMeanwhile)) {
            Button("Keep Mine as a Copy") { Task { await keepAsCopy() } }
            Button("Use the Other Version", role: .destructive) { Task { await takeStored() } }
        } message: {
            Text("This file changed elsewhere while you were editing it. Your text can be kept beside it as a copy.")
        }
        .alert("Deleted on Another Device", isPresented: alerts.up($deletedWhileEdited)) {
            Button("Keep Mine as a Copy") { Task { await keepAsCopy() } }
            Button("Discard Mine", role: .destructive) { dismiss() }
        } message: {
            Text("This file was deleted elsewhere while you were editing it. Your text can be kept as a copy.")
        }
        .leftBehindAlert(alerts.up($leftBehind)) { Task { await keepAsCopy() } }
        .leavingUnsavedAlert(alerts.up($leavingUnsaved), name: name, text: text) { dismiss() }
        .alert(
            "Can’t Save",
            isPresented: alerts.up(Binding(get: { problem != nil }, set: { if !$0 { problemAnswered() } }))
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .alert(
            "Can’t Restore Original Wording",
            isPresented: alerts.up(Binding(get: { review.restoreRefusal != nil }, set: { if !$0 { review.restoreRefusal = nil } }))
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(review.restoreRefusal ?? "")
        }
        .alert("Restore Not Saved", isPresented: alerts.up($review.restoreUnsaved)) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The original wording is back on the page, but the file couldn’t be saved with it. Undo it, or edit and it will be saved.")
        }
    }

    /// How many changes are still to read, and stepping through or clearing
    /// them; a paragraph's own ✓ clears that paragraph.
    private var reviewMenu: some View {
        Menu {
            if review.unshownMarks > 0 {
                Section {
                    Text("Some changes can’t be shown here. They’re still counted, and Mark All as Reviewed clears them too.")
                }
            }
            Button { coordinator?.goToReviewMark(forward: true) } label: {
                Label("Next Change", systemImage: "chevron.down")
            }
            Button { coordinator?.goToReviewMark(forward: false) } label: {
                Label("Previous Change", systemImage: "chevron.up")
            }
            if editable {
                Button { review.clearAll() } label: {
                    Label("Mark All as Reviewed", systemImage: "checkmark.circle")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: review.unshownMarks > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                Text(review.count, format: .number)
                    .monospacedDigit()
            }
            .font(.body.weight(.semibold))
        }
        .accessibilityLabel(
            (review.count == 1 ? "1 to Review" : "\(review.count) to Review")
                + (review.unshownMarks > 0 ? ", some can’t be shown here" : "")
        )
    }

    /// A link into Lamp opens in this window, as one in a writing does: a
    /// verse in the reader the writing is over, which can be a book's own.
    @discardableResult
    static func follow(
        _ url: URL, in positions: [AppNavigator.Position], readerTranslation: String = "", orOpen open: (URL) -> Void
    ) -> Task<Void, Never>? {
        guard let window = positions.first?.navigator, LampApplicationLink.isLampLink(url) else {
            open(url)
            return nil
        }
        switch LampbibleURL.parse(url) {
        case .writing(let id):
            return window.openWriting { await LinkedWriting.load(id: id) }
        case .verse(let verse, _, let translation):
            return DevotionalView.openReader(at: verse, translationID: translation, in: positions.last?.navigator)
        default:
            DeepLinkManager.shared.handleURL(url, scene: window.scene, readerTranslationID: readerTranslation)
            return nil
        }
    }

    /// The page shows the file's marks and sends its clears and restores
    /// back, as the writing's does.
    private func connect(_ coordinator: TipTapEditorCoordinator) {
        guard storedText != nil else { return }
        self.coordinator = coordinator
        // The copy held now, as opened, so undo can't go back past it to the
        // empty page; one taken in while the page was loading replaces what
        // it was made with.
        coordinator.load(text)
        // Typed and not yet saved, in a page this one takes the place of, it's
        // an edit still.
        if !isEdit(text) {
            Task {
                let initial = await pageText()
                if self.coordinator === coordinator { baseline = initial }
            }
        }
        // No header over it: the page under the bar, not the space kept for
        // the writing's.
        coordinator.setReadPadding(top: 12)
        coordinator.setReviewMarks(review.markedMarkdown, changes: review.markedChanges)
        review.onMarksChanged = { [weak coordinator] marked, changes in
            coordinator?.setReviewMarks(marked, changes: changes)
        }
        coordinator.onReviewClear = { [weak review] marked, pageText in
            guard editing else { return }
            review?.clear(markedMarkdown: marked, pageText: pageText, answersPage: true, wholeBlock: true)
        }
        coordinator.onReviewRestore = { [weak review] changeID, pageText in
            guard editing else { return }
            review?.restore(changeID: changeID, pageText: pageText)
        }
        coordinator.onLinkTapped = { address in
            guard let url = URL(string: address) else { return }
            Self.follow(url, in: positions, readerTranslation: readerTranslation) { UIApplication.shared.open($0) }
        }
        coordinator.onFootnoteTapped = { [weak coordinator] id in coordinator?.scrollToFootnote(id) }
        coordinator.onReviewMarksRejected = { [weak review] in review?.marksRejected() }
        coordinator.onReviewMarksPartlyDrawn = { [weak review] unshown in review?.marksPartlyDrawn(unshown: unshown) }
        coordinator.onReviewMarksDrawn = { [weak review] in review?.marksDrawn() }
        coordinator.onReviewMarksStale = { [weak review] in review?.refreshMarks() }
        review.applyRestore = { [weak coordinator] restored, expected in
            guard let coordinator else { return nil }
            // Made from the copy held once a save under way has landed,
            // which its write replaces.
            while saving { try? await Task.sleep(for: .milliseconds(50)) }
            guard editable, self.coordinator === coordinator else { return nil }
            restoreBase = held
            let made = await withCheckedContinuation { continuation in
                coordinator.restoreWording(restored, expecting: expected) { continuation.resume(returning: $0) }
            }
            guard let made else {
                restoreBase = nil
                return nil
            }
            // Taken now, so what's written is this text.
            text = made
            return made
        }
        review.line = line
        review.saveRestoredDocument = { plan, base, restored, known in
            defer { restoreBase = nil }
            guard editable, let from = restoreBase ?? held else { return false }
            // Its own write, not the typing's: that one waits.
            saveTask?.cancel()
            while saving { try? await Task.sleep(for: .milliseconds(50)) }
            saving = true
            defer { saving = false }
            let stored = try? await WritingDocuments.saveRestored(
                restored, writingID: writingID, name: name, opened: from,
                plan: plan, base: base, known: known, store: store, beside: line, since: since
            )
            if let stored {
                hold(stored)
                baseline = restored
                await followLinks(of: restored)
                NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
                // Typed meanwhile: saved after.
                if isEdit(text) { scheduleSave() }
            } else {
                // On the page, not recorded: recorded by the save that writes it.
                unrecordedRestore = (plan, base, restored, known)
            }
            return stored != nil
        }
    }

    /// The page's text as it is this moment, typing not yet reported in it.
    private func pageText() async -> String? {
        guard let coordinator else { return nil }
        return await withCheckedContinuation { continuation in
            coordinator.getContent { continuation.resume(returning: $0) }
        }
    }

    /// Whether the page holds an edit not yet saved, reported or not.
    private func hasEdits() async -> Bool {
        guard editable else { return false }
        if let live = await pageText(), live != text { text = live }
        return isEdit(text)
    }

    /// Saves a moment after typing stops, over the copy the text is built on.
    private func scheduleSave() {
        guard editable, isEdit(text) else { return }
        saveTask?.cancel()
        let files = OpenFiles.Hold(writing: writingID)
        saveTask = Task {
            defer { files.end() }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await save()
        }
    }

    private func save() async {
        guard editable, !keeping, let opened = held, !changedMeanwhile, restoreBase == nil else { return }
        // One at a time: the next waits, and saves what's there then.
        guard !saving else { return scheduleSave() }
        // Through the door before `saving`, which others inside wait on.
        let door = store.database.personalWrites
        let write: PersonalWriteDoor.Entry
        do { write = try await door.entry(since: since) } catch { return refused(error) }
        await door.run(as: write) { await save(over: opened) }
    }

    private func save(over opened: WritingDocumentContents) async {
        guard editable, !keeping, held?.bytes == opened.bytes, !changedMeanwhile, restoreBase == nil, !saving
        else { return scheduleSave() }
        let writing = text
        guard isEdit(writing) else { return }
        saving = true
        defer { saving = false }
        do {
            if let stored = try await WritingDocuments.save(
                writing, writingID: writingID, name: name, opened: opened, store: store,
                beside: line, since: since
            ) {
                hold(stored)
                leftBehind = false
                baseline = writing
                await followLinks(of: writing)
                // Saved here while Delete was being asked: still what was seen.
                if deleteSeen != nil { deleteSeen = self.opened }
                await recordRestore(ifSaved: writing)
                // The list's copy too, so the file opened again is this.
                NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
                if isEdit(text) { scheduleSave() }
            } else if await WritingDocuments.hasGone(name, from: writingID, beside: line, store: store) {
                deletedWhileEdited = true
            } else {
                changedMeanwhile = true
            }
        } catch WritingDocumentProblem.leftBehind {
            leftBehind = true
        } catch {
            if asksOnLeaving { failedOnLeaving = true } else { problem = ModuleDatabase.notice(of: error) }
        }
    }

    /// Shows the links as they were just saved, if the writing's new ID
    /// changed them. A page typed in since is left for the next save.
    private func followLinks(of written: String) async {
        guard let coordinator, let line, line.documentText(written) != written, let stored = storedText else { return }
        // Inside the save's write, which a wipe waits for.
        let loaded = await TipTapEditorCoordinator.answer(within: 5) {
            coordinator.load(stored, ifHolding: [written], completion: $0)
        }
        guard let loaded = loaded ?? nil else { return }
        text = stored
        baseline = loaded
    }

    private func hold(_ stored: WritingDocumentContents) {
        held = stored
        heldBeside = stored.beside ?? home
    }

    /// The file isn't among the writing's any more. An edit of one the
    /// writing left behind is saved with the writing; one deleted elsewhere
    /// is the writer's to keep.
    private func leftTheList() async {
        guard await WritingDocuments.hasGone(name, from: writingID, beside: line, store: store) else { return }
        // The source editor is over this page, and would close with it.
        guard editingSource == nil else { return }
        guard editable, await hasEdits() else { return await dismissOrAsk() }
        guard !leftBehind, !keeping else { return }
        if LampExactID.same(heldBeside, home) { deletedWhileEdited = true } else { await save() }
    }

    /// Not a failure: nothing to try again, and the page can be left.
    private func refused(_ error: Error) {
        guard let why = error as? PersonalWriteEnded else {
            problem = ModuleDatabase.notice(of: error)
            return
        }
        guard ended == nil else { return }
        ended = why
        saveTask?.cancel()
        editing = false
        // One alert, or SwiftUI drops the second and its flag stays set.
        if why == .unfinished, !asksOnLeaving { problem = "\(why.localizedDescription) Copy your text before leaving." }
    }

    /// A wipe took the file.
    private func letGo() {
        ended = .wiped
        saveTask?.cancel()
        editing = false
        editingSource = nil
        unrecordedRestore = nil
        nextIncoming = nil
        held = nil
        baseline = nil
        text = ""
        dismiss()
    }

    /// Everything typed, reported or not, saved now. True where nothing's
    /// left unsaved, or nothing can be.
    @discardableResult
    private func saveEverything() async -> Bool {
        saveTask?.cancel()
        guard editable else { return true }
        let edited = await hasEdits()
        while saving || restoreBase != nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard edited || isEdit(text) else { return true }
        await save()
        return ended != nil || !isEdit(text)
    }

    /// Saves everything typed, then goes back to the files; a save refused
    /// stays here, to say so and ask what to keep.
    private func leave() async {
        asksOnLeaving = true
        failedOnLeaving = false
        defer { asksOnLeaving = false }
        // One that is up asks for itself.
        await alerts.settled { alerted }
        guard !alerted else { return }
        // It may never save, and this is the only way out.
        guard await stopEditingAndSave() || failedOnLeaving else { return }
        await dismissOrAsk()
    }

    private var alerted: Bool {
        problem != nil || leavingUnsaved || changedMeanwhile || deletedWhileEdited || leftBehind || confirmingDelete
            || review.restoreRefusal != nil || review.restoreUnsaved
    }

    /// What was typed last, on a page that no longer reports it as an edit.
    private func readLastTyped() async {
        if !editable, baseline != nil, let coordinator, let live = await TipTapEditorCoordinator.answer(within: 1, coordinator.getContent),
           let live, live != text {
            text = live
        }
    }

    /// Asks first if this closes on words that can't be saved any more.
    private func dismissOrAsk() async {
        await readLastTyped()
        guard ended != .wiped, holdsUnsaved else { return dismiss() }
        // Not over another that is up. Those that ask what to keep are
        // answer enough; after one that only says so, this asks.
        guard !changedMeanwhile, !deletedWhileEdited, !leftBehind else { return }
        if problem == nil { leavingUnsaved = true } else { asksNext = true }
    }

    private func problemAnswered() {
        problem = nil
        guard asksNext else { return }
        asksNext = false
        Task { await dismissOrAsk() }
    }

    private func finishEditing() async {
        _ = await stopEditingAndSave()
    }

    /// Typing stopped (the page read-only), then everything typed saved,
    /// the page read once more for what landed before it stopped. False
    /// where a save was refused, the page left to edit.
    private func stopEditingAndSave() async -> Bool {
        leaving = true
        defer { leaving = false }
        guard await saveEverything() else { return false }
        guard editing else { return true }
        editing = false
        try? await Task.sleep(for: .milliseconds(50))
        guard await saveEverything() else {
            editing = true
            return false
        }
        return true
    }

    /// Records a restore whose record didn't save with it, once a save has
    /// written its text: a text since edited away from it isn't it.
    private func recordRestore(ifSaved written: String) async {
        guard let pending = unrecordedRestore else { return }
        // Still standing in what was written, whatever else was typed; gone
        // (undone or written over), there's nothing to record.
        unrecordedRestore = nil
        guard pending.plan.stands(from: pending.base, in: written) else { return }
        let writingID = heldBeside
        let name = name
        let files = OpenFiles.Hold(writing: writingID)
        defer { files.end() }
        // Part of the save that wrote the text.
        guard let write = store.database.personalWrites.handOn() else { return }
        defer { write.end() }
        _ = await Task.detached(priority: .userInitiated) { [store] in
            try? store.database.roots.reviewStore.update(writingID: writingID, document: name) {
                $0.restoringWording(pending.plan, from: pending.base, to: pending.restored, carryingFrom: pending.known)
            }
        }.value
        NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil)
    }

    /// The file's Markdown opened as it's written, everything typed saved
    /// first so the source editor opens on it.
    private func editSource() async {
        guard editable, await saveEverything() else { return }
        let writingID = home
        // As stored now, which is what was just saved, or untouched.
        guard let stored = await WritingDocuments.load(writingID: writingID, store: store).first(where: { $0.id == name }) else { return }
        guard stored.contents.decoded != nil else { return await incoming(stored.contents) }
        guard editable else { return }
        editingSource = WritingDocumentEditing(writingID: writingID, file: stored, since: since)
    }

    /// A copy stored elsewhere: taken in, or, with typing here unsaved, the
    /// writer asked.
    private func incoming(_ stored: WritingDocumentContents) async {
        // One at a time; the newest waiting goes next.
        guard !takingIncoming else {
            nextIncoming = stored
            return
        }
        takingIncoming = true
        defer { takingIncoming = false }
        var next: WritingDocumentContents? = stored
        while let stored = next {
            nextIncoming = nil
            await takeIncoming(stored)
            next = nextIncoming
        }
    }

    private func takeIncoming(_ stored: WritingDocumentContents) async {
        guard ended != .wiped else { return }
        while restoreBase != nil || saving { try? await Task.sleep(for: .milliseconds(50)) }
        guard stored.bytes != opened else { return }
        guard let coordinator, editable else {
            await readLastTyped()
            // Words that can't be saved any more are asked about on leaving.
            guard !holdsUnsaved else { return }
            await take(stored)
            return
        }
        // Check for typing and replace the page in one editor operation.
        // For a non-text arrival, clear the untouched editor before removing
        // it. Its display-only replacements never enter the editor.
        if stored.decoded == nil, editing {
            // No keystroke can land after the check in a page about to go.
            editing = false
            coordinator.setMode(DevotionalViewMode.read.rawValue)
        }
        let untouched = [baseline, storedText].compactMap { $0 }
        let incoming = stored.decoded?.text ?? ""
        let loaded = await withCheckedContinuation { continuation in
            coordinator.load(incoming, ifHolding: untouched) { continuation.resume(returning: $0) }
        }
        if let loaded {
            accept(stored, baseline: loaded)
        } else {
            if let live = await pageText() { text = live }
            let isOwn = await isOwnTakenAlong(stored)
            guard ended != .wiped else { return }
            guard isOwn else { return changedMeanwhile = true }
            hold(stored)
            scheduleSave()
        }
    }

    /// The copy held here, taken to the writing's new ID with its links.
    private func isOwnTakenAlong(_ stored: WritingDocumentContents) async -> Bool {
        guard let held else { return false }
        for isLast in [false, true] {
            guard let line, let links = line.links(from: heldBeside) else { return false }
            let there = await Task.detached { links.relinked(held.bytes) }.value
            if there == stored.bytes { return self.held?.bytes == held.bytes }
            guard !isLast, let write = try? await store.database.personalWrites.entry(since: since) else { return false }
            await line.renewLinks(links, store: store)
            write.end()
        }
        return false
    }

    private func accept(_ stored: WritingDocumentContents, baseline: String?) {
        hold(stored)
        text = stored.decoded?.text ?? ""
        self.baseline = baseline
        if stored.decoded == nil {
            saveTask?.cancel()
            editing = false
            coordinator = nil
            self.baseline = nil
            unrecordedRestore = nil
        }
    }

    /// Takes in a stored copy, in place of the page's.
    private func take(_ stored: WritingDocumentContents) async {
        accept(stored, baseline: nil)
        guard let coordinator else { return }
        coordinator.load(text)
        baseline = await pageText()
    }

    private func takeStored() async {
        guard let stored = await WritingDocuments.load(writingID: home, store: store).first(where: { $0.id == name }) else {
            return dismiss()
        }
        changedMeanwhile = false
        await take(stored.contents)
    }

    private func keepAsCopy() async {
        guard !keeping, let source = held?.decoded else { return }
        // No copy can be kept any more either: the words can still be copied.
        guard editable else { return await dismissOrAsk() }
        keeping = true
        defer { keeping = false }
        // Read after the typing stops, for what the page had yet to report.
        coordinator?.setMode(DevotionalViewMode.read.rawValue)
        if let live = await pageText() { text = live }
        do {
            _ = try await WritingDocuments.saveAsCopy(
                text, writingID: writingID, of: name, source: source, store: store, beside: line, since: since
            )
            await store.manager.scheduleLibraryPass()
            NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
            if file == nil { return dismiss() }
            await takeStored()
        } catch {
            refused(error)
            // Nowhere to keep it. The question before offers no other way out.
            asksNext = problem != nil
        }
    }

    private func delete() async {
        saveTask?.cancel()
        // As last written here: a save under way lands first, so it isn't
        // taken for a copy from elsewhere.
        while saving || restoreBase != nil { try? await Task.sleep(for: .milliseconds(50)) }
        // The copy the writer saw when they asked, or one saved here since:
        // one taken in from elsewhere meanwhile is kept as a copy.
        guard let opened = deleteSeen ?? opened else { return }
        do {
            // A copy sync brought in while this one was open is kept.
            if let kept = try await WritingDocuments.delete(writingID: heldBeside, name: name, seen: opened, store: store, beside: line, since: since) {
                problem = "It changed on another device while open, so that version is kept as \(kept)."
            }
            NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
            dismiss()
        } catch PersonalWriteEnded.wiped {
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Decoding for display can replace characters. Keep that drawing separate
/// from the editor, its review marks and everything that can be saved.
private struct WritingFilePreview: View {
    let data: Data
    let fontSize: CGFloat
    @State private var shown: NSAttributedString?

    private struct Input: Equatable {
        let data: Data
        let fontSize: CGFloat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Can't Be Edited Here", systemImage: "doc.questionmark")
                    .font(.headline)
                Text("This file isn't plain UTF-8 text. Lamp shows what it can read and leaves the file exactly as it is. It still syncs, and you can delete it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            if let shown { WritingFileText(text: shown) }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .task(id: Input(data: data, fontSize: fontSize)) {
            shown = nil
            let text = await Task.detached(priority: .userInitiated) { [data] in
                LampWritingDocumentText.shown(data)
            }.value
            guard !Task.isCancelled else { return }
            shown = WritingDocumentText.plain(text, fontSize: fontSize)
        }
    }
}

/// One of a writing's plain-text files, read as it is, what the assistant
/// changed in it marked, as the writing's own prose is, and the addresses
/// written out in it tappable. A tap on a marked passage shows what it
/// changed, to mark as reviewed or put back. Gone back from once the file is
/// deleted, here or elsewhere. Markdown files open in the writing's editor
/// instead (`WritingDocumentPage`).
struct WritingFileView: View {
    let writingID: String
    let name: String
    let file: WritingFile?
    private var text: String? { file?.contents.decoded?.text }
    private var editable: Bool { file?.contents.editable(canEdit: canEdit) == true }
    let canEdit: Bool
    /// Whether marks are drawn: the AI features on, the writer keeping
    /// marks, and the writing theirs to change (`AIFeatures.marksReviews`).
    let showsMarks: Bool
    let fontSize: CGFloat
    var store: WritingStore = .shared
    let line: WritingSaveLine?
    /// What this device had ended before the file was read.
    let since: Int
    let onEdit: (WritingFile) -> Void
    let onDelete: (WritingDocument) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var marks: WritingDocumentMarks?
    @State private var chosen: ChosenMark?
    @State private var refusal: String?
    @State private var working = false
    /// Counts each read of the marks, so one that finishes after a later one
    /// isn't shown over it.
    @State private var loads = 0

    /// What the marks are read again for: the text, or marks turned on or off.
    struct MarksKey: Equatable {
        let text: String?
        let shown: Bool
    }

    /// The passage a tap chose, as it was drawn then: what it changed, and
    /// its range in the text it was drawn in. Acted on as that, never by its
    /// place among marks read since, which sync may have moved.
    struct ChosenMark: Identifiable {
        let index: Int
        let change: LampWritingReview.Change?
        let range: NSRange
        let text: String
        let verbatim: Bool
        var id: Int { index }
    }

    var body: some View {
        ScrollView {
            if let text {
                // Empty, and nothing taken out of it to put back.
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   marks == nil || marks?.text != text {
                    Text("Nothing in this file yet.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                } else {
                    let plain = WritingDocumentText.plain(shownText(text), fontSize: fontSize)
                    WritingFileText(
                        text: WritingDocumentText.linkingAddresses(WritingDocumentText.drawingMarks(plain, first: 0, open: nil).text),
                        onMark: choose
                    )
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                }
            } else if let file {
                WritingFilePreview(data: file.document.data, fontSize: fontSize)
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if editable, let file {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { onEdit(file) }
                }
            } else if canEdit, let file {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Delete File", systemImage: "trash", role: .destructive) {
                        onDelete(file.document)
                    }
                }
            }
            if editable, showsMarks, let marks, marks.text == text, marks.count > 0 {
                ToolbarItem(placement: .bottomBar) {
                    Menu {
                        // Each change by its words, so every one can be
                        // opened, however its Markdown is drawn.
                        Section("Changes") {
                            ForEach(marks.ranges.indices, id: \.self) { index in
                                Button(excerpt(of: index, in: marks)) { choose(index) }
                            }
                        }
                        Button {
                            clearAll()
                        } label: {
                            Label("Mark All as Reviewed", systemImage: "checkmark.circle")
                        }
                    } label: {
                        // The count beside the mark, as the writing's own
                        // control has it: a bar's label shows its icon alone.
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle")
                            Text(marks.count, format: .number)
                                .monospacedDigit()
                        }
                        .font(.body.weight(.semibold))
                    }
                    .disabled(working)
                    .accessibilityLabel(marks.count == 1 ? "1 to Review" : "\(marks.count) to Review")
                }
            }
        }
        .onChange(of: file == nil) { _, gone in
            guard gone else { return }
            Task {
                if await WritingDocuments.hasGone(name, from: writingID, beside: line, store: store) { dismiss() }
            }
        }
        .task(id: MarksKey(text: text, shown: showsMarks && editable)) { await reloadMarks() }
        .onReceive(NotificationCenter.default.publisher(for: .writingReviewsDidChange)) { _ in
            Task { await reloadMarks() }
        }
        .lampSheet(item: $chosen) { chosen in
            WritingMarkSheet(
                change: chosen.change,
                verbatim: chosen.verbatim,
                canRestore: editable,
                onReviewed: {
                    self.chosen = nil
                    clear(chosen)
                },
                onRestore: {
                    self.chosen = nil
                    Task { await restore(chosen) }
                }
            )
            .presentationDetents([.medium, .large])
        }
        .alert(
            "Can’t Restore Original Wording",
            isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refusal ?? "")
        }
    }

    /// The document's text with its marks' markers in, while they're of the
    /// text shown.
    private func shownText(_ text: String) -> String {
        guard editable, showsMarks, let marks, marks.text == text else { return text }
        // Each marker where it stands, since what's drawn is what's written.
        return LampWritingReviewMarkdown.numbered(marks.marked)
    }

    /// A change named by its words now, or what's there where it took words
    /// out, short enough for a menu.
    private func excerpt(of index: Int, in marks: WritingDocumentMarks) -> String {
        let range = marks.ranges[index]
        let now = index < marks.changes.count ? marks.changes[index]?.now : nil
        let source = (now ?? (marks.text as NSString).substring(with: range)).replacingOccurrences(of: "\n", with: " ")
        // Its words as they read, not their Markdown.
        let words = String(WritingDocumentText.cell(source).characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return "Words taken out" }
        return words.count > 48 ? String(words.prefix(47)) + "…" : words
    }

    private func choose(_ index: Int) {
        guard let marks, index >= 0, index < marks.ranges.count else { return }
        chosen = ChosenMark(
            index: index, change: index < marks.changes.count ? marks.changes[index] : nil,
            range: marks.ranges[index], text: marks.text,
            verbatim: !WritingDocumentText.isMarkdown(name) || WritingDocumentText.inCode(marks.ranges[index], of: marks.text)
        )
    }

    private func reloadMarks() async {
        // Counted first, so a read still running when marks are turned off
        // isn't shown after.
        loads += 1
        let load = loads
        guard editable, showsMarks, let text else {
            chosen = nil
            marks = nil
            return
        }
        let writingID = writingID
        let name = name
        WritingReviewTexts.shared.remember(text, for: writingID, document: name)
        let known = WritingReviewTexts.shared.known(for: writingID, document: name)
        let loaded = await Task.detached(priority: .userInitiated) { [store] in
            WritingDocumentMarks.load(
                writingID: writingID, document: name, text: text, known: known,
                reviews: store.database.readRoots.reviewStore
            )
        }.value
        // Not over a later read, nor a newer text's.
        guard load == loads, !Task.isCancelled, showsMarks, self.text == text else { return }
        if marks != loaded { marks = loaded }
    }

    /// Clears the passage, in the text it was drawn in, the marks carried
    /// there from the texts known.
    private func clear(_ chosen: ChosenMark) {
        change { [range = chosen.range, text = chosen.text] review, known in
            review.clearing(range, in: text, carryingFrom: known)
        }
    }

    private func clearAll() {
        change { review, _ in review.clearingAll() }
    }

    private func change(_ edit: @escaping @Sendable (LampWritingReview, [String]) -> LampWritingReview) {
        let writingID = writingID
        let name = name
        let known = WritingReviewTexts.shared.known(for: writingID, document: name)
        working = true
        let files = OpenFiles.Hold(writing: writingID)
        Task {
            defer {
                files.end()
                working = false
            }
            let write: PersonalWriteDoor.Entry
            do { write = try await store.database.personalWrites.entry(since: since) } catch {
                // The mark is still there; nothing says it was read.
                return
            }
            defer { write.end() }
            await Task.detached(priority: .userInitiated) { [store] in
                _ = try? store.database.roots.reviewStore.update(writingID: writingID, document: name) { edit($0, known) }
            }.value
            WritingReviewMarks.marksChanged(store.manager)
            // The list's counts read again too.
            NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil)
        }
    }

    /// Puts back what the passage's marks replaced: the restored text written
    /// over the document as it was drawn, only if it's still that, and the
    /// restore recorded with it, under the lock a pass takes a download in
    /// under. Nothing is owed: the text written is the text recorded.
    private func restore(_ chosen: ChosenMark) async {
        // The marks it named, in the text it was drawn in, if the document
        // is still that.
        guard let change = chosen.change else { return }
        guard editable, let opened = file?.contents, chosen.text == text else {
            refusal = WritingRestoreRefusal.moved
            return
        }
        await restore(change, of: opened, as: chosen.text)
    }

    private func restore(
        _ change: LampWritingReview.Change, of opened: WritingDocumentContents, as text: String, renewed: Bool = false
    ) async {
        let opener = opened.beside ?? writingID, writingID = line?.home(of: writingID) ?? writingID
        let taking = WritingDocuments.takingAlong(name, from: opener, line)
        let name = name
        let wanted = LampWritingReview.Change.marks(in: change.id)
        var known = WritingReviewTexts.shared.known(for: writingID, document: name)
        if let links = taking?.links {
            let before = WritingReviewTexts.shared.known(for: links.old, document: name)
            known += before + before.map(links.relinked)
        }
        working = true
        defer { working = false }
        let files = OpenFiles.Hold(writing: writingID)
        defer { files.end() }
        let write: PersonalWriteDoor.Entry
        do { write = try await store.database.personalWrites.entry(since: since) } catch {
            if error as? PersonalWriteEnded != .wiped { refusal = error.localizedDescription }
            return
        }
        defer { write.end() }
        do {
            let (restored, home) = try await WritingDocuments.saving(
                name, beside: writingID, line, store: store, in: write
            ) { [store, known] in
                let reviews = store.database.roots.reviewStore
                guard var review = try? reviews.review(writingID: taking?.links.old ?? writingID, document: name) else {
                    throw RestoreRefused(why: WritingRestoreRefusal.moved)
                }
                // A pass takes a file's marks with it.
                if taking != nil, review.isEmpty, let there = try? reviews.review(writingID: writingID, document: name) {
                    review = there
                }
                let plan: LampWritingReview.RestorePlan
                switch review.carryingToText(text, from: known).restoring(marks: wanted, in: text) {
                case .plan(let found): plan = found
                case .notKept: throw RestoreRefused(why: WritingRestoreRefusal.notKept)
                case .notExact, .nothingTouched: throw RestoreRefused(why: WritingRestoreRefusal.edited)
                }
                let restored = plan.applied(to: text)
                guard let (_, outcome) = try WritingDocuments.writeRestored(
                    restored, writingID: writingID, name: name, opened: opened,
                    plan: plan, base: text, known: known, taking, store: store, in: write
                ) else { throw RestoreRefused(why: WritingRestoreRefusal.moved) }
                return (restored, outcome)
            }
            if taking != nil { store.database.unrecordedDocumentSaves.forget(opener, movedWith: name) }
            WritingReviewTexts.shared.remember(line?.documentText(restored) ?? restored, for: home, document: name)
            NotificationCenter.default.post(name: .writingDocumentsDidChange, object: nil)
            WritingReviewMarks.marksChanged(store.manager)
        } catch {
            if error is RestoreRefused, !renewed, await WritingDocuments.fits(taking, from: opener, line, store: store),
               let inside = write.handOn() {
                return await store.database.personalWrites.run(as: inside) {
                    await restore(change, of: opened, as: text, renewed: taking != nil)
                }
            }
            refusal = (error as? RestoreRefused)?.why ?? error.localizedDescription
        }
    }

    private struct RestoreRefused: Error {
        let why: String
    }
}

/// What a marked passage in a file changed, shown when it's tapped: the
/// words now and the ones before, or why they can't be put back, with the
/// passage's two answers. As the writing's own page shows them.
struct WritingMarkSheet: View {
    let change: LampWritingReview.Change?
    /// Shown as written, not read as Markdown: a change in plain text or in
    /// a code block.
    var verbatim = false
    let canRestore: Bool
    let onReviewed: () -> Void
    let onRestore: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let change {
                        section("Now", change.now, marked: true)
                        if let before = change.before {
                            if before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                section("Original", nil, marked: false)
                            } else {
                                section("Original", before, marked: false)
                            }
                        } else if change.reason != nil {
                            Text("Can’t be put back: you’ve edited this since")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Lamp didn’t keep what this change replaced.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    VStack(spacing: 10) {
                        if canRestore, change?.before != nil {
                            Button(action: onRestore) {
                                Text("Restore Original Wording").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(uiColor: WritingDocumentText.markEdge))
                        }
                        Button(action: onReviewed) {
                            Text("Mark as Reviewed").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.primary)
                    }
                    .controlSize(.large)
                    .padding(.top, 6)
                }
                .padding(20)
            }
            .navigationTitle("Assistant’s Change")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ label: String, _ text: String?, marked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let text {
                let shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(verbatim ? AttributedString(shown) : WritingDocumentText.cell(shown))
                    .font(.system(.body, design: .serif))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(marked ? Color(uiColor: WritingDocumentText.markTint) : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Nothing: the assistant added these words")
                    .font(.system(.body, design: .serif).italic())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A plain-text file's text as it reads, and its review marks drawn in it.
/// Markdown files are the editor's (`WritingDocumentPage`).
enum WritingDocumentText {
    static func isMarkdown(_ name: String) -> Bool {
        ["md", "markdown"].contains((name as NSString).pathExtension.lowercased())
    }

    /// Plain text as it was typed, in the writing's serif.
    static func plain(_ text: String, fontSize: CGFloat) -> NSAttributedString {
        var attributes = NoteMarkdown.baseAttributes(fontSize: fontSize, serif: true)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = fontSize * 0.35
        attributes[.paragraphStyle] = style
        return NSAttributedString(string: text, attributes: attributes)
    }

    // MARK: Review marks

    /// The markers, and each passage's place written after its own, as
    /// core writes them (`LampWritingReviewMarkdown`).
    static func isMarker(_ character: Character) -> Bool { LampWritingReviewMarkdown.isMarker(character) }
    static func unmarked(_ text: String) -> String { LampWritingReviewMarkdown.unmarked(text) }
    static func markers(in text: String) -> String { LampWritingReviewMarkdown.markers(in: text) }

    /// The place written after the marker at `index` in `characters`, and
    /// where it ends; nil where none is written.
    private static func place(after index: Int, in characters: [Character]) -> (place: Int, end: Int)? {
        var at = index + 1
        var value = 0
        var digits = 0
        while at < characters.count, let digit = LampWritingReviewMarkdown.placeDigit(characters[at]) {
            value = value * 10 + digit
            digits += 1
            at += 1
        }
        guard digits > 0, at < characters.count, characters[at] == LampWritingReviewMarkdown.placeEnd else { return nil }
        return (value, at)
    }

    /// A mark's tint, as the editor page draws it, and its edge's colour.
    static let markTint = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.75, blue: 0.27, alpha: 0.24)
            : UIColor(red: 0.91, green: 0.69, blue: 0.17, alpha: 0.26)
    }
    static let markEdge = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.75, blue: 0.27, alpha: 0.9)
            : UIColor(red: 0.70, green: 0.47, blue: 0.0, alpha: 0.85)
    }
    /// Drawn where words were taken out and nothing put in their place.
    static let pointGlyph = "\u{2038}"

    /// A link's address without review markers in it, raw or percent-encoded
    /// (the private-use run `U+E000`–`U+E01A`, `%EE%80%80`–`%EE%80%9A`).
    static func cleanedLink(_ url: URL) -> URL? {
        let address = url.absoluteString
        let cleaned = unmarked(address)
            .replacing(#/%EE%80%(?:8[0-9A-Fa-f]|9[0-9Aa])/#, with: "")
        return cleaned == address ? url : URL(string: cleaned)
    }

    /// A drawn passage's link to itself, by its place among the passages.
    static func markLink(_ index: Int) -> URL { URL(string: "lampmark:\(index)")! }

    static func markIndex(_ url: URL) -> Int? {
        guard url.scheme == "lampmark", let index = Int(url.absoluteString.dropFirst("lampmark:".count)),
              index >= 0 else { return nil }
        return index
    }

    /// `text` with its review markers drawn and taken out: each passage
    /// tinted and a link to itself, each point a caret in the mark's colour.
    /// `first` is the place of the first passage it opens; `open` one opened
    /// before it, still running. Returns where the next stretch takes up.
    static func drawingMarks(
        _ text: NSAttributedString, first: Int, open: Int?
    ) -> (text: NSAttributedString, next: Int, open: Int?) {
        let source = text.string as NSString
        var index = first
        var current = open
        var start: Int? = open == nil ? nil : 0
        var spans: [(range: NSRange, index: Int)] = []
        var points: [(at: Int, index: Int)] = []
        var markers: [Int] = []
        var position = 0
        while position < source.length {
            let unit = source.character(at: position)
            // Where the marker stands once the markers before it are out.
            let at = position - markers.count
            switch unit {
            case 0xE000, 0xE002:
                markers.append(position)
                // Its place, where written after it, read and taken out too.
                var found = index
                var next = position + 1
                var value = 0
                while next < source.length, (0xE010...0xE019).contains(source.character(at: next)) {
                    value = value * 10 + Int(source.character(at: next) - 0xE010)
                    next += 1
                }
                if next > position + 1, next < source.length, source.character(at: next) == 0xE01A {
                    markers.append(contentsOf: (position + 1)...next)
                    found = value
                    position = next
                }
                index = found + 1
                if unit == 0xE000 {
                    start = at
                    current = found
                } else {
                    points.append((at, found))
                }
            case 0xE001:
                markers.append(position)
                if let start, let current { spans.append((NSRange(location: start, length: at - start), current)) }
                start = nil
                current = nil
            case 0xE010...0xE01A:
                // A place whose marker Markdown dropped: taken out too.
                markers.append(position)
            default:
                break
            }
            position += 1
        }
        if let start, let current {
            spans.append((NSRange(location: start, length: source.length - markers.count - start), current))
        }
        let out = NSMutableAttributedString(attributedString: text)
        for position in markers.reversed() { out.deleteCharacters(in: NSRange(location: position, length: 1)) }
        // A link Markdown made of marked text (a bare address) goes where
        // its text says, not to an address with the markers in.
        out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            guard let url = value as? URL, let cleaned = cleanedLink(url), cleaned != url else { return }
            out.addAttribute(.link, value: cleaned, range: range)
        }
        for span in spans {
            // A passage Markdown left nothing of (its asterisks, say): a point.
            guard span.range.length > 0 else {
                points.append((span.range.location, span.index))
                continue
            }
            out.addAttributes([.backgroundColor: markTint, .link: markLink(span.index)], range: span.range)
        }
        points.sort { $0.at < $1.at }
        for point in points.reversed() {
            var attributes: [NSAttributedString.Key: Any] = out.length == 0 ? [:]
                : out.attributes(at: min(point.at, out.length - 1), effectiveRange: nil)
            attributes[.backgroundColor] = nil
            attributes[.foregroundColor] = markEdge
            attributes[.link] = markLink(point.index)
            out.insert(NSAttributedString(string: pointGlyph, attributes: attributes), at: point.at)
        }
        return (out, index, start == nil ? nil : current)
    }

    /// Drawn prose with each web or email address written out in it made
    /// a link, as a reader expects (core's `LampBareLinks`). Only for
    /// drawing: the editor reads a bare address as words, and so does
    /// everything that decides what the file says. What the reader drew
    /// that isn't plain words (a link the writer made, a review mark or
    /// caret, a footnote's number, a picture, code) is spoken for, and an
    /// address against any of it is left as words.
    static func linkingAddresses(_ text: NSAttributedString) -> NSAttributedString {
        var taken: [NSRange] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            let font = attributes[.font] as? UIFont
            if attributes[.link] != nil || attributes[.attachment] != nil || attributes[.pictureCaption] != nil
                || (attributes[.baselineOffset] as? CGFloat ?? 0) != 0
                || font?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true {
                taken.append(range)
            }
        }
        let parts = LampBareLinks.links(in: text.string, excluding: taken)
        guard !parts.isEmpty else { return text }
        let out = NSMutableAttributedString(attributedString: text)
        for part in parts {
            out.addAttributes([.link: part.url, .foregroundColor: UIColor.lampLink], range: part.range)
        }
        return out
    }

    /// A table cell's inline Markdown, or the cell as written where it won't read.
    static func cell(_ text: String) -> AttributedString {
        return (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(text)
    }

    /// Whether `range` of `text` stands in code, as Markdown reads it: a
    /// fenced or indented block, or an inline code span.
    static func inCode(_ range: NSRange, of text: String) -> Bool {
        LampMarkdownModel(parsing: text).codeRanges.contains {
            // A point (a deletion) is in code only strictly inside it: one
            // at either edge stands just outside, beside the span.
            range.length == 0
                ? $0.location < range.location && range.location < NSMaxRange($0)
                : range.location >= $0.location && NSMaxRange(range) <= NSMaxRange($0)
        }
    }
}

/// Drawn text, selectable to copy from across all of it, as tall as it
/// runs: a plain-text file's, or an agent's reply. A tap on a review mark is
/// `onMark`'s, with the passage's place; any other link opens as links do.
struct WritingFileText: UIViewRepresentable {
    let text: NSAttributedString
    var onMark: ((Int) -> Void)? = nil

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        AIFeatures.shared.govern(view)
        // Each link drawn as its text is: a mark in its tint, a link in the
        // link colour the Markdown gave it.
        view.linkTextAttributes = [:]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onMark = onMark
        guard !(view.attributedText?.isEqual(to: text) ?? false) else { return }
        view.attributedText = text
        context.coordinator.size = nil
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width
        if let size = context.coordinator.size, abs(size.width - width) < 1 { return size }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let size = CGSize(width: width, height: fitted.height)
        context.coordinator.size = size
        return size
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate {
        var size: CGSize?
        var onMark: ((Int) -> Void)?

        func textView(
            _ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction
        ) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            // A link to one of the writing's documents on the Mac: drawn as
            // the Mac's chat draws it, and nothing here to open.
            if url.scheme == AgentRemotePanel.writingDocumentScheme { return nil }
            guard let index = WritingDocumentText.markIndex(url) else { return defaultAction }
            return UIAction { [weak self] _ in self?.onMark?(index) }
        }

        func textView(
            _ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            // A mark is a passage to tap, not a link to preview or copy; nor
            // is a document on the Mac.
            guard case .link(let url) = textItem.content,
                  WritingDocumentText.markIndex(url) != nil || url.scheme == AgentRemotePanel.writingDocumentScheme
            else {
                return UITextItem.MenuConfiguration(menu: defaultMenu)
            }
            return nil
        }
    }
}


private extension View {
    /// A file that couldn't go with its writing, whose editor still has the words.
    func leftBehindAlert(_ isPresented: Binding<Bool>, keep: @escaping () -> Void) -> some View {
        alert("File Not Saved", isPresented: isPresented) {
            Button("Keep Mine as a Copy", action: keep)
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("\(WritingDocumentProblem.leftBehind.localizedDescription) Your text is still here.")
        }
    }
}

private extension View {
    /// Asked before closing on words that couldn't be saved.
    func leavingUnsavedAlert(
        _ isPresented: Binding<Bool>, name: String, text: String, leave: @escaping () -> Void
    ) -> some View {
        alert("File Couldn’t Be Saved", isPresented: isPresented) {
            Button("Copy Text") {
                UIPasteboard.general.string = text
                leave()
            }
            Button("Discard", role: .destructive, action: leave)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your last changes to “\(name)” couldn’t be saved. You can still copy your text.")
        }
    }
}

extension View {
    /// Asks before a form closes over what was typed in it.
    func discardChangesAlert(_ isPresented: Binding<Bool>, leave: @escaping () -> Void) -> some View {
        alert("Discard your changes?", isPresented: isPresented) {
            Button("Discard Changes", role: .destructive, action: leave)
            Button("Keep Editing", role: .cancel) {}
        }
    }
}

/// SwiftUI drops an alert that is set just as another leaves the screen. Its
/// flag stays set, nothing shows, and nobody is asked. This raises it again.
@MainActor
final class AlertsKeptUp: ObservableObject {
    /// Every flag is seen as down for a moment, to be seen going up.
    @Published private var lowered = false
    fileprivate(set) weak var view: UIView?

    func up(_ flag: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { flag.wrappedValue && !self.lowered }, set: { if !self.lowered { flag.wrappedValue = $0 } })
    }

    /// What is over everything else in the view's own window.
    private var top: UIViewController? {
        var top = view?.window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    /// What covers the view: an alert, coming up and closing included, or a
    /// sheet. A sheet the view is itself in doesn't.
    var cover: UIViewController? {
        guard let view, let top else { return nil }
        return view.isDescendant(of: top.view) ? nil : top
    }

    /// Waits until an alert that was asked for is up, or was answered. One
    /// just answered is off the screen a moment before its flag is down.
    func settled(_ asking: () -> Bool) async {
        while view?.window != nil, cover?.isBeingDismissed ?? asking() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// For as long as an alert is asked for.
    fileprivate func watch() async {
        var missing = 0
        while (try? await Task.sleep(for: .milliseconds(100))) != nil {
            // SwiftUI itself holds an alert back while a sheet is moving.
            if let top, cover == nil, top.transitionCoordinator == nil { missing += 1 } else { missing = 0 }
            // Twice, as one just answered may not have its flag down yet.
            guard missing == 2 else { continue }
            lowered = true
            try? await Task.sleep(for: .milliseconds(50))
            lowered = false
            missing = 0
        }
    }
}

private struct AlertsView: UIViewRepresentable {
    let alerts: AlertsKeptUp

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        alerts.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

extension View {
    /// Goes on the view whose alerts are bound through `alerts.up`.
    func keepsUp(_ alerts: AlertsKeptUp, while asking: Bool) -> some View {
        background { AlertsView(alerts: alerts) }.task(id: asking) { if asking { await alerts.watch() } }
    }
}

/// What the editor sheet is opened on: a file of the writing's, or a new one.
struct WritingDocumentEditing: Identifiable {
    let id = UUID()
    let writingID: String
    /// Nil for a new file, named in the sheet.
    let file: WritingFile?
    var document: WritingDocument? { file?.document }
    var source: LampWritingDocumentText? { file?.contents.decoded }
    /// What this device had ended before the file, or its writing, was read.
    let since: Int

    init?(writingID: String, file: WritingFile?, since: Int) {
        guard file == nil || file?.contents.decoded != nil else { return nil }
        self.writingID = writingID
        self.file = file
        self.since = since
    }
}

/// One of a writing's files, written as its text: the Markdown as it's kept,
/// so nothing the Mac or its assistant wrote is rewritten by an editor.
struct WritingDocumentEditor: View {
    let editing: WritingDocumentEditing
    let current: WritingFile?
    var store: WritingStore = .shared
    let line: WritingSaveLine?
    /// Told when a file was saved, kept or deleted, so the list reads again.
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var text = ""
    @State private var problem: String?
    @State private var changedMeanwhile = false
    @State private var leftBehind = false
    @State private var confirmingDelete = false
    @State private var working = false
    /// Save was asked for, and what's here still isn't stored.
    @State private var notSaved = false
    @State private var leavingUnsaved = false
    @State private var discarding = false
    @StateObject private var alerts = AlertsKeptUp()

    private var isNew: Bool { editing.document == nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isNew {
                    TextField("File name", text: $name)
                        .disabled(working)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    Divider()
                }
                TextEditor(text: $text)
                    // What's typed while it saves would go with the sheet.
                    .disabled(working)
                    .font(.system(.body, design: isPlain ? .monospaced : .default))
                    .padding(.horizontal, 12)
                if let problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(12)
                }
            }
            .navigationTitle(isNew ? "New File" : (editing.document?.name ?? ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if !isEdited { dismiss() } else if notSaved { leavingUnsaved = true } else { discarding = true }
                    }
                    .disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(working || (isNew && WritingDocuments.newName(from: name) == nil))
                }
                if !isNew {
                    ToolbarItem(placement: .bottomBar) {
                        Button(role: .destructive) { confirmingDelete = true } label: {
                            Label("Delete File", systemImage: "trash")
                        }
                        .disabled(working)
                    }
                }
            }
            .confirmationDialog(
                "Delete \(editing.document?.name ?? "this file")?",
                isPresented: alerts.up($confirmingDelete), titleVisibility: .visible
            ) {
                Button("Delete File", role: .destructive) { Task { await delete() } }
            } message: {
                Text("It's deleted on your other devices too.")
            }
            .alert("Changed on Another Device", isPresented: alerts.up($changedMeanwhile)) {
                Button("Keep Mine as a Copy") { Task { await keepAsCopy() } }
                Button("Discard Mine", role: .destructive) { onChange(); dismiss() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("This file changed while you were editing it. Your text can be kept beside it as a copy.")
            }
            .leftBehindAlert(alerts.up($leftBehind)) { Task { await keepAsCopy() } }
            .leavingUnsavedAlert(alerts.up($leavingUnsaved), name: editing.document?.name ?? name, text: text) { dismiss() }
            .discardChangesAlert(alerts.up($discarding)) { dismiss() }
        }
        .interactiveDismissDisabled(isEdited)
        .keepsUp(alerts, while: confirmingDelete || changedMeanwhile || leftBehind || leavingUnsaved || discarding)
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
            text = ""
            changedMeanwhile = false
            leavingUnsaved = false
            discarding = false
            dismiss()
        }
        .staysForLinks(whileUnsaved: isEdited || working, isSaving: working)
        .onFirstAppear { text = editing.source?.text ?? "" }
        .onChange(of: current?.document.data) { _, _ in
            guard !isNew, let current, current.contents.decoded == nil else { return }
            if isEdited { changedMeanwhile = true } else { dismiss() }
        }
    }

    private var isPlain: Bool {
        let shown = isNew ? (WritingDocuments.newName(from: name) ?? name) : (editing.document?.name ?? "")
        return ["txt", "text"].contains((shown as NSString).pathExtension.lowercased())
    }

    private var isEdited: Bool {
        text != (editing.source?.text ?? "") || (isNew && !name.isEmpty)
    }

    private func save() async {
        let fileName: String
        if let document = editing.document {
            fileName = document.name
        } else if let typed = WritingDocuments.newName(from: name) {
            fileName = typed
        } else {
            problem = "That can't be a file's name."
            return
        }
        notSaved = true
        working = true
        defer { working = false }
        do {
            if try await WritingDocuments.save(
                text, writingID: editing.writingID, name: fileName, opened: editing.file?.contents, store: store,
                beside: line, since: editing.since
            ) != nil {
                onChange()
                dismiss()
            } else if isNew {
                problem = "There's already a file called \(fileName)."
            } else {
                changedMeanwhile = true
            }
        } catch WritingDocumentProblem.leftBehind where !isNew {
            leftBehind = true
        } catch { refused(error) }
    }

    /// A file in the store's way is a problem to say; a wipe that took this
    /// one isn't, and one unfinished leaves only the text to copy.
    private func refused(_ error: Error) {
        switch error as? PersonalWriteEnded {
        case .wiped: dismiss()
        case .unfinished: problem = "\(error.localizedDescription) Copy your text before leaving."
        case nil: problem = ModuleDatabase.notice(of: error)
        }
    }

    private func keepAsCopy() async {
        guard let document = editing.document, let source = editing.source else { return }
        working = true
        defer { working = false }
        do {
            _ = try await WritingDocuments.saveAsCopy(
                text, writingID: editing.writingID, of: document.name, source: source, store: store,
                beside: line, since: editing.since
            )
            await store.manager.scheduleLibraryPass()
            onChange()
            dismiss()
        } catch { refused(error) }
    }

    private func delete() async {
        guard let document = editing.document else { return }
        working = true
        defer { working = false }
        do {
            // A copy sync brought in while this one was open is kept.
            if let kept = try await WritingDocuments.delete(
                writingID: editing.writingID, name: document.name, seen: document.data, store: store,
                beside: line, since: editing.since
            ) {
                onChange()
                problem = "It changed on another device while open, so that version is kept as \(kept)."
                return
            }
            onChange()
            dismiss()
        } catch PersonalWriteEnded.wiped {
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}

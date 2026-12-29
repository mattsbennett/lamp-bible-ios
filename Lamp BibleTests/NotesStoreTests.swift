import GRDB
@testable import LampCore
import LampModuleKit
import Observation
import SwiftUI
import UIKit
import XCTest
import os
@testable import Lamp_Bible

final class NotesStoreTests: XCTestCase {
    private let scope = NotesScope(moduleId: "notes", book: 1, chapter: 1)

    /// What the library holds of a module, verse by verse, as core reads it.
    @concurrent private func held(
        in store: NotesStore, _ module: String = LampPersonalModule.notes.id
    ) async throws -> [LampVerseNote] {
        try await store.database.phone.library.verseNotes(moduleID: module)
    }

    /// My Notes and `modules` with the rows the old store had of them, moved
    /// into the library as the app moves them.
    @concurrent private func moved(_ modules: [String] = [], rows: [NoteEntry]) async throws -> NotesStore {
        let database = try UserModulesFixture.empty(in: self)
        for id in ["notes"] + modules {
            try database.saveModule(Module(id: id, type: .notes, name: "Study", filePath: "\(id).lamp", isEditable: true))
        }
        try database.write { db in for row in rows { try row.insert(db) } }
        try await UserModulesFixture.move([.notes], in: database)
        let manager = FixtureManager(database: database)
        await manager.initialConflictLoad?.value
        return NotesStore(database: database, manager: manager)
    }

    /// A note as the old store has it, named for its verse.
    private func row(_ words: String, verse: Int = 1, module: String = "notes", time: Int = 100) -> NoteEntry {
        NoteEntry(id: "\(module == "notes" ? "personal-notes" : module):\(scope.verseId(verse))", moduleId: module,
                  verseId: scope.verseId(verse), title: "From Mac", content: words, lastModified: time)
    }

    /// A note on each of three verses that another device changed too, in the
    /// order of the list.
    private func threeConflicts(_ store: NotesStore) async throws -> [String] {
        let library = store.database.phone.library
        var clouds: [LampVerseNote] = []
        for verse in [2, 0, 1] {
            func copy(_ text: String, time: TimeInterval) -> LampVerseNote {
                .init(id: "personal-notes:\(scope.verseId(verse))", reference: scope.verseId(verse), title: "From Mac",
                      content: "\(text)\(verse)", lastModified: Date(timeIntervalSince1970: time))
            }
            try await library.saveVerseNote(copy("local", time: 100), preserveLastModified: true)
            clouds.append(copy("cloud", time: 200))
        }
        let file = store.database.documentsURL.appendingPathComponent("notes.lamp")
        try LampPersonalNotesFile.archive(clouds, moduleID: "notes").write(to: file)
        let result = try await library.setAsideSyncConflicts(from: file)
        XCTAssertEqual(result.setAside.count, 3)
        return ["1001000", "1001001", "1001002"]
    }

    /// The library's own file, for what core has no call to break or watch.
    private func file(of store: NotesStore) throws -> DatabaseQueue {
        try DatabaseQueue(path: store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite").path)
    }

    func testDeleteNoteFollowsSectionAfterInsertion() throws {
        let chosen = NoteSection.verseRange(start: 3, end: 5, content: "Chosen")
        let prompt = NoteDeletion(scope: scope, sectionID: chosen.id, maximized: false)
        var sections = [chosen]
        XCTAssertEqual(prompt.index(in: sections, scope: scope), 0)
        sections.insert(.verse(1, content: "New"), at: 0)
        sections.remove(at: try XCTUnwrap(prompt.index(in: sections, scope: scope)))
        XCTAssertEqual(sections.map(\.content), ["New"])
    }

    func testDeleteNoteDismissesWhenSectionDisappears() {
        let prompt = NoteDeletion(scope: scope, sectionID: "v3", maximized: true)
        let other = NoteSection.verse(4, content: "Keep")
        XCTAssertEqual(prompt.index(in: [.verse(3, content: "Chosen"), other], scope: scope), 0)
        XCTAssertNil(prompt.index(in: [other], scope: scope))
        let general = NoteDeletion(scope: scope, sectionID: "general", maximized: false)
        XCTAssertNil(general.index(in: [.general(content: "")], scope: scope))
    }

    func testDeleteNoteRejectsSameSectionInAnotherChapterOrModule() {
        let prompt = NoteDeletion(scope: scope, sectionID: "v1", maximized: false)
        let sections = [NoteSection.verse(1, content: "Keep")]
        XCTAssertNil(prompt.index(in: sections, scope: NotesScope(moduleId: "notes", book: 1, chapter: 2)))
        XCTAssertNil(prompt.index(in: sections, scope: NotesScope(moduleId: "other", book: 1, chapter: 1)))
        XCTAssertNil(prompt.index(in: sections, scope: nil))
        XCTAssertNil(prompt.index(in: sections + sections, scope: scope))
    }

    func testDeleteNoteMessageNamesOnlyWhatTheNoteContains() throws {
        let json = try NoteMedia.appending(.init(id: "map", type: .image, filename: "map.jpg", mimeType: "image/jpeg"), to: nil)
        var note = NoteSection.general(content: "Plain text")
        XCTAssertNil(NoteDeletion.message(for: note))
        note.footnotes = [UserNotesFootnote(id: "1", content: .text("Compare John."))]
        XCTAssertEqual(NoteDeletion.message(for: note), "Its footnotes go with it.")
        note.mediaJson = json
        note.content = "![Map](media/map)"
        XCTAssertEqual(NoteDeletion.message(for: note), "Its footnotes and pictures go with it.")
        note.footnotes = []
        note.content = "See ![Map](media/map) here."
        XCTAssertEqual(NoteDeletion.message(for: note), "Its pictures go with it.")
        note.content = "[Link](media/map) and ![Missing](media/other)"
        XCTAssertNil(NoteDeletion.message(for: note))
    }

    func testNoteRangeLabelsAndSectionIDs() throws {
        let r = 62_004_001
        for (refs, end, label) in [
            ([r], 1, "v. 1"),
            ([r, r + 1, r + 2], 3, "vv. 1–3"),
            ([3], 3, "vv. 1–3"),
            ([r + 1_005, r + 1_000_006], 1, "v. 1"),
            ([r + 2, 2, r + 1_005, r], 3, "vv. 1–3")
        ] {
            let entry = NoteEntry(moduleId: "notes", verseId: r, content: "Text", verseRefs: refs)
            let section = try XCTUnwrap(NotesLoad.sections([entry]).first)
            XCTAssertEqual(section.verseEnd, end)
            XCTAssertEqual(section.displayTitle, label)
            XCTAssertEqual(section.id, end == 1 ? "v1" : "v1-3")
            XCTAssertEqual(NoteSection(id: section.id, content: "")?.displayTitle, label)
        }
    }

    func testNewPhoneNotesExportFullRangeWithoutLabelTitles() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await store.saveChapter([
            .general(content: "Opening"), .verseRange(start: 1, end: 3, content: "Range"),
            .verse(4, content: "Single")
        ], base: [], in: scope)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.verseReferences), [
            [scope.verseId(0)], (1...3).map(scope.verseId), [scope.verseId(4)]
        ])
        XCTAssertTrue(rows.allSatisfy { $0.title == nil })
        let file = store.database.documentsURL.appendingPathComponent("notes.md")
        try await library.exportPersonalModule(.notes, format: .markdown, to: file)
        let markdown = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(markdown.contains("#### 1:1-3\n\nRange"))
        XCTAssertFalse(markdown.contains("**Title:**"))
    }

    func testTextEditKeepsMacMetadataAndLeavesNeighboursAlone() async throws {
        let store = try await claimedNotes()
        let refs = (1...3).map(scope.verseId)
        _ = try await store.importNotes([
            .init(verseId: scope.verseId(1), title: "Beginning", content: "Mac", verseRefs: refs, lastModified: 101),
            .init(verseId: scope.verseId(4), title: "v.4", content: "Phone", verseRefs: [], lastModified: 102),
            .init(verseId: scope.verseId(5), title: "Five", content: "Other", verseRefs: [scope.verseId(5)], lastModified: 103)
        ], into: "notes", named: "Study")
        let base = try await store.chapter(scope)
        var draft = base
        draft[0].content = "Changed"
        try await store.saveChapter(draft, base: base, in: scope)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["Changed", "Phone", "Other"])
        XCTAssertEqual(rows.map(\.title), ["Beginning", "v.4", "Five"])
        XCTAssertEqual(rows.map(\.verseReferences), [refs, [], [scope.verseId(5)]])
        XCTAssertEqual(rows.dropFirst().map { Int($0.lastModified.timeIntervalSince1970) }, [102, 103])
        XCTAssertEqual(base[1].stored?.title, "v.4")
        XCTAssertEqual(base[1].stored?.references, [])
        draft[0] = draft[0].changingVerses(start: 2, end: 3)
        let saved = try await store.chapter(scope)
        try await store.saveChapter(draft, base: saved, in: scope)
        let moved = try await held(in: store)
        XCTAssertEqual(moved.first?.title, "Beginning")
        XCTAssertEqual(moved.first?.verseReferences, [scope.verseId(2), scope.verseId(3)])
    }

    func testEditingAnOldPhoneRangeStoresFullReferences() async throws {
        let store = try await claimedNotes()
        _ = try await store.importNotes([
            .init(verseId: scope.verseId(1), title: "vv.1-3", content: "Old", verseRefs: [3]),
            .init(verseId: scope.verseId(5), title: "vv.5-6", content: "Untouched", verseRefs: [6], lastModified: 102)
        ], into: "notes", named: "Study")
        let base = try await store.chapter(scope)
        var draft = base
        draft[0].content = "Edited"
        try await store.saveChapter(draft, base: base, in: scope)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.verseReferences), [(1...3).map(scope.verseId), [6]])
        XCTAssertEqual(rows.map(\.title), [nil, "vv.5-6"])
        XCTAssertEqual(rows.last?.lastModified.timeIntervalSince1970, 102)
    }

    func testWhiteSpaceInANewNoteRecordsNoDeletion() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: " \n")], base: [], in: scope)
        let ledger = try await store.database.phone.library.personalDeletionLedger()
        XCTAssertTrue(ledger.isEmpty, "\(ledger)")

        try await store.saveChapter([.verse(3, content: "Words")], base: [.verse(3, content: " \n")], in: scope)
        let saved = try await store.chapter(scope)
        XCTAssertEqual(saved.map(\.content), ["Words"])
        var draft = saved
        draft[0].content = " "
        try await store.saveChapter(draft, base: saved, in: scope)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertTrue(rows.isEmpty)
    }

    func testTextEditKeepsARangeSetElsewhereMeanwhile() async throws {
        let store = try await claimedNotes()
        let r = scope.verseId(1)
        _ = try await store.importNotes([.init(verseId: r, content: "Before", verseRefs: [r])], into: "notes", named: "Study")
        let base = try await store.chapter(scope)
        let arrived = [base[0].changingVerses(start: 1, end: 3)]
        try await store.saveChapter(arrived, base: base, in: scope)
        var draft = base
        draft[0].content = "After"
        try await store.saveChapter(draft, base: base, in: scope)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["After"])
        XCTAssertEqual(rows.first?.verseReferences, [r, r + 1, r + 2])
    }

    @MainActor func testClearingWhiteSpaceKeepsANoteThatArrivedOnTheVerse() async throws {
        let store = try await claimedNotes()
        let pane = NotesPane()
        pane.load.apply(.success(.init(sections: [], isReadOnly: false)), for: scope)
        pane.sections = [.verse(3, content: " ")]
        pane.save(in: scope, store: store)
        await pane.waitForSaves()
        try await store.saveChapter([.verse(3, content: "Arrived")], base: [], in: scope)
        pane.sections[0].content = ""
        pane.save(in: scope, store: store)
        await pane.waitForSaves()
        let rows = try await held(in: store)
        XCTAssertTrue(rows.contains { $0.content == "Arrived" })
    }

    /// A pane showing the chapter as a load leaves it.
    @MainActor private func pane(on store: NotesStore) async throws -> NotesPane {
        let pane = NotesPane()
        let chapter = try await store.readChapter(scope)
        pane.load.apply(.success(chapter), for: scope)
        pane.sections = pane.load.displaySections
        return pane
    }

    @MainActor private func save(_ pane: NotesPane, to store: NotesStore) async {
        pane.save(in: scope, store: store)
        await pane.waitForSaves()
    }

    /// A pane that has read the chapter's one note, as a panel does, and is
    /// told when to read it again.
    @MainActor private func panel(on store: NotesStore, saving debounce: Duration = .seconds(60)) async -> NotesPane {
        let pane = NotesPane()
        pane.debounce = { try await Task.sleep(for: debounce) }
        let loaded = await pane.loadNote(scope, store: store)
        XCTAssertTrue(loaded)
        return pane
    }

    /// What the panel does when told, once no note is open in it.
    @MainActor private func reread(_ pane: NotesPane, from store: NotesStore) async throws {
        let told = pane.unseenNotes
        let chapter = try await store.readChapter(scope)
        _ = pane.takeInSyncedNotes(chapter, for: scope, told: told, beforeReplacing: {})
    }

    @MainActor private func type(_ words: String, in pane: NotesPane, to store: NotesStore) {
        pane.editing(pane.sections[0], store: store).wrote(words)
    }

    /// A library with one note, on verse 1.
    @concurrent private func storeWithANote() async throws -> NotesStore {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(1, content: "Here")], base: [], in: scope)
        return store
    }

    /// The panel moved beside the passage is another, reading the chapter
    /// while the first's last words still wait to be saved.
    @MainActor func testAPanelInAnothersPlaceShowsTheWordsJustTyped() async throws {
        let store = try await storeWithANote()
        // Whichever comes first: the old one's going, or the new one's reading.
        for goesFirst in [true, false] {
            let old = await panel(on: store)
            type("Typed \(goesFirst)", in: old, to: store)
            XCTAssertTrue(old.hasUnsavedNotes)
            if goesFirst {
                old.closed(store: store)
                XCTAssertTrue(old.isSaving, "It waited to save")
            }
            let new = await panel(on: store)
            XCTAssertEqual(new.sections.map(\.content), ["Typed \(goesFirst)"])
            XCTAssertFalse(old.hasUnsavedNotes)
        }
    }

    /// The old panel's editor hands its last words back once the new one has
    /// read: they are saved at once, and it is told to read again.
    @MainActor func testLateWordsOfAPanelThatHasGoneReachTheOneInItsPlace() async throws {
        let store = try await storeWithANote()
        let old = await panel(on: store)
        let editor = old.editing(old.sections[0], store: store)
        old.closed(store: store)
        let new = await panel(on: store), told = new.unseenNotes, toldOld = old.unseenNotes
        editor.wrote("Here, late")
        await old.waitForSaves()
        XCTAssertEqual(new.unseenNotes, told + 1)
        try await reread(new, from: store)
        XCTAssertEqual(new.sections.map(\.content), ["Here, late"])
        await new.waitForSaves()
        XCTAssertEqual(old.unseenNotes, toldOld, "Reading told the other pane")

        // Its next words are typed over what it has read.
        type("Here", in: new, to: store)
        new.flushNotes(store: store)
        await new.waitForSaves()
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["Here"])
    }

    /// They come once the new one is being typed in, which can't read until
    /// its note is closed. Neither's words go, whichever is saved first.
    @MainActor func testLateWordsAndThoseTypedSinceAreBothKept() async throws {
        for lateFirst in [true, false] {
            let store = try await storeWithANote()
            let old = await panel(on: store)
            let editor = old.editing(old.sections[0], store: store)
            old.closed(store: store)
            let new = await panel(on: store)
            let typed = new.editing(new.sections[0], store: store)
            typed.wrote("Here, new")
            if lateFirst {
                editor.wrote("Here, late")
                new.flushNotes(store: store)
            } else {
                new.flushNotes(store: store)
                editor.wrote("Here, late")
            }
            await old.waitForSaves()
            await new.waitForSaves()
            XCTAssertEqual(new.sections.map(\.content), ["Here, new"], "The note changed under the caret")
            var rows = try await held(in: store)
            XCTAssertEqual(rows.map(\.content), [lateFirst ? "Here, new\n\nHere, late" : "Here, late\n\nHere, new"])

            // More words join them once, not once a save.
            for words in ["Here, newer", "Here, newest"] {
                typed.wrote(words)
                new.flushNotes(store: store)
                await new.waitForSaves()
            }
            rows = try await held(in: store)
            XCTAssertEqual(rows.map(\.content), ["Here, newest\n\nHere, late"])

            // Its note closed, it reads both. Its editor's own last words
            // come after that.
            let closing = new.editing(new.sections[0], store: store)
            try await reread(new, from: store)
            XCTAssertEqual(new.sections.map(\.content), ["Here, newest\n\nHere, late"])
            closing.wrote("Here, newest of all")
            await new.waitForSaves()
            rows = try await held(in: store)
            XCTAssertEqual(rows.map(\.content), ["Here, newest of all\n\nHere, late"])
        }
    }

    /// Two windows on one chapter, each with a draft: of one note, and of
    /// notes of their own. Saves by turns don't pile up in it.
    @MainActor func testTwoWindowsTypingInOneChapterKeepBothTheirWords() async throws {
        let store = try await storeWithANote()
        let a = await panel(on: store), b = await panel(on: store)
        a.sections.append(.verse(2, content: "A's own"))
        b.sections.append(.verse(3, content: "B's own"))
        for round in 1...3 {
            type("Here, A\(round)", in: a, to: store)
            type("Here, B\(round)", in: b, to: store)
            a.flushNotes(store: store)
            b.flushNotes(store: store)
            await a.waitForSaves()
            await b.waitForSaves()
        }
        // One closes its note, reads both and goes on in it. The other's
        // stays open, and its older words don't pile up either.
        for round in 4...6 {
            try await reread(a, from: store)
            type(a.sections[0].content + "!", in: a, to: store)
            a.flushNotes(store: store)
            await a.waitForSaves()
            type("Here, B\(round)", in: b, to: store)
            b.flushNotes(store: store)
            await b.waitForSaves()
        }
        try await reread(a, from: store)
        try await reread(b, from: store)
        for pane in [a, b] {
            XCTAssertEqual(pane.sections.map(\.content), ["Here, B6\n\nHere, A3!!!", "A's own", "B's own"])
        }
    }

    /// What one panel stored, and another read there and changed or deleted,
    /// doesn't come back with a third's words. What the other never read does.
    @MainActor func testWordsAnotherPaneHasSinceChangedAreNotJoined() async throws {
        for way in ["changed", "deleted", "unread"] {
            let store = try await storeWithANote()
            let late = await panel(on: store), first = await panel(on: store)
            var second = way == "unread" ? await panel(on: store) : nil
            type("First's", in: first, to: store)
            await save(first, to: store)
            if second == nil { second = await panel(on: store) }
            let pane = try XCTUnwrap(second)
            if way == "deleted" { pane.deleteSection(at: 0) } else { type("Second's", in: pane, to: store) }
            await save(pane, to: store)
            type("Late", in: late, to: store)
            await save(late, to: store)
            let stored = try await held(in: store).map(\.content)
            XCTAssertEqual(stored.count, 1)
            let expected = switch way {
            case "changed": ["Second's", "Late"]
            case "deleted": ["Late"]
            default: ["First's", "Second's", "Late"]
            }
            XCTAssertEqual(["First's", "Second's", "Late"].filter { stored[0].contains($0) }, expected, "\(way): \(stored)")
        }
    }

    /// The chapter's only note deleted in one pane goes from another too,
    /// unless it is being typed in there.
    @MainActor func testTheOnlyNoteDeletedInAnotherPaneGoesUnlessItIsBeingTypedIn() async throws {
        for isTyped in [false, true] {
            let store = try await storeWithANote()
            let a = await panel(on: store), b = await panel(on: store)
            if isTyped { type("Here still", in: b, to: store) }
            a.deleteSection(at: 0)
            await save(a, to: store)
            XCTAssertEqual(b.unseenNotes, 1)
            b.flushNotes(store: store)
            await b.waitForSaves()
            try await reread(b, from: store)
            XCTAssertEqual(b.sections.map(\.id), [isTyped ? "v1" : "general"])
            XCTAssertEqual(b.sections.map(\.content), [isTyped ? "Here still" : ""])
            XCTAssertFalse(b.hasEditsNotYetStored)
        }
    }

    /// A pane isn't told of another module's or another library's notes, nor
    /// kept by being known to others.
    @MainActor func testOnlyPanesOnTheSameNotesAreTold() async throws {
        let store = try await claimedNotes(), elsewhere = try await claimedNotes()
        try await store.database.phone.library.createEditableModule(kind: .notes, name: "Class", id: "class")
        let writer = await panel(on: store), stranger = await panel(on: elsewhere), other = NotesPane()
        let loaded = await other.loadNote(installedScope, store: store)
        XCTAssertTrue(loaded)
        weak var gone: NotesPane?
        do {
            let pane = await panel(on: store)
            gone = pane
        }
        XCTAssertNil(gone)
        writer.sections = [.verse(1, content: "Mine")]
        await save(writer, to: store)
        XCTAssertEqual([stranger.unseenNotes, other.unseenNotes, writer.unseenNotes], [0, 0, 0])
    }

    /// Its module deleted on another device, a note changed in two panes is
    /// kept in My Notes with the words of both.
    @MainActor func testANoteChangedInTwoPanesIsRecoveredWithTheWordsOfBoth() async throws {
        let store = try await claimedNotes(), library = store.database.phone.library
        try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
        try await library.setPersonalVerseNote(reference: scope.verseId(1), moduleID: "class", title: nil, content: "Before")
        let pane = NotesPane(), other = NotesPane()
        for pane in [pane, other] {
            let loaded = await pane.loadNote(installedScope, store: store)
            XCTAssertTrue(loaded)
        }
        other.sections[0].content = "Theirs"
        await other.save(in: installedScope, store: store).value
        pane.sections[0].content = "Mine"
        try await library.deleteEditableModule(id: "class")
        let told = other.unseenNotes
        await pane.save(in: installedScope, store: store).value
        XCTAssertNotNil(pane.recovery)
        XCTAssertEqual(other.unseenNotes, told + 1, "To read the chapter again")
        let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id).map(\.content)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(["Mine", "Theirs"].filter { kept.first?.contains($0) == true }, ["Mine", "Theirs"], "\(kept)")
    }

    /// A pass takes the module out for another device's deletion. What this one
    /// hadn't sent goes into My Notes.
    @concurrent private func deletedElsewhere(_ id: String, leaving words: [String], in store: NotesStore) async throws {
        let library = store.database.phone.library
        let side = LampSyncLibrarySide(library: library, workspace: store.database.documentsURL,
                                       readRemote: { _ in throw SyncError.notConfigured })
        _ = try await side.editableCollections(kinds: [.notes], highlightModuleID: { _ in nil })
        try await side.deleteLocally("Notes/\(id).lamp")
        let left = try await library.editableModules().filter { LampExactID.same($0.id, id) }
        XCTAssertEqual(left.count, 0)
        let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertEqual(kept.map(\.content), words)
    }

    /// Its module deleted on another device with a note changed in two panes,
    /// neither saved: the second to be kept goes under the first.
    @MainActor func testTwoPanesDraftsOfOneNoteAreBothRecovered() async throws {
        let store = try await claimedNotes(), library = store.database.phone.library
        try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
        try await library.setPersonalVerseNote(reference: scope.verseId(1), moduleID: "class", title: nil, content: "Before")
        let pane = NotesPane(), other = NotesPane()
        for (pane, words) in [(pane, "Mine"), (other, "Theirs")] {
            let loaded = await pane.loadNote(installedScope, store: store)
            XCTAssertTrue(loaded)
            pane.sections[0].content = words
        }
        try await deletedElsewhere("class", leaving: ["Before"], in: store)
        // The last two are an editor's reply, once its pane has gone on to
        // other chapters, and the other pane's after that.
        for (pane, words, expected) in [
            (pane, "Mine", "Mine"), (other, "Theirs", "Theirs\n\nMine"),
            (other, "Theirs still", "Theirs still\n\nMine"),
            (pane, "Mine, finished", "Mine, finished\n\nTheirs still"),
            (other, "Theirs at last", "Theirs at last\n\nMine, finished")
        ] {
            pane.sections[0].content = words
            await pane.save(in: installedScope, store: store).value
            let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id).map(\.content)
            XCTAssertEqual(kept, [expected])
        }
    }

    /// Words another pane had stored, put in My Notes with this one's, stay
    /// when an editor hands back its last words after its pane has gone on.
    @MainActor func testALateReplyKeepsTheOtherPanesWordsInWhatWasRecovered() async throws {
        let store = try await claimedNotes(), library = store.database.phone.library
        try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
        try await library.setPersonalVerseNote(reference: scope.verseId(1), moduleID: "class", title: nil, content: "Before")
        let pane = NotesPane(), other = NotesPane()
        for pane in [pane, other] {
            let loaded = await pane.loadNote(installedScope, store: store)
            XCTAssertTrue(loaded)
        }
        other.sections[0].content = "Theirs"
        await other.save(in: installedScope, store: store).value
        let editor = pane.editing(pane.sections[0], store: store)
        pane.sections[0].content = "Mine"
        try await deletedElsewhere("class", leaving: ["Theirs"], in: store)
        await pane.save(in: installedScope, store: store).value
        for chapter in [1, 2] {
            let went = await pane.loadNote(NotesScope(moduleId: "notes", book: 1, chapter: chapter), store: store)
            XCTAssertTrue(went)
        }
        editor.wrote("Mine, finished")
        await pane.waitForSaves()
        let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id).map(\.content)
        XCTAssertEqual(kept, ["Mine, finished\n\nTheirs"])
    }

    /// A range stored the old way, by its bare end, is still the note the
    /// draft was made from, whether or not a save has written it out since.
    @MainActor func testADraftOfAnOldRangeReplacesItselfWhenItIsRecoveredAgain() async throws {
        for savesFirst in [false, true] {
            let store = try await claimedNotes(), library = store.database.phone.library
            try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
            try await library.setPersonalVerseNote(
                reference: scope.verseId(3), moduleID: "class", title: "vv.3-5", content: "Before", verseReferences: [5]
            )
            let pane = NotesPane()
            let loaded = await pane.loadNote(installedScope, store: store)
            XCTAssertTrue(loaded)
            if savesFirst {
                pane.sections[0].content = "Saved"
                await pane.save(in: installedScope, store: store).value
            }
            try await deletedElsewhere("class", leaving: [savesFirst ? "Saved" : "Before"], in: store)
            for words in ["Draft", "Draft, and more", "Draft, finished"] {
                pane.sections[0].content = words
                await pane.save(in: installedScope, store: store).value
                let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
                XCTAssertEqual(kept.map(\.content), [words], "saved first: \(savesFirst)")
                XCTAssertEqual(kept.map(\.verseReferences), [[3, 4, 5].map(scope.verseId)], "saved first: \(savesFirst)")
            }
        }
    }

    /// Installed again and deleted again, the module leaves what it had then,
    /// whichever pane is on it.
    @MainActor func testAModuleThatCameBackIsRecoveredFromAfresh() async throws {
        for isSamePane in [true, false] {
            let store = try await claimedNotes(), library = store.database.phone.library
            let first = NotesPane(), second = isSamePane ? first : NotesPane()
            for (pane, stored, draft, left, expected) in [
                (first, "Before", "Draft", ["Before"], ["Draft"]),
                (second, "Again", "Second draft", ["Draft\n\n---\n\nAgain"], ["Draft\n\n---\n\nSecond draft"])
            ] {
                try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
                try await library.setPersonalVerseNote(
                    reference: scope.verseId(1), moduleID: "class", title: nil, content: stored
                )
                let loaded = await pane.loadNote(installedScope, store: store)
                XCTAssertTrue(loaded)
                pane.sections[0].content = draft
                try await deletedElsewhere("class", leaving: left, in: store)
                await pane.save(in: installedScope, store: store).value
                let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id).map(\.content)
                XCTAssertEqual(kept, expected, "same pane: \(isSamePane)")
            }
        }
    }

    /// The note its module left in My Notes gives way to the draft made from
    /// it, also where its title only names its verse, which a save drops.
    @MainActor func testADraftReplacesTheNoteItWasMadeFromWhateverItsTitle() async throws {
        for title in [nil, "v.1", "Heading"] {
            for savesFirst in [false, true] {
                let store = try await claimedNotes(), library = store.database.phone.library
                try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
                try await library.setPersonalVerseNote(
                    reference: scope.verseId(1), moduleID: "class", title: title, content: "Before"
                )
                let pane = NotesPane()
                let loaded = await pane.loadNote(installedScope, store: store)
                XCTAssertTrue(loaded)
                if savesFirst {
                    pane.sections[0].content = "Saved"
                    await pane.save(in: installedScope, store: store).value
                    // And one that doesn't touch it.
                    pane.sections.append(.verse(9, content: "Other"))
                    await pane.save(in: installedScope, store: store).value
                    pane.sections.removeLast()
                    await pane.save(in: installedScope, store: store).value
                }
                try await deletedElsewhere("class", leaving: [savesFirst ? "Saved" : "Before"], in: store)
                for words in ["Draft", "Draft, and more"] {
                    pane.sections[0].content = words
                    await pane.save(in: installedScope, store: store).value
                    let kept = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
                    XCTAssertEqual(kept.map(\.content), [words], "\(title ?? "none") \(savesFirst)")
                    XCTAssertEqual(kept.first?.title, title == "Heading" ? "Heading" : nil)
                }
            }
        }
    }

    /// One under way as its panel closes can fail: its words are tried again.
    @MainActor func testASaveThatFailsAsItsPanelClosesIsTriedAgain() async throws {
        let ways: [(String, isAsked: Bool, stored: String)] = [
            ("stored", false, "Kept"), ("failed", true, "Here"), ("newer words stored", false, "Kept and more"),
            ("closed twice", true, "Here"), ("shown again", true, "Here")
        ]
        for (way, isAsked, expected) in ways {
            let store = try await claimedNotes()
            try await store.saveChapter([.verse(1, content: "Here")], base: [], in: scope)
            var failing = store
            // The try under way, and how many may end.
            let state = OSAllocatedUnfairLock(initialState: (tries: 0, ended: 0))
            failing.beforeWrite = {
                let number = state.withLock { $0.tries += 1; return $0.tries }
                while state.withLock({ $0.ended }) < number { try await Task.sleep(for: .milliseconds(10)) }
                if number == 1 || isAsked || way == "newer words stored" && number == 2 { throw CocoaError(.fileWriteUnknown) }
            }
            @MainActor func reach(_ number: Int) async throws {
                let deadline = Date().addingTimeInterval(60)
                while state.withLock({ $0.tries }) < number, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(state.withLock { $0.tries }, number, way)
            }
            let pane = await panel(on: store), asked = Asked(pane), editor = pane.editing(pane.sections[0], store: failing)
            var form = (isUnsaved: false, isSaving: false)
            editor.wrote("Kept")
            pane.flushNotes(store: failing)
            XCTAssertTrue(pane.isSaving)
            pane.closed(store: failing)
            var again: Asked?
            if way.hasPrefix("closed") || way.hasPrefix("shown") { again = Asked(pane) { form = ($0, $1) } }
            if way == "closed twice" { pane.closed(store: failing) }
            try await reach(1)
            state.withLock { $0.ended = 1 }
            if way == "shown again" {
                await pane.waitForSaves()
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertTrue(pane.hasUnsavedNotes)
                XCTAssertEqual(again?.texts, [], "The words are on screen")
                XCTAssertTrue(form == (true, false), "\(form)")
                pane.closed(store: failing)
            }
            try await reach(2)
            XCTAssertEqual(asked.texts + (again?.texts ?? []), [], "A try is under way, \(way)")
            if way == "newer words stored" { editor.wrote("Kept and more") }
            state.withLock { $0.ended = 10 }
            await pane.waitForSaves()
            try await Task.sleep(for: .milliseconds(200))
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts + (again?.texts ?? []), isAsked ? ["Kept"] : [], way)
            // What is stored is published too, which counts as one more.
            XCTAssertEqual(state.withLock { $0.tries }, isAsked ? 2 : way == "stored" ? 3 : 4, way)
            XCTAssertEqual(pane.hasUnsavedNotes, isAsked, way)
            let stored = try await store.all(moduleId: "notes").map(\.content)
            XCTAssertEqual(stored, [expected], way)
        }
    }

    /// A save that fails tells no other pane. As its own closes the words are
    /// asked about, and tried again as another comes. Once wiped they come
    /// back in neither.
    @MainActor func testAFailedSaveAndAWipeTellNoOne() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(1, content: "Here")], base: [], in: scope)
        var failing = store
        failing.beforeWrite = { throw CocoaError(.fileWriteUnknown) }
        let old = await panel(on: store), window = await panel(on: store), asked = Asked(old)
        type("Kept", in: old, to: failing)
        old.closed(store: failing)
        await old.waitForSaves()
        XCTAssertEqual(asked.texts, ["Kept"])
        XCTAssertTrue(old.hasUnsavedNotes)
        XCTAssertEqual(window.unseenNotes, 0)
        let new = await panel(on: store)
        XCTAssertEqual(new.sections.map(\.content), ["Kept"])
        XCTAssertEqual(window.unseenNotes, 1)

        // Told of words before the wipe, it adds them to nothing after it.
        window.forget()
        let loaded = await window.loadNote(scope, store: store)
        XCTAssertTrue(loaded)
        type("After", in: window, to: store)
        window.flushNotes(store: store)
        await window.waitForSaves()
        let rows = try await store.all(moduleId: scope.moduleId)
        XCTAssertEqual(rows.map(\.content), ["After"])
    }

    /// Only a whole copy of the other's last words is left out, never words
    /// that hold them, nor a footnote changed since.
    func testOnlyAWholeCopyOfAPanesLastWordsIsLeftOut() {
        func note(_ content: String, _ footnotes: [String: String] = [:]) -> NoteSection {
            .verse(1, content: content, footnotes: footnotes.sorted { $0.key < $1.key }.map {
                UserNotesFootnote(id: $0.key, content: .text($0.value), type: nil)
            })
        }
        for (words, part, left) in [
            ("Last\n\nMine", "Last", "Mine"), ("Mine\n\nLast", "Last", "Mine"), ("One\n\nTwo\n\nMine", "One\n\nTwo", "Mine"),
            ("Last, and\n\nMine", "Last", nil), ("Last\nMine", "Last", nil), ("At Last\n\nMine", "Last", nil),
            ("Mine\n\nLast\n\nMore", "Last", nil), ("Last", "Last", nil), ("\n\nMine", "", nil),
        ] {
            XCTAssertEqual(note(words).without(note(part)).content, left ?? words, words)
        }
        let part = note("Last[^1]", ["1": "a"])
        let left = note("Last[^1]\n\nMine[^2]", ["1": "a", "2": "b"]).without(part)
        XCTAssertEqual(left.content, "Mine[^2]")
        XCTAssertEqual(left.footnotes?.map(\.id), ["2"])
        XCTAssertEqual(note("Last[^1]\n\nMine[^1]", ["1": "a"]).without(part).footnotes?.map(\.id), ["1"], "Still named")
        let changed = "Last[^1]\n\nMine"
        XCTAssertEqual(note(changed, ["1": "a, changed"]).without(part).content, changed)
    }

    /// Two notes made one have both their footnotes and pictures.
    @MainActor func testJoinedNotesNumberTheirFootnotesOn() {
        func note(_ content: String, _ footnotes: [String] = [], media: String? = nil) -> NoteSection {
            .verse(1, content: content, footnotes: footnotes.enumerated().map { index, words in
                UserNotesFootnote(id: String(index + 1), content: .text(words), type: nil)
            }, mediaJson: media)
        }
        let joined = note("Mine[^1]", ["a"], media: #"[{"id":"p"}]"#)
            .joined(with: note("Yours[^1] too[^2]", ["b", "c"], media: #"[{"id":"p"},{"id":"q"}]"#))
        XCTAssertEqual(joined.content, "Mine[^1]\n\nYours[^2] too[^3]")
        XCTAssertEqual(joined.footnotes?.map { "\($0.id) \($0.plainText)" }, ["1 a", "2 b", "3 c"])
        XCTAssertEqual(joined.mediaJson, #"[{"id":"p"},{"id":"q"}]"#)

        XCTAssertEqual(note("Mine, longer").joined(with: note("Mine")).content, "Mine, longer")
        XCTAssertEqual(note("Mine").joined(with: note("Mine, longer")).content, "Mine, longer")
        // The same words, with another footnote under them.
        XCTAssertEqual(note("Mine[^1]", ["a"]).joined(with: note("Mine[^1]", ["b"])).content, "Mine[^1]\n\nMine[^2]")
    }

    /// A psalm's title is verse 0, where the chapter note is stored.
    @MainActor func testANoteOnAPsalmsTitleIsTheChapterNote() async throws {
        let chapter = NoteSection.general(content: "Chapter"), verses = [NoteSection.verse(2, content: "Two"), .verse(5, content: "Five")]
        for stored in [[], [chapter], verses, [chapter] + verses] {
            let store = try await claimedNotes()
            try await store.saveChapter(stored, base: [], in: scope)
            let pane = try await pane(on: store)
            let id = pane.section(forVerse: 0)
            let index = try XCTUnwrap(pane.sections.firstIndex { $0.id == id })
            XCTAssertEqual(index, 0)
            XCTAssertEqual(pane.sections.filter { ($0.verseStart ?? 0) == 0 }.count, 1)
            pane.sections[index].content += "Title"
            await save(pane, to: store)
            let rows = try await held(in: store)
            XCTAssertEqual(rows.map(\.verseNumber), [0] + stored.compactMap(\.verseStart))
            let kept = stored.first?.isGeneral == true ? "Chapter" : ""
            XCTAssertEqual(rows.first?.content, kept + "Title")
            XCTAssertEqual(rows.dropFirst().map(\.content), stored.filter { !$0.isGeneral }.map(\.content))
        }
    }

    /// A sheet names the note it is about, and the chapter one is added to.
    /// Under it the panel can come to another chapter's notes, or another
    /// module's, with a note of the same name or in the same place.
    @MainActor func testASheetsAnswerNeverReachesAnotherChaptersNotes() async throws {
        let store = try await claimedNotes()
        let own: [NoteSection] = [.general(content: ""), .verse(5, content: "Own five"), .verse(9, content: "Own nine")]
        let others: [NoteSection] = [.general(content: ""), .verse(1, content: "Other one"), .verse(5, content: "Other five")]
        let pane = NotesPane()
        func show(_ sections: [NoteSection], in scope: NotesScope, isReadOnly: Bool = false) {
            pane.load.apply(.success(.init(sections: sections, isReadOnly: isReadOnly, since: 0)), for: scope)
            pane.sections = pane.load.displaySections
        }
        func texts() -> [String] { pane.sections.map { "\($0.id) \($0.content)" } }
        let write = try await store.database.personalWrites.entry(since: store.database.personalWrites.count)
        defer { write.end() }
        let five = NoteTarget(scope: scope, sectionID: "v5")
        let elsewhere = [NotesScope(moduleId: "notes", book: 1, chapter: 2), NotesScope(moduleId: "other", book: 1, chapter: 1)]

        for (sections, place, isReadOnly) in elsewhere.map({ (others, $0, false) }) + [(own, scope, true)] {
            show(sections, in: place, isReadOnly: isReadOnly)
            let before = texts()
            XCTAssertFalse(pane.canChange(five))
            XCTAssertFalse(pane.changeVerses(of: five, to: 7, 8, store: store, in: write))
            XCTAssertEqual(texts(), before, "\(place)")
            show(sections, in: place, isReadOnly: isReadOnly)
            XCTAssertFalse(pane.delete(five))
            XCTAssertFalse(pane.canAdd(7, 7, in: scope))
            XCTAssertNil(pane.addSection(7, 7, in: scope))
            XCTAssertEqual(texts(), before, "\(place)")
        }
        XCTAssertNil(pane.addSection(7, 7, in: nil))

        // Back in its own chapter, each does what was asked.
        show(own, in: scope)
        XCTAssertNil(pane.section(overlapping: 5, 8, besides: five), "Its own verses")
        XCTAssertEqual(pane.section(overlapping: 5, 9, besides: five)?.id, "v9")
        XCTAssertFalse(pane.changeVerses(of: five, to: 6, 9, store: store, in: write), "Onto another note")
        XCTAssertNil(pane.addSection(3, 5, in: scope), "Onto another note")
        XCTAssertEqual(texts(), ["general ", "v5 Own five", "v9 Own nine"])
        XCTAssertTrue(pane.changeVerses(of: five, to: 10, 12, store: store, in: write))
        XCTAssertFalse(pane.delete(five), "It has other verses now")
        XCTAssertEqual(pane.addSection(2, 3, in: scope), "v2-3")
        XCTAssertEqual(pane.addSection(4, 4, in: scope), "v4")
        XCTAssertEqual(texts(), ["general ", "v2-3 ", "v4 ", "v9 Own nine", "v10-12 Own five"])
        XCTAssertTrue(pane.delete(.init(scope: scope, sectionID: "v9")))
        XCTAssertEqual(texts(), ["general ", "v2-3 ", "v4 ", "v10-12 Own five"])
    }

    /// Two notes moved from one verse: the last words of the second, handed
    /// back once it has moved, are its own.
    @MainActor func testLateWordsGoToTheNoteTheyWereTypedInOfTwoMovedFromOneVerse() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: "First")], base: [], in: scope)
        let pane = try await pane(on: store)
        let write = try await store.database.personalWrites.entry(since: store.database.personalWrites.count)
        let target = NoteTarget(scope: scope, sectionID: "v3")
        XCTAssertTrue(pane.changeVerses(of: target, to: 5, 5, store: store, in: write))
        XCTAssertEqual(pane.addSection(3, 3, in: scope), "v3")
        let index = try XCTUnwrap(pane.sections.firstIndex { $0.id == "v3" })
        pane.sections[index].content = "Second"
        let editor = pane.editing(pane.sections[index], store: store)
        XCTAssertTrue(pane.changeVerses(of: target, to: 7, 7, store: store, in: write))
        write.end()
        editor.wrote("Second, and more")
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map { "\($0.verse) \($0.content)" }, ["5 First", "7 Second, and more"])
    }

    /// Two editors had one note. The one closed first hands back its words
    /// once the note has others, at other verses.
    @MainActor func testALateReplyLeavesTheNewerWordsOfANoteMovedSince() async throws {
        // Words that go on from the newer ones, or are part of them, can be
        // older all the same.
        for (late, question) in [
            ("", []), ("Newer words", []), ("First, and more", ["First, and more"]), ("New", ["New"]),
            ("Newer words, not these", ["Newer words, not these"])
        ] {
            let store = try await claimedNotes()
            try await store.saveChapter([.verse(3, content: "First")], base: [], in: scope)
            let pane = await panel(on: store), asked = Asked(pane)
            let editor = pane.editing(pane.sections[0], store: store)
            pane.sections[0].content = "Newer words"
            pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
            await save(pane, to: store)
            editor.wrote(late)
            pane.flushNotes(store: store)
            await pane.waitForSaves()
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map { "\($0.verse) \($0.content)" }, ["5 Newer words"], late)
            XCTAssertEqual(asked.texts, question, late)
        }
    }

    /// Nor do they go to the note now at the verse it was moved from.
    @MainActor func testLateWordsDoNotGoToTheNoteNowAtTheVerseTheirsWasMovedFrom() async throws {
        for typedBefore in [false, true] {
            let store = try await claimedNotes()
            try await store.saveChapter([.verse(3, content: "First")], base: [], in: scope)
            let pane = try await pane(on: store)
            let write = try await store.database.personalWrites.entry(since: store.database.personalWrites.count)
            let target = NoteTarget(scope: scope, sectionID: "v3")
            if typedBefore { pane.editing(pane.sections[0], store: store).wrote("First, and") }
            // The view gives the editor the note as it now is.
            let editor = pane.editing(pane.sections[0], store: store)
            XCTAssertTrue(pane.changeVerses(of: target, to: 5, 5, store: store, in: write))
            write.end()
            XCTAssertEqual(pane.addSection(3, 3, in: scope), "v3")
            pane.sections[try XCTUnwrap(pane.sections.firstIndex { $0.id == "v3" })].content = "Second"
            editor.wrote("First, and more")
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map { "\($0.verse) \($0.content)" }, ["3 Second", "5 First, and more"])
        }
    }

    /// Nor, once their own note is deleted, to one put where it was.
    @MainActor func testLateWordsOfADeletedNoteGoNowhere() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: "First")], base: [], in: scope)
        let pane = try await pane(on: store)
        let write = try await store.database.personalWrites.entry(since: store.database.personalWrites.count)
        let editor = pane.editing(pane.sections[0], store: store)
        XCTAssertTrue(pane.changeVerses(of: .init(scope: scope, sectionID: "v3"), to: 5, 5, store: store, in: write))
        write.end()
        XCTAssertTrue(pane.delete(.init(scope: scope, sectionID: "v5")))
        XCTAssertEqual(pane.addSection(3, 3, in: scope), "v3")
        pane.sections[try XCTUnwrap(pane.sections.firstIndex { $0.id == "v3" })].content = "Second"
        editor.wrote("First, and more")
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map { "\($0.verse) \($0.content)" }, ["3 Second"])
    }

    @MainActor func testANoteOnAVerseIsItsOwnOrOneAddedInOrder() {
        let pane = NotesPane()
        pane.sections = [.general(content: ""), .verseRange(start: 2, end: 4, content: "Range"), .verse(9, content: "Nine")]
        XCTAssertEqual(pane.section(forVerse: 3), "v2-4")
        XCTAssertEqual(pane.section(forVerse: 9), "v9")
        XCTAssertEqual(pane.section(forVerse: 1), "v1")
        XCTAssertEqual(pane.section(forVerse: 12), "v12")
        XCTAssertEqual(pane.sections.map(\.id), ["general", "v1", "v2-4", "v9", "v12"])
    }

    /// Two sections at one verse, in either order: a blank one never takes
    /// the place of the one with words.
    func testABlankSectionNeverHidesOneWithWordsAtItsVerse() async throws {
        for blankFirst in [true, false] {
            let store = try await claimedNotes()
            let sections = [NoteSection.general(content: ""), .verse(0, content: "Title")]
            try await store.saveChapter(blankFirst ? sections : sections.reversed(), base: [.general(content: "")], in: scope)
            let rows = try await held(in: store)
            XCTAssertEqual(rows.map(\.content), ["Title"], "blank first: \(blankFirst)")
        }
    }

    private func titledNotes(_ titles: [Int: String]) async throws -> NotesStore {
        let store = try await claimedNotes()
        for (verse, title) in titles {
            try await store.database.phone.library.setPersonalVerseNote(
                reference: scope.verseId(verse), title: title, content: ""
            )
        }
        return store
    }

    private func deleted(in store: NotesStore) async throws -> [String] {
        try await store.database.phone.library.personalDeletionLedger()
            .entries(of: .note).filter { $0.value.deletedAt != nil }.map(\.key).sorted()
    }

    @MainActor func testDeletingANoteWithOnlyATitleRemovesAndRecordsIt() async throws {
        let store = try await titledNotes([3: "Title", 5: "Another"])
        let pane = try await pane(on: store)
        XCTAssertEqual(pane.sections.map(\.id), ["v3", "v5"])
        pane.sections.remove(at: 0)
        await save(pane, to: store)
        let left = try await store.all(moduleId: "notes")
        XCTAssertEqual(left.map(\.title), ["Another"])
        let recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, ["personal-notes:1001003"])
    }

    @MainActor func testDeletingATitledNoteForANewOneOnItsVerseRemovesIt() async throws {
        for words in ["", "Typed"] {
            let store = try await titledNotes([3: "Title"])
            let pane = try await pane(on: store)
            pane.sections = [.verse(3, content: words)]
            await save(pane, to: store)
            let left = try await store.all(moduleId: "notes")
            XCTAssertEqual(left.map(\.content), words.isEmpty ? [] : [words])
            XCTAssertTrue(left.allSatisfy { $0.title == nil }, "\(left.map(\.title))")
        }
    }

    @MainActor func testShowingANoteWithOnlyATitleNeverDeletesIt() async throws {
        let store = try await titledNotes([0: "Chapter", 3: "Title"])
        let pane = try await pane(on: store)
        await save(pane, to: store)
        // Typed in and cleared, before and after a save, with a neighbour added.
        pane.sections[1].content = " "
        await save(pane, to: store)
        pane.sections[1].content = ""
        pane.sections.append(.verse(9, content: "New"))
        await save(pane, to: store)
        // Its verses changed: the row stays where it was.
        pane.sections[1] = pane.sections[1].changingVerses(start: 4, end: 6)
        await save(pane, to: store)
        await save(pane, to: store)
        let kept = try await store.all(moduleId: "notes")
        XCTAssertEqual(kept.map(\.title), ["Chapter", "Title", nil])
        let recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, [])

        // Deleted under its new verses, it goes from its old one.
        pane.sections.remove(at: 1)
        await save(pane, to: store)
        let left = try await store.all(moduleId: "notes")
        XCTAssertEqual(left.map(\.title), ["Chapter", nil])
    }

    @MainActor func testRemovingABlankSectionKeepsATitledNoteThatArrivedThere() async throws {
        for late in [false, true] {
            let store = try await claimedNotes()
            try await store.saveChapter([.verse(3, content: "Words")], base: [], in: scope)
            let pane = try await pane(on: store)
            // Its words cleared, the note is deleted and the section only a
            // place to type, though it was loaded from a stored note.
            if late {
                pane.save(in: scope, store: store, lateEdit: (pane.sections[0], ""), heldSource: pane.load.source)
                await pane.waitForSaves()
                pane.sections[0].content = ""
            } else {
                pane.sections[0].content = ""
                await save(pane, to: store)
            }
            await save(pane, to: store)
            let gone = try await store.all(moduleId: "notes")
            XCTAssertTrue(gone.isEmpty)
            try await store.database.phone.library.setPersonalVerseNote(
                reference: scope.verseId(3), title: "Arrived", content: ""
            )
            pane.sections.removeAll()
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.title), ["Arrived"], "late: \(late)")
        }
    }

    @MainActor func testDeletingATitledNoteKeepsAnotherTitleThatArrivedThere() async throws {
        for arrived in ["Another", "Cafe\u{301}"] {
            let store = try await titledNotes([3: "Caf\u{e9}"])
            let pane = try await pane(on: store)
            try await store.database.phone.library.setPersonalVerseNote(
                reference: scope.verseId(3), title: arrived, content: ""
            )
            pane.sections.removeAll()
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.count, 1)
            XCTAssertTrue(LampExactID.same(rows.first?.title, arrived))
            let recorded = try await deleted(in: store)
            XCTAssertEqual(recorded, [])
        }
    }

    @MainActor func testALateSpaceDoesNotTakeInANoteThePaneNeverShowed() async throws {
        // The section was a cleared note's, or a new one never saved.
        for cleared in [true, false] {
            let store = try await claimedNotes()
            if cleared { try await store.saveChapter([.verse(3, content: "Words")], base: [], in: scope) }
            let pane = try await pane(on: store)
            if cleared {
                pane.sections[0].content = ""
                await save(pane, to: store)
            } else {
                pane.sections = [.verse(3, content: "")]
            }
            let held = pane.sections[0]
            func arrive() async throws {
                try await store.database.phone.library.setPersonalVerseNote(
                    reference: scope.verseId(3), title: "Arrived", content: ""
                )
            }
            if cleared { try await arrive() }
            pane.sections.removeAll()
            pane.noteEditorWrote(" ", section: held, in: scope, load: pane.load.number, source: pane.load.source, store: store)
            await pane.waitForSaves()
            if !cleared { try await arrive() }
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.title), ["Arrived"], "cleared: \(cleared)")
        }
    }

    @MainActor func testALateSaveThatWroteBringsTheBaseUpToDate() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: "Words")], base: [], in: scope)
        let pane = try await pane(on: store)
        for (late, base) in [("Late", "Late"), (" ", "")] {
            pane.save(in: scope, store: store, lateEdit: (pane.sections[0], late), heldSource: pane.load.source)
            await pane.waitForSaves()
            pane.sections[0].content = late
            XCTAssertEqual(pane.load.savedSections.map(\.content), [base])
            XCTAssertEqual(pane.load.savedSections[0].stored == nil, base.isEmpty)
        }
    }

    @MainActor func testANoteInAnothersPlaceHasItsOwnTitle() async throws {
        for (typed, movedIn) in [(true, false), (false, true)] {
            let store = try await claimedNotes()
            let library = store.database.phone.library
            try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "Deleted", content: "Old")
            try await library.setPersonalVerseNote(reference: scope.verseId(5), title: "Moved", content: "Five")
            let pane = try await pane(on: store)
            if typed { pane.sections[0] = .verse(3, content: "New") }
            if movedIn { pane.sections = [pane.sections[1].changingVerses(start: 3, end: 3)] }
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.content), typed ? ["New", "Five"] : ["Five"])
            XCTAssertEqual(rows.map(\.title), typed ? [nil, "Moved"] : ["Moved"])

            // A title given it elsewhere since stays through later edits.
            try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "Given", content: rows[0].content)
            pane.sections[0].content += " more"
            await save(pane, to: store)
            let edited = try await store.all(moduleId: "notes")
            XCTAssertEqual(edited.first?.title, "Given")
            XCTAssertEqual(edited.first?.content, rows[0].content + " more")
        }
    }

    @MainActor func testATitleThatArrivedStaysOnANoteTypedOverADeletedOne() async throws {
        for (title, words) in [("Arrived", ""), ("Title", "Arrived")] {
            let store = try await titledNotes([3: "Title"])
            let pane = try await pane(on: store)
            try await store.database.phone.library.setPersonalVerseNote(
                reference: scope.verseId(3), title: title, content: words
            )
            pane.sections = [.verse(3, content: "Typed")]
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.title), [title])
            XCTAssertEqual(rows.map(\.content), ["Typed"])
        }
    }

    @MainActor func testDeletingATitledNoteKeepsWordsThatArrivedInIt() async throws {
        let store = try await titledNotes([3: "Title"])
        let pane = try await pane(on: store)
        try await store.database.phone.library.setPersonalVerseNote(
            reference: scope.verseId(3), title: "Title", content: "Arrived"
        )
        pane.sections.removeAll()
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.content), ["Arrived"])
    }

    @MainActor func testLateTextLeavesNotesThatJustArrivedInPlace() async throws {
        let store = try await claimedNotes()
        _ = try await store.importNotes([
            .init(verseId: scope.verseId(1), content: "Mine", verseRefs: [scope.verseId(1)])
        ], into: "notes", named: "Study")
        let pane = NotesPane()
        let shown = try await store.readChapter(scope)
        pane.load.apply(.success(shown), for: scope)
        pane.sections = pane.load.displaySections
        let held = try XCTUnwrap(pane.sections.first)
        // Another device's note reaches the store while the pane is busy.
        try await store.saveChapter([.verse(9, content: "Arrived")], base: [], in: scope)
        pane.sections.removeAll()
        pane.noteEditorWrote("Mine, last key", section: held, in: scope, load: pane.load.number, source: pane.load.source, store: store)
        await pane.waitForSaves()
        pane.scheduleSave(store: store)
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.content), ["Arrived"])
    }

    /// Reads the chapter again, as the view does when the pane asks.
    @MainActor private func refresh(_ pane: NotesPane, from store: NotesStore) async throws {
        XCTAssertFalse(pane.hasEditsNotYetStored)
        let chapter = try await store.readChapter(scope)
        XCTAssertTrue(pane.takeInSyncedNotes(chapter, for: scope, beforeReplacing: {}))
    }

    @MainActor func testANoteChangedElsewhereStaysUntilThePaneHasShownIt() async throws {
        let (json, _) = try picture(try await claimedNotes())
        let takeOut: [(String, (NotesPane) -> Void)] = [
            ("removed", { $0.sections.removeAll() }),
            ("cleared", { $0.sections[0].content = "" }),
            ("a space", { $0.sections[0].content = " " }),
            ("moved", { $0.sections[0] = $0.sections[0].changingVerses(start: 5, end: 5) })
        ]
        for (words, footnotes) in [("Changed", []), ("Words", [LampVerseFootnote(id: "1", content: "Added")])] {
            for (name, act) in takeOut {
                let store = try await claimedNotes()
                let library = store.database.phone.library
                try await library.setPersonalVerseNote(
                    reference: scope.verseId(3), title: "Title", content: "Words", mediaJSON: json
                )
                let pane = try await pane(on: store)
                try await library.setPersonalVerseNote(
                    reference: scope.verseId(3), title: "Title", content: words, footnotes: footnotes
                )
                act(pane)
                await save(pane, to: store)
                let left = try await library.verseNotes(reference: scope.verseId(3))
                XCTAssertEqual(left.map(\.content), [words], name)
                XCTAssertEqual(left.first?.footnotes, footnotes, name)
                var recorded = try await deleted(in: store)
                XCTAssertEqual(recorded, [], name)
                XCTAssertEqual(pane.unseenNotes, 1, name)

                try await refresh(pane, from: store)
                XCTAssertEqual(pane.sections.first?.content, words, name)
                pane.sections.removeAll { $0.verseStart == 3 }
                await save(pane, to: store)
                recorded = try await deleted(in: store)
                XCTAssertEqual(recorded, ["personal-notes:1001003"], name)
                XCTAssertEqual(pane.unseenNotes, 1, name)
            }
        }
    }

    @MainActor func testDeletingANoteWorksTheFirstTimeHoweverItWasStored() async throws {
        let verse = scope.verseId(3)
        func note(_ title: String? = nil, _ content: String = "Words", refs: [Int]? = nil) -> NotesStore.Imported {
            .init(verseId: verse, title: title, content: content, verseRefs: refs, lastModified: 101)
        }
        let edit: (NotesPane) -> Void = { $0.sections[0].content += " more" }
        let cases: [(String, NotesStore.Imported?, ((NotesPane) -> Void)?)] = [
            ("typed", nil, { $0.sections = [.verse(3, content: "Typed ")] }),
            ("titled", note("Title"), edit),
            ("moved", note("Title"), { $0.sections[0] = $0.sections[0].changingVerses(start: 5, end: 6) }),
            ("label", note("v.3"), nil),
            ("label edited", note("v.3"), edit),
            ("blank title", note(" "), nil),
            ("blank title edited", note(" "), edit),
            ("footnotes", note(), {
                $0.sections[0].footnotes = [.init(id: "1", content: .text("Aside \n")), .init(id: "2", content: .text(" "))]
            }),
            ("bare range end", note(refs: [5]), edit),
            ("no references", note(refs: []), edit),
            ("foreign", note(nil, "\n * Cafe\u{301}\r\n\t* __Star__  \n\n"), nil),
            ("foreign edited", note(nil, "\n * Cafe\u{301}\r\n\t* __Star__  \n\n"), edit)
        ]
        let (json, _) = try picture(try await claimedNotes())
        for (name, stored, change) in cases {
            let store = try await claimedNotes()
            if let stored { _ = try await store.importNotes([stored], into: "notes", named: "Study") }
            let pane = try await pane(on: store)
            if let stored {
                // Its pictures came in after the pane read it.
                try await store.database.phone.library.saveVerseNote(.init(
                    id: "personal-notes:\(verse)", moduleID: LampPersonalModule.notes.id, reference: verse,
                    title: stored.title, content: stored.content, verseReferences: stored.verseRefs ?? [], mediaJSON: json,
                    lastModified: Date(timeIntervalSince1970: 102)
                ))
            }
            if let change {
                change(pane)
                await save(pane, to: store)
            }
            let before = try await store.all(moduleId: "notes")
            XCTAssertEqual(before.count, 1, name)
            pane.sections.removeAll()
            await save(pane, to: store)
            let left = try await store.all(moduleId: "notes")
            XCTAssertTrue(left.isEmpty, name)
            XCTAssertEqual(pane.unseenNotes, 0, name)
        }
    }

    @MainActor func testATitledNoteWithAWhiteSpaceBodyIsShownAndDeletedAsOne() async throws {
        for (another, spaces) in [(false, false), (false, true), (true, false)] {
            let store = try await claimedNotes()
            func keep(_ title: String) async throws {
                try await store.database.phone.library.setPersonalVerseNote(
                    reference: scope.verseId(3), title: title, content: "\n"
                )
            }
            try await keep("Title")
            let pane = try await pane(on: store)
            if another { try await keep("Another") }
            if spaces {
                for text in [" ", "", "  "] {
                    pane.sections[0].content = text
                    await save(pane, to: store)
                }
                let kept = try await store.all(moduleId: "notes")
                XCTAssertEqual(kept.map(\.title), ["Title"])
            }
            pane.sections.removeAll()
            await save(pane, to: store)
            let left = try await store.all(moduleId: "notes")
            XCTAssertEqual(left.map(\.title), another ? ["Another"] : [])
            let recorded = try await deleted(in: store)
            XCTAssertEqual(recorded, another ? [] : ["personal-notes:1001003"])
        }
    }

    @MainActor func testTypingInAMovedNoteWithOnlyATitleTakesItFromItsOldVerse() async throws {
        for savedBetween in [false, true] {
            let store = try await titledNotes([3: "Title"])
            let pane = try await pane(on: store)
            pane.sections[0] = pane.sections[0].changingVerses(start: 4, end: 4)
            if savedBetween { await save(pane, to: store) }
            pane.sections[0].content = "Typed"
            await save(pane, to: store)
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.verse), [4])
            XCTAssertEqual(rows.map(\.title), ["Title"])
            let recorded = try await deleted(in: store)
            XCTAssertEqual(recorded, ["personal-notes:1001003"])
        }
    }

    /// The title is still in its old row, though the move was saved.
    @MainActor func testTypingInAMovedNoteWithOnlyATitleLeavesOneThatArrivedThere() async throws {
        let store = try await titledNotes([3: "Title"]), library = store.database.phone.library
        let pane = await panel(on: store), asked = Asked(pane)
        pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
        await save(pane, to: store)
        try await library.setPersonalVerseNote(reference: scope.verseId(5), content: "Arrived")
        pane.sections[0].content = "Typed"
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map { "\($0.verse) \($0.title ?? "") \($0.content)" }, ["3 Title ", "5  Arrived"])
        XCTAssertEqual(asked.texts, ["Typed"])
    }

    @MainActor func testANoteTypedWhereATitledOneWasMovedFromCanBeDeleted() async throws {
        let store = try await titledNotes([3: "Title"])
        let pane = try await pane(on: store)
        pane.sections = [pane.sections[0].changingVerses(start: 2, end: 2), .verse(3, content: "Typed")]
        await save(pane, to: store)
        pane.sections.remove(at: 1)
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertTrue(rows.isEmpty)
    }

    @MainActor func testMovingANoteRenamedElsewhereLeavesTheRenamedOne() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "A", content: "Words")
        let pane = try await pane(on: store)
        try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "B", content: "Words")
        pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.verse), [3, 5])
        XCTAssertEqual(rows.map(\.title), ["B", "A"])
        XCTAssertEqual(pane.unseenNotes, 1)
    }

    @MainActor func testALateEditDeletesOnlyWhatItsEditorShowed() async throws {
        // A space in a blank section, and a note cleared, each where other
        // words have come in since; then a note cleared after it was moved.
        for (shown, late, arrived) in [("", " ", "Arrived"), ("Words", "", "Arrived"), ("Words", "", nil)] {
            let store = try await claimedNotes()
            func keep(_ words: String) async throws {
                try await store.saveChapter([.verse(3, content: words)], base: [], in: scope)
            }
            if !shown.isEmpty { try await keep(shown) }
            let pane = try await pane(on: store)
            if shown.isEmpty { pane.sections = [.verse(3, content: "")] }
            if let arrived {
                try await keep(arrived)
            } else {
                pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
                await save(pane, to: store)
            }
            pane.save(in: scope, store: store, lateEdit: (pane.sections[0], late), heldSource: pane.load.source)
            await pane.waitForSaves()
            let rows = try await held(in: store)
            XCTAssertEqual(rows.map(\.content), arrived.map { [$0] } ?? [], shown)
            XCTAssertEqual(pane.unseenNotes, arrived == nil ? 0 : 1)
        }
    }

    @MainActor func testALateEditOfANoteNoLongerInTheBaseLeavesItAlone() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: "Words")], base: [], in: scope)
        let pane = try await pane(on: store)
        let held = pane.sections[0]
        pane.sections.removeAll()
        await save(pane, to: store)
        XCTAssertEqual(pane.unseenNotes, 0)
        pane.noteEditorWrote("Words, last key", section: held, in: scope, load: pane.load.number, source: pane.load.source, store: store)
        await pane.waitForSaves()
        XCTAssertTrue(pane.load.savedSections.isEmpty)
        XCTAssertEqual(pane.unseenNotes, 1)
        try await refresh(pane, from: store)
        XCTAssertEqual(pane.sections.map(\.content), ["Words, last key"])
    }

    @MainActor func testEditingAMovedNoteLeavesOneLikeItAtItsOldVerse() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: "Amen")], base: [], in: scope)
        let pane = try await pane(on: store)
        pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
        await save(pane, to: store)
        let held = pane.sections[0]
        pane.sections.insert(.verse(3, content: "Amen"), at: 0)
        await save(pane, to: store)
        let before = try await deleted(in: store)
        await pane.save(in: scope, store: store, lateEdit: (held, "Amen!")).value
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.content), ["Amen", "Amen!"])
        let after = try await deleted(in: store)
        XCTAssertEqual(after, before)
    }

    @MainActor func testAnEditorsReplyAfterARefreshIsForTheNoteItShowed() async throws {
        // Its own words or title changed elsewhere, or only another note did.
        for (shown, words, title, reply, left) in [
            ("Words", "Changed", nil, "", "Changed"), ("Caf\u{e9}", "Cafe\u{301}", nil, "", "Cafe\u{301}"),
            ("Words", "Words", "Title", "", "Words"), ("Words", "Words", nil, "Words!", "Words!")
        ] {
            let store = try await claimedNotes()
            try await store.saveChapter([.verse(3, content: shown)], base: [], in: scope)
            let pane = try await pane(on: store)
            let held = pane.sections[0]
            let load = pane.load.number
            for (verse, title, content) in [(3, title, words), (9, nil, "Arrived")] {
                try await store.database.phone.library.setPersonalVerseNote(
                    reference: scope.verseId(verse), title: title, content: content
                )
            }
            try await refresh(pane, from: store)
            pane.noteEditorWrote(reply, section: held, in: scope, load: load, source: pane.load.source, store: store)
            pane.flushNotes(store: store)
            await pane.waitForSaves()
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.content), [left, "Arrived"])
            XCTAssertEqual(pane.sections.map(\.content), [left, "Arrived"])
            XCTAssertFalse(pane.hasEditsNotYetStored)
        }
    }

    @MainActor func testAReplyAfterALoadThatChangedNothingIsAnOrdinaryEdit() async throws {
        let edits: [(String, (NotesPane) -> Void)] = [
            ("typed", { $0.sections = [.verse(3, content: "Typed")] }),
            ("moved", { $0.sections[0] = $0.sections[0].changingVerses(start: 5, end: 6) }),
            ("label edited", { $0.sections[0].content = "Edited" }),
            ("untouched", { _ in })
        ]
        for (name, edit) in edits {
            let store = try await claimedNotes()
            if name != "typed" {
                try await store.database.phone.library.setPersonalVerseNote(
                    reference: scope.verseId(3), title: "v.3", content: "Words"
                )
            }
            let pane = NotesPane()
            _ = await pane.loadNote(scope, store: store)
            edit(pane)
            await save(pane, to: store)
            let held = try XCTUnwrap(pane.sections.first)
            let (load, source) = (pane.load.number, pane.load.source)
            _ = await pane.loadNote(scope, store: store)
            pane.noteEditorWrote("Last key", section: held, in: scope, load: load, source: source, store: store)
            XCTAssertEqual(pane.sections.map(\.content), ["Last key"], name)
            XCTAssertTrue(pane.hasUnsavedNotes, name)
            pane.flushNotes(store: store)
            await pane.waitForSaves()
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.content), ["Last key"], name)
        }
    }

    @MainActor func testMovingANoteOntoOneThatArrivedLeavesBoth() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "A", content: "Words")
        let pane = try await pane(on: store)
        try await library.setPersonalVerseNote(reference: scope.verseId(5), content: "Arrived")
        let before = try await library.verseNotes()
        pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
        await save(pane, to: store)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows, before)
        let recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, [])
        XCTAssertEqual(pane.unseenNotes, 1)
        // Deleted before the pane has read it, what it shows isn't there.
        pane.sections.removeAll()
        await save(pane, to: store)
        let kept = try await library.verseNotes()
        XCTAssertEqual(kept, before)
        try await refresh(pane, from: store)
        XCTAssertEqual(pane.sections.map(\.content), ["Words", "Arrived"])
    }

    /// A move onto a note that arrived changes neither, and words the store
    /// then has nowhere are asked about.
    @MainActor func testANoteMovedOntoAnArrivalLosesNoWords() async throws {
        let moves: [(String, words: String, typed: String?, changed: String?, left: [String], question: [String])] = [
            ("as stored", "Words", nil, nil, ["3 Words", "5 Arrived"], []),
            ("typed since", "Words, and more", nil, nil, ["3 Words", "5 Arrived"], ["Words, and more"]),
            ("its verse taken", "Words", "New", nil, ["3 New", "5 Arrived"], ["Words"]),
            ("its row changed", "Words", nil, "Theirs", ["3 Theirs", "5 Arrived"], ["Words"]),
            ("a word it begins with", "Arr", nil, nil, ["3 Words", "5 Arrived"], ["Arr"]),
            ("said there already", "Arrived", nil, nil, ["3 Words", "5 Arrived"], [])
        ]
        for (name, words, typed, changed, left, question) in moves {
            let store = try await claimedNotes(), library = store.database.phone.library
            try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "Mine", content: "Words")
            let pane = await panel(on: store), asked = Asked(pane)
            try await library.setPersonalVerseNote(reference: scope.verseId(5), title: "Title", content: "Arrived")
            if let changed { try await library.setPersonalVerseNote(reference: scope.verseId(3), content: changed) }
            pane.sections[0].content = words
            pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
            if let typed { pane.sections.insert(.verse(3, content: typed), at: 0) }
            for _ in 0..<2 { await save(pane, to: store) }
            XCTAssertEqual(asked.texts, question, name)
            try await reread(pane, from: store)
            for discard in asked.discard { discard() }
            await pane.waitForSaves()
            let rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map { "\($0.verse) \($0.content)" }, left, name)
            XCTAssertEqual(rows.last?.title, "Title", name)
            XCTAssertEqual(pane.sections.map { "\($0.verseStart ?? 0) \($0.content)" }, left, name)
            XCTAssertFalse(pane.hasEditsNotYetStored, name)
        }
    }

    /// The note there is another pane's, which goes on with it, or has left
    /// and hands its last words back late.
    @MainActor func testANoteMovedOntoAnotherPanesNewNoteStaysWhereItWas() async throws {
        for (words, others) in [("Alpha", "Bravo"), ("No", "Noah")] {
            for isLate in [false, true] {
                let store = try await claimedNotes(), library = store.database.phone.library
                try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "Heading", content: words)
                let pane = await panel(on: store), other = await panel(on: store), asked = Asked(pane)
                other.sections.append(.verse(5, content: others))
                await save(other, to: store)
                let editor = other.editing(other.sections[1], store: store)
                pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
                if isLate {
                    let left = await other.loadNote(NotesScope(moduleId: "notes", book: 1, chapter: 2), store: store)
                    XCTAssertTrue(left)
                }
                await save(pane, to: store)
                editor.wrote("\(others), continued")
                other.flushNotes(store: store)
                await other.waitForSaves()
                let rows = try await store.all(moduleId: "notes")
                XCTAssertEqual(rows.map { "\($0.verse) \($0.title ?? "") \($0.content)" },
                               ["3 Heading \(words)", "5  \(others), continued"], "late: \(isLate)")
                XCTAssertEqual(asked.texts, [])
            }
        }
    }

    @MainActor func testAMoveOntoAnArrivalIsRefusedWhereverItsRowIs() async throws {
        let moves: [(String, Int, [Int], [Int])] = [
            ("typed here", 3, [], [5]), ("moved before", 4, [4], [5]), ("moved twice", 3, [], [4, 5])
        ]
        for (name, row, saved, unsaved) in moves {
            let store = try await claimedNotes()
            let library = store.database.phone.library
            if name != "typed here" {
                try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "A", content: "Words")
            }
            let pane = try await pane(on: store)
            if name == "typed here" { pane.sections = [.verse(3, content: "Words")] }
            for verse in saved { pane.sections[0] = pane.sections[0].changingVerses(start: verse, end: verse) }
            await save(pane, to: store)
            try await library.setPersonalVerseNote(reference: scope.verseId(5), content: "Arrived")
            let before = try await library.verseNotes()
            XCTAssertEqual(before.map(\.verseNumber), [row, 5], name)
            for verse in unsaved { pane.sections[0] = pane.sections[0].changingVerses(start: verse, end: verse) }
            await save(pane, to: store)
            let rows = try await library.verseNotes()
            XCTAssertEqual(rows, before, name)
            XCTAssertEqual(pane.unseenNotes, 1, name)
        }
    }

    @MainActor func testARefusedMoveLosesNothingWhenAnotherNoteWasDeletedOnItsWay() async throws {
        for savedOnTheWay in [true, false] {
            let store = try await claimedNotes()
            let library = store.database.phone.library
            try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words")
            if !savedOnTheWay {
                try await library.setPersonalVerseNote(reference: scope.verseId(4), content: "Other")
            }
            let pane = try await pane(on: store)
            if savedOnTheWay {
                // The verse it left has a note of its own by the next move.
                pane.sections[0] = pane.sections[0].changingVerses(start: 4, end: 4)
                await save(pane, to: store)
                pane.sections.insert(.verse(3, content: "Other"), at: 0)
                await save(pane, to: store)
                pane.sections.removeFirst()
            } else {
                pane.sections.removeLast()
                pane.sections[0] = pane.sections[0].changingVerses(start: 4, end: 4)
            }
            try await library.setPersonalVerseNote(reference: scope.verseId(5), content: "Arrived")
            let before = try await library.verseNotes()
            XCTAssertEqual(before.count, 3)
            pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
            await save(pane, to: store)
            let rows = try await library.verseNotes()
            XCTAssertEqual(rows, before, "saved on the way: \(savedOnTheWay)")
        }
    }

    @MainActor func testMovingIntoThePlaceOfAMovedNoteIsCheckedToo() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "First")
        let pane = try await pane(on: store)
        pane.sections[0] = pane.sections[0].changingVerses(start: 4, end: 4)
        await save(pane, to: store)
        pane.sections.insert(.verse(3, content: "Second"), at: 0)
        await save(pane, to: store)
        for verse in [5, 6] {
            try await library.setPersonalVerseNote(reference: scope.verseId(verse), content: "Arrived")
        }
        let before = try await library.verseNotes()
        pane.sections = [pane.sections[1].changingVerses(start: 5, end: 5),
                         pane.sections[0].changingVerses(start: 6, end: 6)]
        await save(pane, to: store)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows, before)
    }

    @MainActor func testEditingWordsKeepsAFootnoteThatArrived() async throws {
        for late in [false, true] {
            let store = try await claimedNotes()
            let library = store.database.phone.library
            try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words")
            let pane = try await pane(on: store)
            let added = [LampVerseFootnote(id: "1", content: "Added")]
            try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words", footnotes: added)
            if late {
                await pane.save(in: scope, store: store, lateEdit: (pane.sections[0], "Words!")).value
                pane.sections[0].content = "Words!"
            } else {
                pane.sections[0].content = "Words!"
                await save(pane, to: store)
            }
            let edited = try await library.verseNotes()
            XCTAssertEqual(edited.map(\.content), ["Words!"])
            XCTAssertEqual(edited.first?.footnotes, added, "late: \(late)")

            // Deleted before the pane has shown the footnote, it stays once.
            for left in [1, 0] {
                pane.sections.removeAll()
                await save(pane, to: store)
                let rows = try await library.verseNotes()
                XCTAssertEqual(rows.count, left)
                if left > 0 { try await refresh(pane, from: store) }
            }
        }
    }

    @MainActor func testFootnotesChangedHereAreStoredAsTheyStand() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let one = [LampVerseFootnote(id: "1", content: "Aside")]
        try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words[^1]", footnotes: one)
        let pane = try await pane(on: store)
        // Its words cleared here and its footnote deleted elsewhere: what is
        // left here is stored, not taken for a deletion.
        try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words", footnotes: [])
        pane.sections[0].content = ""
        await save(pane, to: store)
        var rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.footnotes), [one])
        pane.sections[0].content = "Words[^1]"
        await save(pane, to: store)
        pane.deleteFootnote(id: "1", fromSectionAt: 0)
        await save(pane, to: store)
        rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["Words"])
        XCTAssertEqual(rows.map(\.footnotes), [[]])
    }

    @MainActor func testATitleNamingTheVerseItsNoteWasMovedToDoesNotKeepIt() async throws {
        let store = try await titledNotes([3: "v.5"])
        let pane = try await pane(on: store)
        pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
        await save(pane, to: store)
        pane.sections.removeAll()
        await save(pane, to: store)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(pane.unseenNotes, 0)
    }

    @MainActor func testARefusedMoveIsShownAsItWasByTheRefresh() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        // Even one that says the same.
        for arrived in ["Arrived", "Words"] {
            try await store.reset(moduleId: "notes")
            try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words")
            let pane = try await pane(on: store)
            try await library.setPersonalVerseNote(reference: scope.verseId(5), content: arrived)
            pane.sections[0] = pane.sections[0].changingVerses(start: 5, end: 5)
            await save(pane, to: store)
            try await refresh(pane, from: store)
            XCTAssertEqual(pane.sections.map(\.id), ["v3", "v5"])
            XCTAssertEqual(pane.sections.map(\.content), ["Words", arrived])
        }
    }

    @MainActor func testAMoveThePaneCanVouchForIsSaved() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(3), title: "A", content: "Three")
        try await library.setPersonalVerseNote(reference: scope.verseId(5), title: "B", content: "Five")
        let pane = try await pane(on: store)
        // Wider from the same verse, then onto the place of a note it showed.
        pane.sections[0] = pane.sections[0].changingVerses(start: 3, end: 4)
        await save(pane, to: store)
        var rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.endVerse), [4, 5])
        pane.sections = [pane.sections[0].changingVerses(start: 5, end: 5)]
        await save(pane, to: store)
        rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.verse), [5])
        XCTAssertEqual(rows.map(\.content), ["Three"])
        XCTAssertEqual(rows.map(\.title), ["A"])
        // Cleared there, then typed again where another has arrived: words
        // typed in the place win, though the section once came from verse 3,
        // whether or not that has a note again.
        for others in [[], ["New"]] {
            pane.sections[others.count].content = ""
            await save(pane, to: store)
            try await library.setPersonalVerseNote(reference: scope.verseId(5), title: "A", content: "Arrived")
            pane.sections[others.count].content = "Typed"
            await save(pane, to: store)
            rows = try await store.all(moduleId: "notes")
            XCTAssertEqual(rows.map(\.content), others + ["Typed"])
            if others.isEmpty { pane.sections.insert(.verse(3, content: "New"), at: 0) }
        }
        XCTAssertEqual(pane.unseenNotes, 0)
    }

    func testClearingANoteWithABlankFootnoteKeepsWordsThatArrived() async throws {
        // As a chapter read before the claim can hold it.
        let blank = [UserNotesFootnote(id: "1", content: .text(" \n"))]
        let store = try await claimedNotes()
        try await store.saveChapter([.verse(3, content: "Arrived")], base: [], in: scope)
        let (kept, _) = try await store.saveChapter([.verse(3, content: "", footnotes: blank)],
                                               base: [.verse(3, content: "Words", footnotes: blank)], in: scope)
        XCTAssertEqual(kept, [scope.verseId(3)])
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.content), ["Arrived"])
    }

    /// None of these has a pane showing. Only the work holds the chapter.
    @MainActor func testAChapterIsHeldUntilItsSaveEndsHoweverItEnds() async throws {
        struct Refused: Error {}
        let scope = NotesScope(moduleId: "notes", book: 31, chapter: 1)
        let verse = scope.verseId(3)
        for fails in [false, true] {
            var store = try await claimedNotes()
            let pane = NotesPane()
            _ = await pane.loadNote(scope, store: store)
            XCTAssertFalse(OpenFiles.notes.holds(verse))
            let reached = AsyncStream<Void>.makeStream()
            let gate = AsyncStream<Void>.makeStream()
            store.beforeWrite = {
                reached.continuation.finish()
                for await _ in gate.stream {}
                if fails { throw Refused() }
            }
            let picture = UIGraphicsImageRenderer(size: .init(width: 4, height: 4)).image { $0.fill(.init(x: 0, y: 0, width: 4, height: 4)) }
            let ref = try store.savePicture(picture, moduleId: scope.moduleId, verseId: verse)
            pane.sections.append(.verse(3, content: "Words"))
            pane.sections[pane.sections.count - 1].mediaJson = try NoteMedia.appending(ref, to: nil)
            pane.scheduleSave(store: store)
            XCTAssertTrue(OpenFiles.notes.holds(verse), "Before the save starts")
            for await _ in reached.stream {}
            XCTAssertTrue(OpenFiles.notes.holds(verse), "While it runs")
            gate.continuation.finish()
            await pane.waitForSaves()
            XCTAssertEqual(pane.hasUnsavedNotes, fails)
            XCTAssertFalse(OpenFiles.notes.holds(verse))
        }

        let store = try await claimedNotes()
        let pane = NotesPane()
        _ = await pane.loadNote(scope, store: store)
        pane.sections.append(.verse(3, content: "Words"))
        pane.scheduleSave(store: store)
        let waiting = try XCTUnwrap(pane.saveTask)
        waiting.cancel()
        await waiting.value
        XCTAssertFalse(OpenFiles.notes.holds(verse), "Cancelled")
    }

    @MainActor func testAPaneHoldsTheChapterItIsLoadingAndTheOneItShows() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try await claimedNotes()
        let pane = NotesPane()
        let scopes = (1...2).map { NotesScope(moduleId: "notes", book: 31, chapter: $0) }
        _ = await pane.loadNote(scopes[0], store: store)
        XCTAssertEqual(pane.openFiles.chapters, [31_001])
        let next = Task.immediate { await pane.loadNote(scopes[1], store: store) }
        XCTAssertEqual(pane.openFiles.chapters, [31_001, 31_002])
        _ = await next.value
        XCTAssertEqual(pane.openFiles.chapters, [31_002])
    }

    @MainActor func testAnOpenDeleteConfirmationHoldsTheNotes() async throws {
        let store = try await titledNotes([3: "Title"])
        let pane = NotesPane()
        _ = await pane.loadNote(scope, store: store)
        XCTAssertFalse(pane.holdsNotes)
        pane.deletionAsked = NoteDeletion(scope: scope, sectionID: "v3", maximized: false)
        XCTAssertTrue(pane.holdsNotes)
        pane.deletionAsked = nil
        XCTAssertFalse(pane.holdsNotes)
    }

    func testAnImportKeepsTheWordsAfterANUL() async throws {
        let store = try await claimedNotes()
        _ = try await store.importNotes([
            .init(verseId: scope.verseId(1), title: "Da\0ted", content: "Before\0 and after", lastModified: 101),
            .init(verseId: scope.verseId(4), title: "Un\0dated", content: "\0Before and\0 after"),
            .init(verseId: scope.verseId(5), content: "Its neighbour")
        ], into: "notes", named: "Study")
        let notes = try await held(in: store)
        XCTAssertEqual(notes.map(\.content), ["Before and after", "Before and after", "Its neighbour"])
        XCTAssertEqual(notes.map(\.title), ["Dated", "Undated", nil])

        // One with nothing else in it leaves the verse's own note alone.
        let count = try await store.importNotes([
            .init(verseId: scope.verseId(1), content: "\0", lastModified: 102),
            .init(verseId: scope.verseId(4), content: "\0\0")
        ], into: "notes", named: "Study")
        XCTAssertEqual(count, 0)
        let kept = try await held(in: store)
        XCTAssertEqual(kept.map(\.content), ["Before and after", "Before and after", "Its neighbour"])
    }

    func testPhoneMarkdownUsesOnlyOwnChapterAndReadsBareEnd() async throws {
        let store = try await claimedNotes()
        _ = try await store.importNotes([
            .init(verseId: scope.verseId(1), content: "Old", verseRefs: [3]),
            .init(verseId: scope.verseId(4), content: "Other", verseRefs: [1_002_009])
        ], into: "notes", named: "Study")
        let text = try await MarkdownConverter.exportNotesToMarkdown(moduleId: "notes", store: store)
        XCTAssertTrue(text.contains("#### 1:1-3\n"))
        XCTAssertTrue(text.contains("#### 1:4\n"))
    }

    @MainActor func testSyncRefreshesReferencesEvenWhenVisibleRangeIsUnchanged() {
        let pane = NotesPane()
        let r = scope.verseId(1)
        func chapter(_ refs: [Int]) -> NotesStore.Chapter {
            let entry = NoteEntry(moduleId: "notes", verseId: r, content: "Same", verseRefs: refs)
            return .init(sections: NotesLoad.sections([entry]), isReadOnly: false)
        }
        pane.load.apply(.success(chapter([3])), for: scope)
        pane.sections = pane.load.displaySections
        let synced = chapter([r, r + 1, r + 2])
        XCTAssertTrue(pane.takeInSyncedNotes(synced, for: scope, beforeReplacing: {}))
        XCTAssertEqual(pane.sections.first?.stored?.references, [r, r + 1, r + 2])
        XCTAssertFalse(pane.takeInSyncedNotes(synced, for: scope, beforeReplacing: {}))
    }

    func testReturningToAnEarlierRangeWritesFullReferences() async throws {
        let store = try await claimedNotes()
        let r = scope.verseId(1)
        _ = try await store.importNotes([
            .init(verseId: r, title: "v.7", content: "Same", verseRefs: [3])
        ], into: "notes", named: "Study")
        var base = try await store.chapter(scope)
        for end in [4, 3] {
            let draft = [base[0].changingVerses(start: 1, end: end)]
            try await store.saveChapter(draft, base: base, in: scope)
            let rows = try await held(in: store)
            XCTAssertEqual(rows.first?.verseReferences, (1...end).map(scope.verseId))
            XCTAssertEqual(rows.first?.title, "v.7")
            base = draft
        }
    }

    func testSearchNeverUsesRawPhoneRangeAsTitle() {
        let r = scope.verseId(1)
        let hit = LampModuleSearchResult(
            id: "notes:notes:one", kind: .notes, moduleID: "notes", moduleName: "Notes",
            title: "vv.1-\(r)", snippet: "Same", startReference: r
        )
        XCTAssertEqual(ModuleSearch.noteResult(hit).title, LampBibleReferenceFormatter.describeRange(from: r, to: r))
        let entry = NoteEntry(moduleId: "notes", verseId: r, title: hit.title, content: "Same", verseRefs: [3, r])
        XCTAssertNil(entry.titleForEditing)
    }

    @MainActor func testLateTextUsesTheSavedRangeAfterItsIDChanges() async throws {
        let store = try await claimedNotes()
        let r = scope.verseId(1)
        _ = try await store.importNotes([
            .init(verseId: r, title: "Words", content: "Before", verseRefs: [r, r + 1, r + 2])
        ], into: "notes", named: "Study")
        // The editor opened before another device widened the note's range.
        var held = NoteSection.verse(1, content: "Before")
        held.stored = .init(entry: NoteEntry(moduleId: "notes", verseId: r, title: "Words", content: "Before", verseRefs: [r]))
        let pane = NotesPane()
        await pane.save(in: scope, store: store, lateEdit: (held, "After")).value
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.content), ["After"])
        XCTAssertEqual(rows.first?.verseRefs, [r, r + 1, r + 2])
        XCTAssertEqual(rows.first?.title, "Words")
    }

    func testMarkdownImportStoresFullReferences() async throws {
        let store = try await claimedNotes()
        let markdown = "## Genesis\n### Chapter 1\n#### Introduction\nIntro\n#### 1:1-3\nRange\n#### 1:4\nLast"
        _ = try await MarkdownConverter.importNotesFromMarkdown(markdown, moduleId: "notes", store: store)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.verseReferences), [[scope.verseId(0)], (1...3).map(scope.verseId), [scope.verseId(4)]])
        XCTAssertEqual(rows.map(\.content), ["Intro", "Range", "Last"])
        XCTAssertTrue(rows.allSatisfy { $0.title == nil })
    }

    func testChapterWritePostsPersonalMarksChanged() async throws {
        let store = try await claimedNotes()
        let other = try UserModulesFixture.empty(in: self)
        let note = Notification(name: .personalMarksChanged, object: store.database)
        XCTAssertTrue(note.marksChanged(in: store.database))
        XCTAssertFalse(note.marksChanged(in: other))
        let changed = expectation(forNotification: .personalMarksChanged, object: store.database) { _ in
            XCTAssertFalse(Thread.isMainThread)
            return true
        }
        try await store.saveChapter([.verse(1, content: "Light")], base: [], in: scope)
        await fulfillment(of: [changed], timeout: 3)
    }

    /// The pane's copy of a note nobody typed in isn't written over what a
    /// sync has since brought to it, as another note is saved.
    @MainActor func testSavingANoteLeavesTheChangeASyncBroughtToAnother() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        for (verse, words) in [(3, "Three"), (5, "Five")] {
            try await library.setPersonalVerseNote(reference: scope.verseId(verse), content: words)
        }
        let pane = try await pane(on: store)
        XCTAssertEqual(pane.sections.map(\.content), ["Three", "Five"])
        let synced = LampVerseNote(
            id: "personal-notes:1001005", reference: 1_001_005, content: "Changed elsewhere",
            footnotes: [.init(id: "1", content: "Added")], lastModified: Date(timeIntervalSince1970: 4_000_000_000)
        )
        let file = store.database.documentsURL.appendingPathComponent("notes.lamp")
        try LampPersonalNotesFile.archive([synced], moduleID: "notes").write(to: file)
        _ = try await library.importNotesForSync(from: file)
        let arrived = try await library.verseNotes(reference: 1_001_005)
        XCTAssertEqual(arrived.map(\.content), ["Changed elsewhere"])

        pane.sections[0].content = "Three, edited"
        await save(pane, to: store)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["Three, edited", "Changed elsewhere"])
        XCTAssertEqual(rows.last, arrived.first)
    }

    /// The Mac allows a note with only footnotes. It stays while other notes
    /// are saved, and goes when it is taken out.
    @MainActor func testTakingOutANoteWithOnlyFootnotesDeletesAndRecordsIt() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(3), content: "Words")
        try await library.setPersonalVerseNote(
            reference: scope.verseId(5), content: "", footnotes: [.init(id: "1", content: "Chrysostom.")]
        )
        let pane = try await pane(on: store)
        XCTAssertEqual(pane.sections.map(\.id), ["v3", "v5"])
        pane.sections[0].content = "Words, edited"
        await save(pane, to: store)
        var rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.id), ["personal-notes:1001003", "personal-notes:1001005"])
        var recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, [])

        pane.sections.removeLast()
        await save(pane, to: store)
        rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.id), ["personal-notes:1001003"])
        recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, ["personal-notes:1001005"])
    }

    func testChapterOnlySavesEditsAndRecordsOneDeletion() async throws {
        let store = try await moved(rows: [row("foreign"), row("removed", verse: 2), row("untouched", verse: 3)])
        let base = try await store.chapter(scope)
        XCTAssertEqual(base.map(\.content), ["foreign", "removed", "untouched"])
        var edited = base[0]
        edited.content = "edited"
        try await store.saveChapter([edited, .verse(3, content: "untouched")], base: base, in: scope)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.id), ["personal-notes:1001001", "personal-notes:1001003"])
        XCTAssertEqual(rows.first?.title, "From Mac")
        XCTAssertEqual(rows.first?.content, "edited")
        XCTAssertGreaterThan(try XCTUnwrap(rows.first).lastModified.timeIntervalSince1970, 100)
        XCTAssertEqual(rows.last?.lastModified.timeIntervalSince1970, 100)
        let recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, ["personal-notes:1001002"])
    }

    private final class FixtureManager: ModuleSyncManager {
        let scheduled = OSAllocatedUnfairLock(initialState: 0)
        override func scheduleLibraryPass() async { scheduled.withLock { $0 += 1 } }
    }

    @concurrent private func claimedNotes() async throws -> NotesStore {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(id: "notes", type: .notes, name: "Study", filePath: "notes.lamp", isEditable: true))
        try database.write { db in
            try row("frozen").insert(db)
            try database.recordClaim(.notes, in: db)
        }
        let manager = FixtureManager(database: database)
        await manager.initialConflictLoad?.value
        return NotesStore(database: database, manager: manager)
    }

    private let installedScope = NotesScope(moduleId: "class", book: 1, chapter: 1)

    @concurrent private func installedNotes() async throws -> NotesStore {
        let store = try await claimedNotes()
        let url = store.database.documentsURL.appendingPathComponent("class.lamp")
        try UserModulesFixture.readOnlyNotes().write(to: url)
        _ = try await store.database.phone.library.install(from: url)
        try await store.database.phone.refreshEditableNotes()
        try await store.database.phone.load()
        return store
    }

    @MainActor func testInstalledNotesMarkdownExport() async throws {
        let store = try await installedNotes()
        let markdown = try await MarkdownConverter.exportNotesToMarkdown(moduleId: "class", store: store)
        XCTAssertTrue(markdown.contains("Opening words."))
    }

    @MainActor func testInstalledNoteLinkResolves() async throws {
        let store = try await installedNotes()
        let verse = installedScope.verseId(1)
        let id = NoteEntry.panelID(moduleId: "class", verseId: verse)
        let note = try await store.note(moduleId: "class", verseId: verse, named: id)
        XCTAssertEqual(note?.id, id)
        XCTAssertEqual(note?.content, "Opening words.")
    }

    @MainActor func testEmptyInstalledChapterHasNoDraft() async throws {
        let store = try await installedNotes()
        let pane = NotesPane()
        let empty = NotesScope(moduleId: "class", book: 1, chapter: 2)
        let loaded = await pane.loadNote(empty, store: store)
        XCTAssertTrue(loaded)
        XCTAssertTrue(pane.load.isReadOnly)
        XCTAssertTrue(pane.sections.isEmpty)
    }

    @MainActor func testSyncedNotesChangeAccessWithIdenticalContent() {
        let pane = NotesPane()
        let sections = [NoteSection.verse(1, content: "Same")]
        pane.sections = sections
        pane.load.apply(.success(.init(sections: sections, isReadOnly: false)), for: installedScope)
        for readOnly in [true, false] {
            let chapter = NotesStore.Chapter(sections: sections, isReadOnly: readOnly)
            XCTAssertTrue(pane.takeInSyncedNotes(chapter, for: installedScope, beforeReplacing: {}))
            XCTAssertEqual(pane.load.isReadOnly, readOnly)
        }
    }

    @MainActor func testEditableNotesRemainVisibleWithoutArchiveCache() async throws {
        let store = try await claimedNotes()
        let editable = try await store.database.phone.library.createEditableModule(kind: .notes, name: "Study")
        try await store.database.phone.refreshEditableNotes()
        XCTAssertNil(store.database.phone.installedModuleFiles)
        let modules = try store.database.registry.getAllModules(type: .notes)
        XCTAssertEqual(modules.map(\.id), ["notes", editable.id])
    }

    @concurrent func testInstalledNotesRefuseChapterSaves() async throws {
        let store = try await installedNotes()
        let phone = store.database.phone
        let flag = try phone.read(moduleID: "class", kind: .notes) {
            try Int.fetchOne($0, sql: "SELECT is_editable FROM module_meta")
        }
        XCTAssertEqual(flag, 0)
        do {
            try await store.saveChapter([.verse(1, content: "Replacement")], base: [], in: installedScope)
            XCTFail("Saved into an installed notes module")
        } catch ModuleSyncError.moduleNotEditable(let id) {
            XCTAssertTrue(LampExactID.same(id, "class"))
        }
        let editable = try await phone.library.editableModule(id: "class")
        let personal = try await phone.library.verseNotes(moduleID: "class")
        XCTAssertNil(editable)
        XCTAssertTrue(personal.isEmpty)
        let files = try await phone.library.installedModuleFiles()
        XCTAssertEqual(files.map { LampExactID($0.module.id) }, [LampExactID("class")])
    }

    @MainActor func testPaneRecoversOnlyChangedVersesWhenPickerFallsBack() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.createEditableModule(kind: .notes, name: "Class notes", id: "class")
        try await library.setPersonalVerseNote(reference: scope.verseId(1), moduleID: "class", content: "Unchanged")
        try await library.setPersonalVerseNote(reference: scope.verseId(2), moduleID: "class", content: "Earlier")
        try await library.setPersonalVerseNote(reference: scope.verseId(2), content: "Mine")
        let pane = NotesPane()
        let opened = await pane.loadNote(installedScope, store: store)
        XCTAssertTrue(opened)
        pane.sections = [
            .verse(1, content: "Unchanged"), .verse(2, content: "Draft"),
            .verseRange(start: 3, end: 5, content: "Range", footnotes: [.init(id: "a", content: .text("Source"))])
        ]
        pane.scheduleSave(store: store)
        try await library.deleteEditableModule(id: "class")
        let switched = await pane.loadNote(scope, store: store)
        XCTAssertTrue(switched)
        XCTAssertEqual(pane.load.scope, scope)
        XCTAssertFalse(pane.hasUnsavedNotes)
        XCTAssertEqual(pane.sections.map(\.content), ["Mine\n\n---\n\nDraft", "Range"])
        XCTAssertEqual(pane.sections.last?.verseEnd, 5)
        XCTAssertEqual(pane.sections.last?.footnotes?.first?.plainText, "Source")
        XCTAssertEqual(pane.recovery?.caption,
                       "Class notes was deleted, so these notes were saved in My Notes. One was added under an existing note.")
        let untouched = try await library.verseNotes(reference: scope.verseId(1))
        XCTAssertTrue(untouched.isEmpty)
        XCTAssertEqual((store.manager as? FixtureManager)?.scheduled.withLock { $0 }, 1)
        _ = await pane.loadNote(NotesScope(moduleId: scope.moduleId, book: 1, chapter: 2), store: store)
        XCTAssertNil(pane.recovery)
    }

    @MainActor func testLateEditorRecoversAfterModuleAndPaneAreGone() async throws {
        let store = try await claimedNotes()
        let pane = NotesPane()
        let opened = await pane.loadNote(scope, store: store)
        XCTAssertTrue(opened)
        let held = NoteSection.verse(4, content: "Before", footnotes: [.init(id: "a", content: .text("Source"))])
        await pane.save(in: installedScope, store: store, lateEdit: (held, "Late")).value
        XCTAssertEqual(pane.recovery?.caption, "The notes module was deleted, so this note was saved in My Notes.")
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(4), content: "Late plus a My Notes edit")
        await pane.save(in: installedScope, store: store, lateEdit: (held, "Last key")).value
        let notes = try await library.verseNotes(reference: scope.verseId(4))
        XCTAssertEqual(notes.map(\.content), ["Late plus a My Notes edit\n\n---\n\nLast key"])
        XCTAssertEqual(notes.first?.footnotes.first?.content, "Source")
        XCTAssertEqual(pane.recovery?.caption,
                       "The notes module was deleted, so this note was saved in My Notes. It was added under the existing note.")
    }

    @MainActor private func openStudy(title: String? = nil) async throws -> (NotesPane, NotesStore) {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
        try await library.setPersonalVerseNote(reference: scope.verseId(1), moduleID: "class",
                                               title: title, content: "Before")
        let pane = NotesPane()
        let opened = await pane.loadNote(installedScope, store: store)
        XCTAssertTrue(opened)
        pane.sections = [.verse(1, content: "Draft")]
        return (pane, store)
    }

    @MainActor func testClosingEditorShouldLeaveOnlyFinalDraftBelowExistingNote() async throws {
        let (pane, store) = try await openStudy(title: "Heading")
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(1), title: "Mine", content: "Prior")
        try await library.deleteEditableModule(id: "class")
        let held = pane.sections[0]
        let source = pane.load.source
        pane.scheduleSave(store: store)
        _ = await pane.loadNote(scope, store: store)
        XCTAssertEqual(pane.sections.map(\.content), ["Prior\n\n---\n\nHeading\n\nDraft"])
        await pane.save(in: installedScope, store: store, lateEdit: (held, "Draft finished"), heldSource: source).value
        let notes = try await library.verseNotes(reference: scope.verseId(1))
        XCTAssertEqual(notes.count, 1)
        let body = try XCTUnwrap(notes.first?.content)
        XCTAssertTrue(body.hasPrefix("Prior\n\n---\n\n"))
        XCTAssertTrue(body.hasSuffix("Heading\n\nDraft finished"))
        XCTAssertEqual(notes.map(\.content), ["Prior\n\n---\n\nHeading\n\nDraft finished"])
        XCTAssertEqual(notes.first?.title, "Mine")
    }

    @MainActor func testTypingDuringRecoveryShouldLeaveOnlyLatestDraft() async throws {
        let (pane, fixture) = try await openStudy()
        var store = fixture
        let library = store.database.phone.library
        try await library.deleteEditableModule(id: "class")
        let gate = FirstWrite()
        store.beforeRecovery = { _ in await gate.hold() }
        pane.save(in: installedScope, store: store)
        for await _ in gate.started.stream {}
        pane.sections[0].content = "Draft plus typing"
        pane.scheduleSave(store: store)
        pane.flushNotes(store: store)
        await gate.release()
        await pane.waitForSaves()
        let notes = try await library.verseNotes(reference: scope.verseId(1))
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(try XCTUnwrap(notes.first?.content).hasSuffix("Draft plus typing"))
        XCTAssertEqual(notes.map(\.content), ["Draft plus typing"])
    }

    @MainActor func testRetryAfterPartialRecoveryShouldKeepOneCopyOfEachEditedVerse() async throws {
        let (pane, fixture) = try await openStudy()
        var store = fixture
        let library = store.database.phone.library
        try await library.deleteEditableModule(id: "class")
        pane.sections.append(.verse(2, content: "Second"))
        let second = scope.verseId(2)
        store.beforeRecovery = { if $0 == second { throw CocoaError(.fileWriteUnknown) } }
        await pane.save(in: installedScope, store: store).value
        let firstPass = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertEqual(firstPass.map(\.content), ["Draft"])
        XCTAssertTrue(pane.hasUnsavedNotes)
        pane.sections[0].content = "Revised"
        pane.flushNotes(store: fixture)
        await pane.waitForSaves()
        let notes = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertEqual(notes.count, 2)
        let first = try XCTUnwrap(notes.first { $0.reference == scope.verseId(1) })
        XCTAssertTrue(first.content.hasSuffix("Revised"))
        XCTAssertEqual(notes.first { $0.reference == second }?.content, "Second")
        XCTAssertEqual(notes.sorted { $0.reference < $1.reference }.map(\.content), ["Revised", "Second"])
        XCTAssertFalse(pane.hasUnsavedNotes)
    }

    @MainActor func testRepeatedLateEditsShouldLeaveOnlyLastVersionOfRecoveredVerse() async throws {
        let (pane, store) = try await openStudy()
        let library = store.database.phone.library
        let source = pane.load.source
        let held = pane.load.savedSections[0]
        _ = await pane.loadNote(scope, store: store)
        try await library.deleteEditableModule(id: "class")
        for text in ["Late", "Last character"] {
            await pane.save(in: installedScope, store: store, lateEdit: (held, text), heldSource: source).value
        }
        let notes = try await library.verseNotes(reference: scope.verseId(1))
        XCTAssertEqual(notes.count, 1)
        let body = try XCTUnwrap(notes.first?.content)
        XCTAssertTrue(body.hasSuffix("Last character"))
        XCTAssertEqual(notes.map(\.content), ["Last character"])
        XCTAssertEqual(pane.recovery?.caption, "Study was deleted, so this note was saved in My Notes.")
    }

    @MainActor func testOldPaneKeepsDraftUnsavedAfterLocalDeletionAndReinstall() async throws {
        let (pane, store) = try await openStudy()
        let library = store.database.phone.library
        let held = pane.sections[0]
        let source = pane.load.source
        let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
        try await deletion.perform(in: store.database, removed: {})
        try await library.createEditableModule(kind: .notes, name: "New", id: "class")
        try await library.setPersonalVerseNote(reference: scope.verseId(1), moduleID: "class", content: "New verse")
        await pane.save(in: installedScope, store: store).value
        XCTAssertTrue(pane.hasUnsavedNotes)
        XCTAssertEqual(pane.sections.map(\.content), ["Draft"])
        XCTAssertEqual(pane.load.savedSections.map(\.content), ["Before"])
        let saved = try await library.verseNotes(moduleID: "class")
        XCTAssertEqual(saved.map(\.content), ["New verse"])

        // A closing editor can call back after the same scope has been loaded anew.
        let fresh = NotesPane(), asked = Asked(fresh)
        _ = await fresh.loadNote(installedScope, store: store)
        fresh.noteEditorWrote("Last key", section: held, in: installedScope, load: fresh.load.number,
                              source: source, store: store)
        fresh.flushNotes(store: store)
        await fresh.waitForSaves()
        fresh.flushNotes(store: store)
        await fresh.waitForSaves()
        XCTAssertEqual(asked.texts, ["Last key"])
        XCTAssertEqual(fresh.sections.map(\.content), ["New verse"])
        XCTAssertEqual(fresh.load.savedSections.map(\.content), ["New verse"])
        let afterEditor = try await library.verseNotes(moduleID: "class")
        XCTAssertEqual(afterEditor.map(\.content), ["New verse"])
        let recovered = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertTrue(recovered.isEmpty)
    }

    @MainActor func testReinstallDuringSaveKeepsReplacementIntact() async throws {
        let (pane, fixture) = try await openStudy()
        let database = fixture.database
        let library = database.phone.library
        let verse = scope.verseId(1)
        let first = OSAllocatedUnfairLock(initialState: true)
        var store = fixture
        store.beforeWrite = {
            // Publishing also calls beforeWrite. Reinstall only once.
            guard first.withLock({ value in defer { value = false }; return value }) else { return }
            let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
            try await deletion.perform(in: database, removed: {})
            try await library.createEditableModule(kind: .notes, name: "New", id: "class")
            try await library.setPersonalVerseNote(reference: verse, moduleID: "class", content: "New verse")
        }
        await pane.save(in: installedScope, store: store).value
        let saved = try await library.verseNotes(moduleID: "class")
        XCTAssertEqual(saved.map(\.content), ["New verse"])
        XCTAssertTrue(pane.hasUnsavedNotes)
    }

    @MainActor func testPendingLocalDeletionDefersRecoveryAndKeepsDraftUnsaved() async throws {
        let (pane, store) = try await openStudy()
        let library = store.database.phone.library
        let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
        let scope = installedScope
        do {
            try await ModuleDeletion.$beforeNotesDeletion.withValue({ @MainActor in
                try await library.deleteEditableModule(id: "class")
                await pane.save(in: scope, store: store).value
                let recovered = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
                XCTAssertTrue(recovered.isEmpty)
                XCTAssertNil(pane.recovery)
                XCTAssertTrue(pane.hasUnsavedNotes)
                XCTAssertEqual(pane.load.savedSections.map(\.content), ["Before"])
                throw CocoaError(.fileWriteUnknown)
            }) {
                try await deletion.perform(in: store.database, removed: { XCTFail("Deletion should fail") })
            }
            XCTFail("Expected the delete to fail")
        } catch CocoaError.fileWriteUnknown {}
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        let recovered = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertEqual(recovered.map(\.content), ["Draft"])
        XCTAssertFalse(pane.hasUnsavedNotes)
    }

    func testReopeningDatabaseKeepsCompletedAndPendingNotesDeletions() async throws {
        let database = try UserModulesFixture.empty(in: self)
        database.beginModuleDeletion("class")
        database.finishModuleDeletion("class", succeeded: true)
        database.beginModuleDeletion("class")
        try database.forceResetDatabase()
        let deletions = database.moduleDeletions("class")
        XCTAssertEqual(deletions.completed, 1)
        XCTAssertEqual(deletions.pending, 1)
    }

    @MainActor func testLocalModuleDeletionSkipsPendingDraft() async throws {
        let (pane, fixture) = try await openStudy()
        var store = fixture
        let asked = Asked(pane)
        let gate = FirstWrite()
        store.beforeWrite = { await gate.hold() }
        pane.save(in: installedScope, store: store)
        for await _ in gate.started.stream {}
        let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
        do {
            try await deletion.perform(in: store.database, removed: {})
        } catch {
            await gate.release()
            await pane.waitForSaves()
            throw error
        }
        await gate.release()
        _ = await pane.loadNote(scope, store: store)
        let notes = try await store.database.phone.library.verseNotes(reference: scope.verseId(1))
        XCTAssertTrue(notes.isEmpty)
        XCTAssertNil(pane.recovery)
        XCTAssertFalse(pane.hasUnsavedNotes)
        XCTAssertEqual(asked.texts, ["Draft"])
    }

    @MainActor func testSaveDuringFailedLocalDeletionKeepsDraft() async throws {
        let (pane, store) = try await openStudy()
        let library = store.database.phone.library
        let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
        do {
            try await ModuleDeletion.$beforeNotesDeletion.withValue({ @MainActor in
                pane.sections[0].content = "Typed during delete"
                pane.scheduleSave(store: store)
                pane.flushNotes(store: store)
                await pane.waitForSaves()
                throw CocoaError(.fileWriteUnknown)
            }) {
                try await deletion.perform(in: store.database, removed: { XCTFail("Deletion should fail") })
            }
            XCTFail("Expected the delete to fail")
        } catch CocoaError.fileWriteUnknown {}
        let saved = try await library.verseNotes(moduleID: "class")
        XCTAssertEqual(saved.map(\.content), ["Typed during delete"])
        XCTAssertEqual(pane.load.savedSections.map(\.content), ["Typed during delete"])
        XCTAssertFalse(pane.hasUnsavedNotes)
        XCTAssertNil(pane.recovery)

        // A failed local removal must not suppress a later loss through sync.
        try await library.deleteEditableModule(id: "class")
        pane.sections[0].content = "After failure"
        await pane.save(in: installedScope, store: store).value
        let recovered = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertEqual(recovered.map(\.content), ["After failure"])
    }

    // MARK: Words a deletion here or a failure leaves nowhere to go

    @MainActor private final class Asked {
        private(set) var texts: [String] = []
        private(set) var messages: [String] = []
        /// What "Discard" does in each.
        private(set) var discard: [@MainActor () -> Void] = []
        private(set) var copied: [@MainActor () -> Void] = []
        /// Answered so as soon as it is asked.
        var discardsAtOnce = false
        init(_ pane: NotesPane, noting: ((Bool, Bool) -> Void)? = nil) {
            pane.appeared(noting: noting) { [weak self] in
                guard let self else { return }
                texts.append($0.text)
                messages.append($0.message)
                discard.append($0.discard)
                copied.append($0.copied)
                if discardsAtOnce { $0.discard() }
            }
        }

        func wait(for count: Int, _ what: String, line: UInt = #line) async throws {
            let deadline = Date().addingTimeInterval(10)
            while texts.count < count, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(texts.count, count, what, line: line)
            guard texts.count == count else { throw CancellationError() }
        }
    }

    private let deletedHere = "This module was deleted here. Your changes can’t be saved. Copy your text before leaving."
    private let studyDeleted = "“Study” was deleted here, so your last changes to its notes couldn’t be saved. You can still copy your text."

    private func deleteStudy(in store: NotesStore) async throws {
        try await ModuleDeletion(type: .notes, moduleID: "class", name: "Study").perform(in: store.database, removed: {})
    }

    /// Whether or not another module has its ID by then.
    @MainActor func testWordsTypedInAModuleDeletedHereStayAndAreAskedAboutOnLeaving() async throws {
        for replaced in [false, true] {
            let (pane, store) = try await openStudy()
            let library = store.database.phone.library, asked = Asked(pane)
            let held = pane.load.savedSections[0], number = pane.load.number, source = pane.load.source
            pane.sections.append(.verse(4, content: "Four[^a]", footnotes: [.init(id: "a", content: .text("Source"))]))
            try await deleteStudy(in: store)
            if replaced { try await library.createEditableModule(kind: .notes, name: "New", id: "class") }
            await pane.save(in: installedScope, store: store).value
            XCTAssertEqual(pane.sections.map(\.content), ["Draft", "Four[^a]"])
            XCTAssertEqual(pane.stopped, deletedHere)
            XCTAssertTrue(pane.isReadOnly)
            let both = "v. 1\n\nDraft\n\nv. 4\n\nFour[^a]\n\n[^a]: Source"
            XCTAssertEqual(pane.textToCopy, both)
            pane.isMaximized = true
            pane.isMaximized = false
            pane.flushNotes(store: store)
            await pane.waitForSaves()
            XCTAssertEqual(pane.textToCopy, both, "Still there")
            XCTAssertEqual(asked.texts, [], "Nothing has left the screen")

            let left = await pane.loadNote(scope, store: store)
            XCTAssertTrue(left)
            XCTAssertEqual(asked.texts, [both])
            XCTAssertEqual(asked.messages, [studyDeleted])
            XCTAssertNil(pane.stopped)
            XCTAssertNil(pane.textToCopy)
            XCTAssertFalse(pane.hasUnsavedNotes)
            // The editor hands back what it held as it closes.
            for (words, count) in [("Draft", 1), ("Draft and more", 2)] {
                pane.noteEditorWrote(words, section: held, in: installedScope, load: number, source: source, store: store)
                await pane.waitForSaves()
                XCTAssertEqual(asked.texts.count, count, words)
            }
            XCTAssertEqual(asked.texts.last, "Draft and more")
            XCTAssertTrue(pane.pendingEditorEdits.isEmpty)
            let stored = try await library.verseNotes().map(\.content)
            XCTAssertEqual(stored, [])
        }
    }

    /// The module that held them isn't in the picker any more.
    @MainActor func testThePickerStaysOnADeletedModuleOnlyWhileItHoldsWords() async throws {
        for typed in [true, false] {
            let (pane, store) = try await openStudy()
            let asked = Asked(pane)
            if !typed { pane.sections = pane.load.savedSections }
            var selected = "class"
            let selection = Binding(get: { selected }, set: { selected = $0 })
            try await deleteStudy(in: store)
            // The first can find no list yet, and asks for one.
            await pane.loadModules(from: store.database, selection: selection)
            await pane.loadModules(from: store.database, selection: selection)
            XCTAssertEqual(pane.modules.map(\.id), ["notes"])
            XCTAssertEqual(selected, typed ? "class" : "notes")
            XCTAssertEqual(pane.pickerWaits, typed)
            XCTAssertEqual(pane.stopped, typed ? deletedHere : nil)
            guard typed else { continue }
            _ = await pane.loadNote(NotesScope(moduleId: "class", book: 1, chapter: 2), store: store)
            XCTAssertEqual(asked.texts, ["Draft"])
            await pane.loadModules(from: store.database, selection: selection)
            XCTAssertEqual(selected, "notes")
            XCTAssertFalse(pane.pickerWaits)
        }
    }

    @MainActor func testClosingThePanelAsksAboutWordsOfADeletedModule() async throws {
        for stopped in [true, false] {
            let (pane, store) = try await openStudy()
            let asked = Asked(pane)
            let held = pane.sections[0], number = pane.load.number, source = pane.load.source
            try await deleteStudy(in: store)
            if stopped {
                await pane.save(in: installedScope, store: store).value
            } else {
                pane.debounce = { try await Task.sleep(for: .milliseconds(200)) }
                pane.scheduleSave(store: store)
            }
            XCTAssertEqual(asked.texts, [])
            pane.closed(store: store)
            try await asked.wait(for: 1, "stopped \(stopped)")
            pane.noteEditorWrote("Draft and more", section: held, in: installedScope, load: number, source: source, store: store)
            try await asked.wait(for: 2, "the editor's last words, stopped \(stopped)")
            XCTAssertEqual(asked.texts, ["Draft", "Draft and more"])
            XCTAssertEqual(asked.messages, [studyDeleted, studyDeleted])
        }
    }

    /// Neither a note cleared, nor one only opened, nor anything a wipe took.
    @MainActor func testADeletedModulesNotesAreNotAskedAboutWithNothingTyped() async throws {
        for (name, change) in [
            ("unchanged", { $0.sections = $0.load.savedSections }), ("cleared", { $0.sections = [.verse(1, content: " ")] }),
            ("wiped", { _ in })
        ] as [(String, (NotesPane) -> Void)] {
            let (pane, store) = try await openStudy()
            let asked = Asked(pane)
            change(pane)
            try await deleteStudy(in: store)
            if name == "wiped" { store.database.personalWrites.commit() }
            await pane.save(in: installedScope, store: store, since: pane.load.since).value
            XCTAssertNil(pane.stopped, name)
            XCTAssertNil(pane.textToCopy, name)
            pane.closed(store: store)
            try await Task.sleep(for: .milliseconds(200))
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts, [], name)
        }
    }

    /// Its note isn't on screen to be saved again from.
    @MainActor func testALateEditThatCannotBeSavedIsAskedAbout() async throws {
        for unfinished in [false, true] {
            let store = try await claimedNotes()
            let pane = NotesPane(), asked = Asked(pane)
            _ = await pane.loadNote(NotesScope(moduleId: "notes", book: 1, chapter: 2), store: store)
            var failing = store
            if unfinished { store.database.personalWrites.leaveUnfinished() }
            else { failing.beforeWrite = { throw CocoaError(.fileWriteOutOfSpace) } }
            let held = NoteSection.verse(1, content: "")
            await pane.save(in: scope, store: failing, lateEdit: (held, "Last key")).value
            XCTAssertEqual(asked.texts, ["Last key"])
            XCTAssertEqual(asked.messages, [(unfinished ? "Lamp hasn’t finished clearing this device, so your last changes" : "Your last changes")
                + " couldn’t be saved. You can still copy your text."])
            XCTAssertTrue(pane.pendingEditorEdits.isEmpty)
            if unfinished { store.database.personalWrites.reopen() }
            pane.flushNotes(store: store)
            await pane.waitForSaves()
            let stored = try await store.database.phone.library.verseNotes().map(\.content)
            XCTAssertFalse(stored.contains("Last key"), "Asked about, and not saved later over newer words")
        }
    }

    @MainActor func testClosingThePanelAsksAboutWordsThatCouldNotBeSaved() async throws {
        let store = try await claimedNotes()
        var failing = store
        failing.beforeWrite = { throw CocoaError(.fileWriteOutOfSpace) }
        let pane = try await pane(on: store), asked = Asked(pane)
        pane.sections = [.verse(1, content: "Words")]
        await save(pane, to: failing)
        XCTAssertEqual(asked.texts, [], "On screen still")
        XCTAssertNil(pane.stopped)
        pane.closed(store: failing)
        try await asked.wait(for: 1, "closed")
        XCTAssertEqual(asked.texts, ["Words"])
        XCTAssertEqual(asked.messages, ["Your last changes couldn’t be saved. You can still copy your text."])
    }

    @Observable @MainActor fileprivate final class Reader {
        var module: String? = "class"
        var chapter = 1
        var isOpen = true
        @ObservationIgnored let pane = NotesPane()
        @ObservationIgnored let store: NotesStore
        @ObservationIgnored let highlights: HighlightManager
        @ObservationIgnored let tools: PhoneStudyPane
        init(_ store: NotesStore, tools: PhoneStudyPane) {
            (self.store, self.tools, highlights) = (store, tools, HighlightManager(database: store.database))
        }
    }

    private struct ReaderView: View {
        @Bindable var reader: Reader
        var body: some View {
            VStack {
                if reader.isOpen {
                    ToolPanelView(
                        verseSource: PhoneVerseSource(), highlightManager: reader.highlights,
                        book: 1, chapter: reader.chapter, currentVerse: 1, readerTranslationId: "fixture-focus",
                        toolbarsHidden: .constant(false), toolbarsCollapsed: .constant(false),
                        requestAddNoteForVerse: .constant(nil), pane: reader.tools,
                        notesPane: reader.pane, notesStore: reader.store
                    )
                    .environment(\.openingNotesModule, $reader.module)
                } else { Text("Closed") }
            }
        }
    }

    /// The panel itself, with pictures of what it shows.
    @MainActor func testThePanelKeepsWordsOfADeletedModuleToCopy() async throws {
        for way in ["chapter", "module", "closed", "wiped"] {
            let suite = TemporaryDefaults()
            defer { withExtendedLifetime(suite) {} }
            let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            tools.mode = .notes
            let (_, store) = try await openStudy()
            let reader = Reader(store, tools: tools), pane = reader.pane
            let shown = Hosted(ReaderView(reader: reader))
            defer { shown.close() }
            try await shown.eventually("the notes") { pane.load.scope == installedScope }
            pane.sections[0].content = "The words typed last"
            pane.scheduleSave(store: store)
            try await deleteStudy(in: store)
            // Said for the app's own library alone, and the panel's picker follows it.
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                                            userInfo: [LibraryModulesChange.typesKey: Set([ModuleType.notes])])
            try await shown.eventually("why, \(way)") { shown.says("This module was deleted here.") }
            XCTAssertEqual(reader.module, "class")
            UIPasteboard.general.string = ""
            try await shown.tap("Copy Text")
            try await shown.eventually("the copy, \(way)") { UIPasteboard.general.string == "The words typed last" }
            if way == "chapter" { keepShot("notes-module-deleted", of: shown) }
            pane.isMaximized = true
            try await shown.eventually("the sheet") { shown.window.rootViewController?.presentedViewController?.isBeingPresented == false }
            if way == "chapter" { keepShot("notes-module-deleted-maximized", of: shown) }
            pane.isMaximized = false
            try await shown.eventually("the sheet to go") { shown.window.rootViewController?.presentedViewController == nil }
            XCTAssertNil(shown.alertOverAll)
            XCTAssertEqual(pane.textToCopy, "The words typed last")

            UIPasteboard.general.string = ""
            switch way {
            case "chapter": reader.chapter = 2
            case "module": reader.module = "notes"
            default: reader.isOpen = false
            }
            try await shown.eventually("the question, \(way)") { shown.alertOverAll?.title == "Notes Couldn’t Be Saved" }
            XCTAssertEqual(shown.alertOverAll?.message, studyDeleted)
            if way == "chapter" {
                try await Task.sleep(for: .milliseconds(500))
                keepShot("notes-question", of: shown)
            }
            if reader.isOpen { try await shown.eventually("another module, \(way)") { reader.module == "notes" && pane.load.scope?.moduleId == "notes" } }
            if way == "wiped" { store.database.personalWrites.commit() }
            try await shown.choose("Copy Text")
            XCTAssertEqual(UIPasteboard.general.string ?? "", way == "wiped" ? "" : "The words typed last", way)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(shown.alertOverAll, "Asked once, \(way)")
        }
    }

    // MARK: Before notes have moved

    /// A store whose notes haven't moved: two modules' rows, a conflict and a
    /// picture, as they'd move from.
    @concurrent private func unmoved() async throws -> NotesStore {
        let database = try UserModulesFixture.empty(in: self)
        for id in ["notes", "class"] {
            try database.saveModule(Module(id: id, type: .notes, name: "Study", filePath: "\(id).lamp", isEditable: true))
        }
        let manager = FixtureManager(database: database), store = NotesStore(database: database, manager: manager)
        var local = row("old"), cloud = row("old", time: 200)
        (local.mediaJson, _, _) = try oldPicture(store)
        cloud.content = "Other"
        try database.write { [local, study = row("study", module: "class")] db in
            try local.insert(db)
            try study.insert(db)
        }
        try database.replacePendingModuleConflicts(
            moduleId: "notes", type: .notes,
            conflicts: [NoteConflict(id: "1001001", verseId: 1_001_001, localEntry: local, cloudEntry: cloud)], key: { $0.id }
        )
        await manager.initialConflictLoad?.value
        return store
    }

    /// The old store, whole.
    private func frozen(_ store: NotesStore) throws -> [[Row]] {
        try store.database.read { db in
            try ["modules", "note_entries", "personal_sync_ledger", "sync_pending_module_conflicts",
                 "sync_pending_module_publications"].map { try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY rowid") }
        }
    }

    /// Every file of the store's but the old database's own.
    private func files(of store: NotesStore) throws -> [String: Data?] {
        let root = store.database.documentsURL.resolvingSymlinksInPath()
        var found: [String: Data?] = [:]
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        where !url.lastPathComponent.hasPrefix(store.database.fileURL.lastPathComponent) {
            found[String(url.resolvingSymlinksInPath().path.dropFirst(root.path.count))] = try? Data(contentsOf: url)
        }
        return found
    }

    private func refused(_ what: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(what) was let through")
        } catch {
            XCTAssertEqual(error as? ModuleDatabase.KindNotReady, .init(kind: .notes), what)
            XCTAssertEqual(error.localizedDescription, notSetUp, what)
        }
    }

    private struct Attempt {
        let what: String
        let act: () async throws -> Void
        init(_ what: String, _ act: @escaping () async throws -> Void) { (self.what, self.act) = (what, act) }
    }

    /// Everything that saves notes, and could wait to.
    private func saves(_ store: NotesStore) -> [Attempt] {
        let database = store.database, manager = store.manager, scope = scope
        let module = Module(id: "class", type: .notes, name: "New", filePath: "class.lamp", isEditable: true)
        var mine = module, fresh = module
        mine.id = "notes"
        fresh.id = "fresh"
        let draft: [NoteSection] = [.verse(1, content: "Typed")]
        let conflict = NoteConflict(id: "1001001", verseId: 1_001_001, localEntry: row("old"), cloudEntry: row("other"))
        return [
            .init("A chapter") { try await store.saveChapter(draft, base: [], in: scope) },
            .init("Another module's") { try await store.saveChapter(draft, base: [], in: .init(moduleId: "class", book: 1, chapter: 1)) },
            .init("A draft brought back") {
                _ = try await store.recoverChapter(draft, base: [], in: .init(moduleId: "class", book: 1, chapter: 1), source: nil,
                                                   after: LampLibraryError.moduleNotFound("class"))
            },
            .init("An import") { _ = try await store.importNotes([.init(verseId: 1_001_002, content: "In")], into: "notes", named: "Study") },
            .init("An import into a new module") {
                _ = try await store.importNotes([.init(verseId: 1_001_002, content: "In")], into: "new", named: "New")
            },
            .init("Markdown") {
                _ = try await MarkdownConverter.importNotesFromMarkdown(
                    "## Genesis 1:2\nIn", moduleId: "notes", store: store, since: 0
                )
            },
            .init("Every note deleted") { try await store.reset(moduleId: "notes") },
            .init("Every note deleted from the list") { try await ModuleReset(module: mine, since: 0).perform(in: database, manager: manager) },
            .init("A choice of copy") { try await store.resolve(conflict, in: "notes", keeping: .keepBoth) },
            .init("A new module") { try await database.createNotesModule(fresh, since: 0) },
            .init("A new module from a form") { _ = try await NewModule(module: fresh, since: 0).perform(in: database, manager: manager) },
            .init("A rename") { try await database.updateNotesModule(module, since: 0) },
            .init("A rename in the list") { try await ModuleMetadataEdit(module: module, since: 0).save(module, in: database, manager: manager) },
        ]
    }

    /// The old rows stay as they are, for the move, and nothing is put in a
    /// library they haven't moved to.
    @MainActor func testEveryUseOfNotesYetToMoveIsRefusedAndChangesNothing() async throws {
        let store = try await unmoved(), database = store.database, door = database.personalWrites
        let manager = try XCTUnwrap(store.manager as? FixtureManager)
        let before = try frozen(store), kept = try files(of: store), count = door.count
        XCTAssertEqual(before.map(\.count), [2, 2, 0, 1, 0])
        XCTAssertNotNil(kept["/NoteMedia/notes/1001001/photo.jpg"] ?? nil)
        func untouched(_ what: String) throws {
            XCTAssertEqual(try frozen(store), before, what)
            XCTAssertEqual(try files(of: store), kept, what)
            XCTAssertEqual([door.count, door.insideCount, door.waitingCount], [count, 0, 0], what)
            XCTAssertEqual(manager.scheduled.withLock { $0 }, 0, what)
        }
        let verse = scope.verseId(1), image = UIImage(systemName: "photo")!, (json, ref, _) = try oldPicture(store)
        let uses = saves(store) + [
            .init("A chapter opened") { [scope] in _ = try await store.readChapter(scope) },
            .init("Its notes") { [scope] in _ = try await store.chapter(scope) },
            .init("A note") { _ = try await store.note(moduleId: "notes", verseId: verse, named: "old") },
            .init("Every note") { _ = try await store.all(moduleId: "notes") },
            .init("Another module's") { _ = try await store.all(moduleId: "class") },
            .init("An export") { _ = try await MarkdownConverter.exportNotesToMarkdown(moduleId: "notes", store: store) },
            .init("Publishing") { try await store.publish(moduleId: "notes") },
            .init("A picture's folder") { _ = try store.pictureFolder(moduleId: "notes", verseId: verse) },
            .init("A picture") { _ = try store.savePicture(image, moduleId: "notes", verseId: verse) },
            .init("Another module's picture") { _ = try store.savePicture(image, moduleId: "class", verseId: verse) },
            .init("A picture put in") { _ = try store.picturesAfterAdding(ref, to: json, moduleId: "notes", verseId: verse) },
            .init("Pictures moved") { try store.movePictures(moduleId: "notes", from: verse, to: verse + 1, mediaJson: json) },
            .init("Another module's moved") { try store.movePictures(moduleId: "class", from: verse, to: verse + 1) },
            .init("A module deleted") {
                try await ModuleDeletion(type: .notes, moduleID: "class", name: "Study").perform(in: database, source: nil)
            },
        ]
        for use in uses {
            await refused(use.what, use.act)
            try untouched(use.what)
        }
        XCTAssertTrue(store.pictures(json, moduleId: "notes", verseId: verse).isEmpty)
        XCTAssertEqual(store.searchTitle(moduleId: "personal-notes"), "My Notes")
        try untouched("What is drawn")
    }

    /// No conflict is offered that couldn't be settled, and there being none
    /// is no failure to print at every launch.
    @MainActor func testConflictsOfNotesYetToMoveAreNotListed() async throws {
        let store = try await unmoved(), manager = store.manager, before = try frozen(store)
        for asked in [true, false] {
            let list = try await store.conflicts(droppingSettled: asked)
            XCTAssertNil(list)
        }
        try await manager.reloadPendingModuleConflicts()
        XCTAssertEqual(manager.pendingConflicts.map(\.id), [])
        XCTAssertNil(manager.conflictModuleId)
        XCTAssertEqual(try frozen(store), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(at: store).path))

        try await UserModulesFixture.move([.notes], in: store.database)
        try await manager.reloadPendingModuleConflicts()
        XCTAssertEqual(manager.pendingConflicts.map(\.id), ["1001001"])
        XCTAssertEqual(manager.pendingConflicts.map(\.cloudEntry.content), ["Other"])
    }

    private func file(at store: NotesStore) -> URL {
        store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
    }

    /// While a wipe is under way a save waits for how it ends. One that would
    /// be refused in any case is refused then, not made to wait.
    @MainActor func testASaveOfNotesYetToMoveDoesNotWaitForAWipe() async throws {
        let store = try await unmoved(), door = store.database.personalWrites
        try await door.close()
        for save in saves(store) {
            var over = false
            let asked = Task { await refused(save.what, save.act); over = true }
            let deadline = Date().addingTimeInterval(5)
            while !over, door.waitingCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(door.waitingCount, 0, save.what)
            XCTAssertTrue(over, save.what)
            if !over { break }
            await asked.value
        }
        door.reopen()
    }

    /// What a try at moving them that didn't finish left in the library is not
    /// shown as notes, and the list of notes and highlights has the marks alone.
    func testNotesYetToMoveAreNotShownUntilTheyHave() async throws {
        let store = try await unmoved(), database = store.database, library = database.phone.library
        let before = try frozen(store)
        func listed(_ kind: LampNotesAndHighlights.Kind?, _ text: String = "") async throws -> [Int] {
            try await PhoneNotesAndHighlights.read(.init(kind: kind, text: text), after: nil, limit: 5, in: database).items.map(\.reference)
        }
        for kind in [nil, .note, .highlight] as [LampNotesAndHighlights.Kind?] {
            let references = try await listed(kind)
            XCTAssertEqual(references, [])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(at: store).path), "The list made a library to look in")

        try await library.setPersonalVerseNote(reference: 1_001_009, content: "Half a move")
        try await library.saveHighlightSet(.init(id: "set", name: "Creation", translationID: "DEMO"))
        try await library.saveVerseHighlight(inExistingSet: .init(
            setID: "set", reference: 1_001_003, startOffset: 0, endOffset: 3, color: HighlightColor.yellow.hex
        ))
        try database.write { try database.recordClaim(.highlights, in: $0) }
        for (kind, text, expected) in [(nil, "", [1_001_003]), (.note, "", []), (.highlight, "", [1_001_003]), (nil, "move", [])]
            as [(LampNotesAndHighlights.Kind?, String, [Int])] {
            let references = try await listed(kind, text)
            XCTAssertEqual(references, expected, "\(kind.map { "\($0)" } ?? "both") \(text)")
        }
        await refused("Half a move") { [scope] in _ = try await store.readChapter(scope) }

        // The next try clears that away, then moves them.
        try await library.erasePersonalData(kinds: [.notes], includingLedger: true, keepingModules: false)
        try await UserModulesFixture.move([.notes], in: database)
        for (kind, expected) in [(nil, [1_001_001, 1_001_001, 1_001_003]), (.note, [1_001_001, 1_001_001])]
            as [(LampNotesAndHighlights.Kind?, [Int])] {
            let references = try await listed(kind)
            XCTAssertEqual(references, expected)
        }
        let moved = try await store.chapter(scope)
        XCTAssertEqual(moved.map(\.content), ["old"])
        XCTAssertEqual(try frozen(store).dropLast(2), before.dropLast(2))
    }

    /// The editor opens on the next try once notes have moved.
    @MainActor func testAChapterOpensOnATryAfterNotesHaveMoved() async throws {
        let store = try await unmoved(), pane = NotesPane()
        var opened = await pane.loadNote(scope, store: store)
        XCTAssertFalse(opened)
        XCTAssertEqual(pane.loadFailure, notSetUp)
        XCTAssertNil(pane.load.scope)
        XCTAssertFalse(pane.canAdd(2, 2, in: scope))
        try await UserModulesFixture.move([.notes], in: store.database)
        opened = await pane.loadNote(scope, store: store)
        XCTAssertTrue(opened)
        XCTAssertNil(pane.stopped)
        XCTAssertEqual(pane.sections.map(\.content), ["old"])
        pane.sections[0].content = "Typed"
        await save(pane, to: store)
        XCTAssertFalse(pane.hasUnsavedNotes)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["Typed"])
    }

    /// A pane open as the store is started over, which takes the claims. Its
    /// words stay, to copy, and go nowhere.
    @MainActor func testWordsTypedInAKindNoLongerReadyStayToBeCopied() async throws {
        let store = try await moved(rows: [row("old")]), pane = NotesPane(), asked = Asked(pane)
        _ = await pane.loadNote(scope, store: store)
        try await Task.detached { try store.database.forceResetDatabase() }.value
        let before = try frozen(store)
        pane.sections[0].content = "Typed"
        await save(pane, to: store)
        XCTAssertEqual(pane.stopped, copyThenClose)
        XCTAssertEqual(pane.textToCopy, "Typed")
        XCTAssertTrue(pane.hasUnsavedNotes)
        pane.closed(store: store)
        try await asked.wait(for: 1, "closed")
        XCTAssertEqual(asked.texts, ["Typed"])
        XCTAssertEqual(asked.messages, [copyThenClose])
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["old"])
        XCTAssertEqual(try frozen(store), before)
    }

    /// The sheet a Markdown file is imported from stays, with why its new
    /// module wasn't made, and imports into nothing.
    @MainActor func testTheImportSheetSaysANewModuleWasRefused() async throws {
        let store = try await unmoved(), before = try frozen(store)
        var imported: [String] = []
        let shown = Hosted(MarkdownImportModuleSelectorView(
            markdownContent: "# My Notes", modules: [], onImport: { id, _ in imported.append(id) }, database: store.database
        ))
        defer { shown.close() }
        try await shown.eventually("the switch") { shown.find(UISwitch.self) != nil }
        let control = try XCTUnwrap(shown.find(UISwitch.self))
        control.setOn(true, animated: false)
        control.sendActions(for: .valueChanged)
        try await shown.eventually("the name") { shown.find(UITextField.self) != nil }
        let field = try XCTUnwrap(shown.find(UITextField.self))
        field.becomeFirstResponder()
        field.insertText("New")
        try await shown.press("Import")
        try await shown.eventually("why") { shown.says(notSetUp) }
        keepShot("import-refused", of: shown)
        XCTAssertEqual(imported, [])
        XCTAssertEqual(field.text, "New")
        XCTAssertEqual(try frozen(store), before)

        try await UserModulesFixture.move([.notes], in: store.database)
        try await shown.press("Import")
        try await shown.eventually("the module") { !imported.isEmpty }
        let made = try await store.database.phone.library.editableModules()
        XCTAssertEqual(made.map(\.name).sorted(), ["New", "Study"])
        XCTAssertEqual(imported, made.filter { $0.name == "New" }.map(\.id))
    }

    /// Each part of a note, as the library has it.
    func testEveryPartOfANoteIsReadFromTheLibrary() async throws {
        let store = try await claimedNotes()
        let media = #"[{"id":"photo","type":"image","filename":"photo.jpg","mimeType":"image/jpeg"}]"#
        try await store.database.phone.library.saveVerseNote(.init(
            id: "personal-notes:1001001", reference: 1_001_001, title: "Heading", content: "Words",
            verseReferences: [1_001_001, 1_001_002], footnotes: [.init(id: "one", kind: "f", content: "Aside")],
            mediaJSON: media, lastModified: Date(timeIntervalSince1970: 300)
        ), preserveLastModified: true)
        let notes = try await store.all(moduleId: "notes")
        let note = try XCTUnwrap(notes.first)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual([note.id, note.moduleId, note.title, note.content, note.mediaJson],
                       ["personal-notes:1001001", "notes", "Heading", "Words", media])
        XCTAssertEqual([note.verseId, note.lastModified], [1_001_001, 300])
        XCTAssertEqual(note.verseRefs, [1_001_001, 1_001_002])
        XCTAssertEqual(note.footnotes?.map { [$0.id, $0.type, $0.plainText] }, [["one", "f", "Aside"]])
    }

    // MARK: Notes refused as not set up yet

    private let notSetUp = "Lamp hasn’t finished setting up your notes. Close Lamp and open it again."
    private let copyThenClose = "Lamp hasn’t finished setting up your notes. Copy your text, then close Lamp and open it again."

    /// A store with a note on verse 1, whose reads and saves are refused for
    /// as long as `why` has a reason.
    @concurrent private func refusing() async throws -> (NotesStore, why: OSAllocatedUnfairLock<(any Error)?>) {
        var store = try await claimedNotes()
        try await store.saveChapter([.verse(1, content: "Here")], base: [], in: scope)
        let why = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        store.beforeRead = { if let error = why.withLock({ $0 }) { throw error } }
        store.beforeWrite = { if let error = why.withLock({ $0 }) { throw error } }
        return (store, why)
    }

    /// No chapter is open to write in, and it says why until a read works.
    @MainActor func testAReadRefusedBeforeNotesAreSetUpOpensNoEditor() async throws {
        let (store, why) = try await refusing(), pane = NotesPane()
        for (error, said) in [(ModuleDatabase.KindNotReady(kind: .notes) as any Error, notSetUp),
                              (CocoaError(.fileReadUnknown), "Couldn’t load notes.")] {
            why.withLock { $0 = error }
            let opened = await pane.loadNote(scope, store: store)
            XCTAssertFalse(opened)
            XCTAssertFalse(pane.isLoading)
            XCTAssertNil(pane.load.scope)
            XCTAssertEqual(pane.loadFailure, said)
            XCTAssertFalse(pane.canAdd(2, 2, in: scope))
            XCTAssertNil(pane.textToCopy)
            XCTAssertEqual(pane.stopped, said == notSetUp ? notSetUp : nil)
        }
        why.withLock { $0 = ModuleDatabase.KindNotReady(kind: .notes) }
        _ = await pane.loadNote(scope, store: store)
        why.withLock { $0 = nil }
        let opened = await pane.loadNote(scope, store: store)
        XCTAssertTrue(opened)
        XCTAssertNil(pane.stopped)
        XCTAssertFalse(pane.isReadOnly)
        XCTAssertEqual(pane.sections.map(\.content), ["Here"])
    }

    /// Words typed are never followed by "Close Lamp" alone, wherever the
    /// pane goes with them.
    @MainActor func testASaveRefusedBeforeNotesAreSetUpStopsThePaneAndKeepsItsWords() async throws {
        let (store, why) = try await refusing(), pane = await panel(on: store), asked = Asked(pane)
        why.withLock { $0 = ModuleDatabase.KindNotReady(kind: .notes) }
        let editor = pane.editing(pane.sections[0], store: store)
        editor.wrote("Typed")
        await save(pane, to: store)
        XCTAssertEqual(pane.stopped, copyThenClose)
        XCTAssertTrue(pane.isReadOnly)
        XCTAssertTrue(pane.hasUnsavedNotes)
        XCTAssertNil(pane.recovery)
        XCTAssertEqual(pane.textToCopy, "Typed")
        // The editor closes, and hands back its last words.
        editor.wrote("Typed last")
        XCTAssertEqual(pane.textToCopy, "Typed last")
        XCTAssertEqual(pane.stopped, copyThenClose)

        let next = NotesScope(moduleId: "notes", book: 1, chapter: 2)
        let moved = await pane.loadNote(next, store: store)
        XCTAssertFalse(moved)
        XCTAssertEqual(pane.load.scope, scope)
        XCTAssertEqual(pane.loadFailure, copyThenClose)
        XCTAssertEqual(pane.textToCopy, "Typed last")
        XCTAssertEqual(asked.texts, [], "On screen still")

        pane.closed(store: store)
        try await asked.wait(for: 1, "closed")
        XCTAssertEqual(asked.texts, ["Typed last"])
        XCTAssertEqual(asked.messages, [copyThenClose])
        XCTAssertEqual(pane.sections.map(\.content), ["Typed last"])

        why.withLock { $0 = nil }
        pane.appeared { _ in }
        let opened = await pane.loadNote(scope, store: store)
        XCTAssertTrue(opened)
        XCTAssertNil(pane.stopped)
        let rows = try await store.database.phone.library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["Typed last"])
    }

    /// Stopped by a picture or a move with nothing unsaved, the pane is handed
    /// the editor's last words after that, and holds them.
    @MainActor func testWordsHandedBackOnceThePaneIsStoppedAreUnsaved() async throws {
        let (store, why) = try await refusing(), pane = await panel(on: store), asked = Asked(pane)
        let error = ModuleDatabase.KindNotReady(kind: .notes)
        why.withLock { $0 = error }
        let editor = pane.editing(pane.sections[0], store: store)
        pane.refused(error, holdingText: false)
        editor.wrote("Here")
        XCTAssertFalse(pane.hasUnsavedNotes, "Nothing was typed")
        editor.wrote("Typed last")
        XCTAssertTrue(pane.hasUnsavedNotes)
        let moved = await pane.loadNote(NotesScope(moduleId: "notes", book: 1, chapter: 2), store: store)
        XCTAssertFalse(moved)
        XCTAssertEqual(pane.textToCopy, "Typed last")
        pane.closed(store: store)
        try await asked.wait(for: 1, "closed")
        XCTAssertEqual(asked.texts, ["Typed last"])
    }

    /// The same while another chapter is on its way, whether or not it comes.
    @MainActor func testWordsHandedBackWhileAStoppedPaneReadsAnotherChapterAreKept() async throws {
        for reads in [true, false] {
            let (fixture, why) = try await refusing(), gate = FirstWrite()
            var store = fixture
            let pane = await panel(on: store)
            let error = ModuleDatabase.KindNotReady(kind: .notes)
            let editor = pane.editing(pane.sections[0], store: store)
            pane.refused(error, holdingText: false)
            store.beforeWrite = { throw error }
            store.beforeRead = {
                await gate.hold()
                if !reads { throw error }
            }
            let next = NotesScope(moduleId: "notes", book: 1, chapter: 2)
            let loading = Task { await pane.loadNote(next, store: store) }
            for await _ in gate.started.stream { break }
            editor.wrote("Typed last")
            await gate.release()
            let moved = await loading.value
            XCTAssertFalse(moved)
            XCTAssertEqual(pane.load.scope, scope)
            XCTAssertEqual(pane.textToCopy, "Typed last")
            XCTAssertTrue(pane.hasUnsavedNotes)

            why.withLock { $0 = nil }
            let went = await pane.loadNote(next, store: fixture)
            XCTAssertTrue(went)
            XCTAssertFalse(pane.hasUnsavedNotes)
            let rows = try await store.database.phone.library.verseNotes()
            XCTAssertEqual(rows.map(\.content), ["Typed last"])
        }
    }

    /// With nowhere to import to, no file is asked for.
    @MainActor func testTheImportSheetSaysNotesAreNotSetUpBeforeAFileIsChosen() async throws {
        let shown = Hosted(ImportModuleSheet(modules: [], database: try await unmoved().database))
        defer { shown.close() }
        try await shown.tap("Import Notes from Markdown, Import verse-linked study notes")
        try await shown.eventually("why") { shown.alert?.message == notSetUp && shown.alert?.isBeingPresented == false }
        keepShot("import-nowhere", of: shown)
    }

    /// Nothing was typed, so there is nothing to copy, until there is.
    @MainActor func testADeletionRefusedBeforeNotesAreSetUpAsksForNothingToBeCopied() async throws {
        let (store, why) = try await refusing(), pane = await panel(on: store), asked = Asked(pane)
        let held = pane.editing(.verse(4, content: ""), store: store)
        why.withLock { $0 = ModuleDatabase.KindNotReady(kind: .notes) }
        pane.deleteSection(at: 0)
        await save(pane, to: store)
        XCTAssertEqual(pane.stopped, notSetUp)
        XCTAssertNil(pane.textToCopy)
        // An editor whose note isn't here hands back its last words.
        held.wrote("Late")
        await pane.waitForSaves()
        XCTAssertEqual(asked.texts, ["Late"])
        XCTAssertEqual(asked.messages, [copyThenClose])
        XCTAssertEqual(pane.stopped, copyThenClose)
        asked.copied[0]()
        XCTAssertEqual(pane.stopped, notSetUp)

        why.withLock { $0 = nil }
        await save(pane, to: store)
        XCTAssertNil(pane.stopped, "A save that works says they are set up")
        let rows = try await store.database.phone.library.verseNotes()
        XCTAssertEqual(rows.map(\.content), [])
    }

    /// The panel itself, with pictures of what it shows.
    @MainActor func testThePanelSaysNotesAreNotSetUpYet() async throws {
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        tools.mode = .notes
        let (store, why) = try await refusing()
        let reader = Reader(store, tools: tools), pane = reader.pane
        reader.module = "notes"
        why.withLock { $0 = ModuleDatabase.KindNotReady(kind: .notes) }
        let shown = Hosted(ReaderView(reader: reader))
        defer { shown.close() }
        try await shown.eventually("why") { shown.says(notSetUp) }
        XCTAssertFalse(shown.says("Copy Text"))
        XCTAssertNil(pane.load.scope)
        keepShot("notes-not-set-up", of: shown)
        why.withLock { $0 = nil }
        try await shown.tap("Retry")
        try await shown.eventually("the notes") { pane.load.scope == scope && !shown.says(notSetUp) }
        XCTAssertEqual(pane.sections.map(\.content), ["Here"])

        why.withLock { $0 = ModuleDatabase.KindNotReady(kind: .notes) }
        pane.editing(pane.sections[0], store: store).wrote("The words typed last")
        try await shown.eventually("the sentence") { shown.says(copyThenClose) }
        for place in ["here", "in another chapter"] {
            UIPasteboard.general.string = ""
            try await shown.tap("Copy Text")
            try await shown.eventually("the copy, \(place)") { UIPasteboard.general.string == "The words typed last" }
            keepShot("notes-refused-\(place.last ?? "-")", of: shown)
            guard reader.chapter == 1 else { break }
            reader.chapter = 2
            try await shown.eventually("the other chapter") { !pane.isLoading && shown.says("Retry") }
            XCTAssertTrue(shown.says(copyThenClose))
        }
        XCTAssertNil(shown.alertOverAll)

        why.withLock { $0 = nil }
        try await shown.tap("Retry")
        try await shown.eventually("the chapter asked for") { pane.load.scope?.chapter == 2 }
        XCTAssertNil(pane.stopped)
        let rows = try await store.database.phone.library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["The words typed last"])
    }

    /// A pass takes the note from the library, then says that notes changed.
    @MainActor func testTheOpenPanelLetsGoOfANoteAnotherDeviceDeleted() async throws {
        for typed in ["", "in another note", "in the note itself"] {
            let suite = TemporaryDefaults()
            defer { withExtendedLifetime(suite) {} }
            let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            tools.mode = .notes
            let store = try await claimedNotes(), library = store.database.phone.library
            for (verse, words) in [(1, "Gone"), (2, "Kept")] {
                _ = try await library.setPersonalVerseNote(reference: scope.verseId(verse), content: words)
            }
            try await store.database.phone.refreshEditableNotes()
            var watched = store
            let reads = OSAllocatedUnfairLock(initialState: 0)
            watched.beforeRead = { reads.withLock { $0 += 1 } }
            let reader = Reader(watched, tools: tools), pane = reader.pane
            reader.module = "notes"
            pane.debounce = { try await Task.sleep(for: .seconds(60)) }
            let shown = Hosted(ReaderView(reader: reader))
            defer { shown.close() }
            try await shown.eventually("the notes") {
                pane.sections.map(\.content) == ["Gone", "Kept"] && !pane.modules.isEmpty
            }
            if !typed.isEmpty {
                pane.sections[typed == "in another note" ? 1 : 0].content += " and more"
                pane.scheduleSave(store: store)
            }
            let before = pane.sections.map(\.content)

            var ledger = LampPersonalDeletionLedger()
            ledger.recordDeletion(.note, "personal-notes:\(scope.verseId(1))", at: ModuleDatabase.nowMilliseconds() + 1_000)
            try await library.mergePersonalDeletionLedger(ledger)
            try await library.applyPersonalDeletionLedger()
            let left = try await store.readChapter(scope)
            XCTAssertEqual(left.sections.map(\.content), ["Kept"], typed)
            // In the picker once the panel has taken the notice up.
            _ = try await library.createEditableModule(kind: .notes, name: "Study", id: "study")
            try await store.database.phone.refreshEditableNotes()
            let read = reads.withLock { $0 }
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                                            userInfo: [LibraryModulesChange.typesKey: Set([ModuleType.notes])])
            if !typed.isEmpty {
                try await shown.eventually("the notice taken up, \(typed)") { pane.modules.contains { $0.id == "study" } }
                // As long as the panel's own read would take, had it begun one.
                _ = try await store.readChapter(scope)
                XCTAssertEqual(reads.withLock { $0 }, read, "Read under words not saved yet, \(typed)")
                XCTAssertEqual(pane.sections.map(\.content), before, "Words not saved yet stay, \(typed)")
                pane.flushNotes(store: store)
            }
            let after = switch typed {
            case "": ["Kept"]
            case "in another note": ["Kept and more"]
            default: ["Gone and more", "Kept"]
            }
            try await shown.eventually("the notes left, \(typed)") { pane.sections.map(\.content) == after && !pane.holdsNotes }
            let stored = try await store.readChapter(scope)
            XCTAssertEqual(stored.sections.map(\.content), after, typed)
        }
    }

    // MARK: Links that wait for notes

    /// A plan over the reader, with the notes of `panes` on it, and a link
    /// to Search waiting for them.
    @MainActor private final class Waiting {
        let nav = AppNavigator.seeing()
        private(set) var told = 0
        private(set) var asked: [Asked] = []
        /// How often notes were let go of, and still were a turn later: a
        /// save that is due ends as the one that is made begins.
        private(set) var releases = 0
        private var isUnsaved = false
        private let position: AppNavigator.Position
        init(_ panes: NotesPane...) {
            var position = AppNavigator.Position(nav)
            position.page = .plans
            self.position = position
            nav.tell = { [weak self] answered in self?.told += 1; answered(true) }
            nav.open(.passage(.init(verseID: 1_001_001)))
            nav.open(.plans)
            for pane in panes { show(pane) }
        }
        func show(_ pane: NotesPane) {
            asked.append(Asked(pane) { [weak self, nav, position, form = pane.form] in
                self?.isUnsaved = $0
                if !$0 { Task { if self?.isUnsaved == false { self?.releases += 1 } } }
                nav.note(form, isUnsaved: $0, isSaving: $1, at: position)
            })
        }
        /// Whether it has opened, a few looks later.
        func opens() async -> Bool {
            await nav.looksAgain(3)
            return nav.path.last == .search
        }
        func toOpen(_ what: String, line: UInt = #line) async throws {
            let deadline = Date().addingTimeInterval(10)
            while await !opens(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(nav.path.last, .search, what, line: line)
        }
    }

    /// While a try is to come it waits and nothing is said. Once asked, the
    /// person is to answer, and it waits for that, whatever the answer.
    @MainActor func testALinkWaitsForNotesUntilTheyAreStoredOrAnsweredFor() async throws {
        for way in ["stored", "discarded", "copied"] {
            let (pane, failing, fails) = try await failingPanel()
            var store = failing
            let isHeld = OSAllocatedUnfairLock(initialState: true)
            store.beforeWrite = {
                while isHeld.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                if fails.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
            }
            let link = Waiting(pane), asked = link.asked[0]
            type("Kept", in: pane, to: store)
            link.nav.open(.search)
            var opens = await link.opens()
            XCTAssertFalse(opens, "A save is due, \(way)")
            pane.flushNotes(store: store)
            opens = await link.opens()
            XCTAssertFalse(opens, "A save is under way, \(way)")
            pane.closed(store: store)
            opens = await link.opens()
            XCTAssertFalse(opens, "A try is to come, \(way)")
            XCTAssertEqual(link.told, 0, way)
            if way == "stored" { fails.withLock { $0 = false } }
            isHeld.withLock { $0 = false }
            if way == "stored" {
                await pane.waitForSaves()
            } else {
                try await asked.wait(for: 1, way)
                await pane.waitForSaves()
                opens = await link.opens()
                XCTAssertFalse(opens, "The question is to be answered, \(way)")
                XCTAssertEqual(link.releases, 0, "Let go of between tries, \(way)")
                XCTAssertEqual(link.told, 1, way)
                if way == "copied" {
                    asked.copied[0]()
                } else {
                    asked.discard[0]()
                    opens = await link.opens()
                    XCTAssertFalse(opens, "The words are still being dropped")
                }
                await pane.waitForSaves()
            }
            try await link.toOpen(way)
            XCTAssertEqual(link.told, way == "stored" ? 0 : 1, way)
            XCTAssertEqual(pane.sections.map(\.content), [way == "discarded" ? "Here" : "Kept"], way)
        }
    }

    /// The panel shown again before its save ends has no other try to come,
    /// and the words on screen: the link waits only for that save.
    @MainActor func testALinkWaitsNoLongerThanTheSaveOfNotesShownAgain() async throws {
        for isStored in [true, false] {
            let (pane, failing, fails) = try await failingPanel()
            var store = failing
            let isHeld = OSAllocatedUnfairLock(initialState: true)
            store.beforeWrite = {
                while isHeld.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                if fails.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) }
            }
            let link = Waiting(pane)
            type("Kept", in: pane, to: store)
            pane.flushNotes(store: store)
            pane.closed(store: store)
            link.show(pane)
            link.nav.open(.search)
            var opens = await link.opens()
            XCTAssertFalse(opens, "stored \(isStored)")
            XCTAssertEqual(link.told, 0)
            fails.withLock { $0 = !isStored }
            isHeld.withLock { $0 = false }
            await pane.waitForSaves()
            opens = await link.opens()
            XCTAssertEqual(opens, isStored)
            XCTAssertEqual(link.told, isStored ? 0 : 1)
            XCTAssertEqual(link.asked.flatMap(\.texts), [])
        }
    }

    /// The panel is open, so the words are there to save again or copy.
    @MainActor func testALinkIsToldOfNotesOnScreenThatCouldNotBeSaved() async throws {
        let (pane, store, fails) = try await failingPanel(), link = Waiting(pane)
        type("Kept", in: pane, to: store)
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        link.nav.open(.search)
        let opens = await link.opens()
        XCTAssertFalse(opens)
        XCTAssertEqual(link.told, 1)
        XCTAssertEqual(link.asked[0].texts, [])
        fails.withLock { $0 = false }
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        try await link.toOpen("They are stored")
    }

    /// An editor's last words, kept while the deletion of their module can
    /// still fail.
    @MainActor func testALinkWaitsForWordsKeptForADeletionUnderWay() async throws {
        let (pane, store) = try await openStudy()
        let link = Waiting(pane), held = pane.load.savedSections[0]
        store.database.beginModuleDeletion("class")
        try await store.database.phone.library.deleteEditableModule(id: "class")
        await pane.save(in: installedScope, store: store, lateEdit: (held, "Late"), heldSource: pane.load.source,
                        since: pane.load.since).value
        XCTAssertEqual(pane.pendingEditorEdits.map(\.content), ["Late"])
        XCTAssertFalse(pane.hasUnsavedNotes)
        link.nav.open(.search)
        let opens = await link.opens()
        XCTAssertFalse(opens)
        store.database.finishModuleDeletion("class", succeeded: false)
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        XCTAssertEqual(link.asked[0].texts, [])
        try await link.toOpen("They are stored")
    }

    @MainActor func testALinkWaitsForTheQuestionsOfEveryPanel() async throws {
        for first in [0, 1] {
            let (a, storeA, _) = try await failingPanel(), (b, storeB, _) = try await failingPanel(), link = Waiting(a, b)
            for (pane, store) in [(a, storeA), (b, storeB)] {
                type("Kept", in: pane, to: store)
                pane.closed(store: store)
            }
            for asked in link.asked { try await asked.wait(for: 1, "its question") }
            link.nav.open(.search)
            for (answered, index) in [first, 1 - first].enumerated() {
                let opens = await link.opens()
                XCTAssertFalse(opens, "\(answered) answered")
                link.asked[index].discard[0]()
                await a.waitForSaves()
                await b.waitForSaves()
            }
            try await link.toOpen("Both are answered")
        }
    }

    /// Back asks nothing, and a link after it waits for nothing. The words
    /// are still tried again, and asked about.
    @MainActor func testNotesLeftByGoingBackAreStillAskedAbout() async throws {
        let (pane, store, _) = try await failingPanel(), link = Waiting(pane)
        type("Kept", in: pane, to: store)
        pane.flushNotes(store: store)
        link.nav.stack = Array(link.nav.path.dropLast())
        pane.closed(store: store)
        link.nav.open(.search)
        XCTAssertEqual(link.nav.path.last, .search)
        try await link.asked[0].wait(for: 1, "the question")
        XCTAssertEqual(link.asked[0].texts, ["Kept"])
    }

    /// Nothing but the question has the pane by then.
    @MainActor func testAQuestionKeepsItsNotesUntilItIsAnsweredOrTheyAreWiped() async throws {
        @MainActor func ask() async throws -> (() -> NotesPane?, NotesStore) {
            let (pane, store, _) = try await failingPanel(), door = store.database.personalWrites
            pane.appeared { $0.ask(through: door) }
            type("Kept", in: pane, to: store)
            pane.closed(store: store)
            await pane.waitForSaves()
            return ({ [weak pane] in pane }, store)
        }
        let shown = Hosted(Text("Under"))
        defer { shown.close() }
        for way in ["Copy Text", "Discard", "wiped"] {
            UIPasteboard.general.string = ""
            let (pane, store) = try await ask()
            try await shown.eventually("the question, \(way)") { shown.alertOverAll != nil }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(pane()?.sections.map(\.content), ["Kept"], way)
            if way == "wiped" {
                store.database.personalWrites.commit()
                NotificationCenter.default.post(name: .personalDataWiped, object: store.database)
                try await shown.eventually("the pane to go, \(way)") { pane() == nil }
                XCTAssertNotNil(shown.alertOverAll)
            }
            try await shown.choose(way == "wiped" ? "Copy Text" : way)
            try await shown.eventually("the pane to go, \(way)") { pane() == nil }
            XCTAssertEqual(UIPasteboard.general.string ?? "", way == "Copy Text" ? "Kept" : "", way)
        }
    }

    /// The panel itself, on a page a link takes: a save due in a minute is
    /// made at once, and one that fails is asked about over everything.
    @MainActor func testALinkTakesTheReadersPageOnceItsNotesAreSettled() async throws {
        for isStored in [true, false] {
            let suite = TemporaryDefaults()
            defer { withExtendedLifetime(suite) {} }
            let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            tools.mode = .notes
            let (_, store, fails) = try await failingPanel()
            if isStored { fails.withLock { $0 = false } }
            let reader = Reader(store, tools: tools), pane = reader.pane, nav = AppNavigator()
            reader.module = scope.moduleId
            pane.debounce = { try await Task.sleep(for: .seconds(60)) }
            var told = 0
            nav.tell = { answered in told += 1; answered(true) }
            let shown = Hosted(ReaderView(reader: reader).navigates(with: nav))
            defer { shown.close() }
            try await shown.eventually("the notes") { pane.load.scope == scope && nav.look()?.levels.count == 1 }
            nav.open(.plans)
            type("Kept", in: pane, to: store)
            nav.open(.search)
            XCTAssertEqual(nav.path, [.plans])
            if isStored {
                try await shown.eventually("the link") { nav.path.last == .search }
                XCTAssertEqual(told, 0)
            } else {
                try await shown.eventually("the notice") { told == 1 }
                reader.isOpen = false
                try await shown.eventually("the question") { shown.alertOverAll != nil }
                // The words are asked about by now, and no link stores them.
                fails.withLock { $0 = false }
                nav.open(.search)
                try await Task.sleep(for: .seconds(1))
                XCTAssertEqual(nav.path, [.plans])
                XCTAssertEqual(told, 1, "The question is up")
                try await shown.choose("Discard")
                try await shown.eventually("the link") { nav.path.last == .search }
                XCTAssertEqual(told, 1)
            }
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, [isStored ? "1 Kept" : "1 Here"])
        }
    }

    // MARK: Words the reader discards

    /// A panel on "Here" at verse 1, whose saves fail until told otherwise.
    @MainActor private func failingPanel() async throws -> (NotesPane, NotesStore, fails: OSAllocatedUnfairLock<Bool>) {
        var store = try await claimedNotes()
        try await store.saveChapter([.verse(1, content: "Here")], base: [], in: scope)
        let fails = OSAllocatedUnfairLock(initialState: true)
        store.beforeWrite = { if fails.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) } }
        return (await panel(on: store), store, fails)
    }

    private func stored(in store: NotesStore) async throws -> [String] {
        try await store.all(moduleId: scope.moduleId).map { "\($0.verseId % 1_000) \($0.content)" }.sorted()
    }

    /// The panel shown again, or another opened there, once saves work.
    @MainActor private func reopen(_ pane: NotesPane, another: Bool, on store: NotesStore) async throws -> [String] {
        if another { return await panel(on: store).sections.map(\.content) }
        pane.appeared { _ in }
        let loaded = await pane.loadNote(scope, store: store)
        XCTAssertTrue(loaded)
        return pane.sections.map(\.content)
    }

    /// Neither as the chapter is opened again, nor from an editor that hands
    /// them back late, which asks no more about them.
    @MainActor func testWordsDiscardedAreNeverStored() async throws {
        for (another, late) in [(false, false), (true, false), (false, true), (true, true)] {
            let name = "another \(another), late \(late)"
            let (pane, store, fails) = try await failingPanel()
            let asked = Asked(pane)
            pane.sections.append(.verse(4, content: ""))
            let editors = pane.sections.map { pane.editing($0, store: store) }
            editors[0].wrote("Kept")
            editors[1].wrote("Four")
            pane.closed(store: store)
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts, ["v. 1\n\nKept\n\nv. 4\n\nFour"], name)
            asked.discard[0]()
            await pane.waitForSaves()
            XCTAssertEqual(pane.sections.map(\.content), ["Here"], name)
            XCTAssertFalse(pane.hasUnsavedNotes, name)
            if late {
                editors[0].wrote("Kept")
                editors[1].wrote("Four")
                await pane.waitForSaves()
                XCTAssertEqual(asked.texts.count, 1, name)
            }
            fails.withLock { $0 = false }
            if late {
                editors[0].wrote("Kept")
                editors[1].wrote("Four")
                await pane.waitForSaves()
            }
            let shown = try await reopen(pane, another: another, on: store)
            XCTAssertEqual(shown, ["Here"], name)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, ["1 Here"], name)
        }
    }

    /// Each answer is for the words its question showed.
    @MainActor func testNewerWordsThanThoseDiscardedAreKept() async throws {
        for (answered, kept) in [([0], ["1 Kept and more", "4 Four"]), ([1], ["1 Here", "4 Four"]), ([0, 2], ["1 Kept and more"])] {
            let (pane, store, fails) = try await failingPanel()
            let asked = Asked(pane)
            pane.sections.append(.verse(4, content: ""))
            let editors = pane.sections.map { pane.editing($0, store: store) }
            editors[0].wrote("Kept")
            pane.closed(store: store)
            await pane.waitForSaves()
            editors[0].wrote("Kept and more")
            await pane.waitForSaves()
            editors[1].wrote("Four")
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts, ["Kept", "Kept and more", "Four"])
            for question in answered { asked.discard[question]() }
            fails.withLock { $0 = false }
            _ = try await reopen(pane, another: true, on: store)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, kept, "\(answered)")
        }
    }

    /// Until the question is answered another panel there saves the words it
    /// asks about. Discarded then, what is stored stays.
    @MainActor func testAnotherPanelSavesTheWordsStillAskedAbout() async throws {
        let (pane, store, fails) = try await failingPanel()
        let asked = Asked(pane)
        type("Kept", in: pane, to: store)
        pane.closed(store: store)
        await pane.waitForSaves()
        let early = try await reopen(pane, another: true, on: store)
        XCTAssertEqual(early, ["Here"], "Saves fail still")
        XCTAssertEqual(asked.texts, ["Kept"])
        fails.withLock { $0 = false }
        let shown = try await reopen(pane, another: true, on: store)
        XCTAssertEqual(shown, ["Kept"])
        asked.discard[0]()
        await pane.waitForSaves()
        // Stored, changed, and typed again: no longer what was asked about.
        let editor = pane.editing(pane.sections[0], store: store)
        for words in ["Other", "Kept"] {
            editor.wrote(words)
            await pane.waitForSaves()
        }
        let rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Kept"])
    }

    /// With the notes read again first, or only shown again, before the answer
    /// or after it.
    @MainActor func testWordsDiscardedAndTypedAgainAreAskedAboutAgain() async throws {
        for (isRead, isShownFirst) in [(true, false), (false, false), (false, true)] {
            let name = "read \(isRead), shown first \(isShownFirst)"
            let (pane, store, fails) = try await failingPanel()
            let first = Asked(pane)
            type("Kept", in: pane, to: store)
            pane.closed(store: store)
            await pane.waitForSaves()
            var again = isShownFirst ? Asked(pane) : first
            first.discard[0]()
            await pane.waitForSaves()
            XCTAssertEqual(pane.sections.map(\.content), ["Here"], name)
            if !isShownFirst { again = Asked(pane) }
            if isRead {
                let loaded = await pane.loadNote(scope, store: store)
                XCTAssertTrue(loaded)
            }
            type("Kept", in: pane, to: store)
            pane.closed(store: store)
            await pane.waitForSaves()
            pane.flushNotes(store: store)
            await pane.waitForSaves()
            XCTAssertEqual(again.texts, ["Kept"], name)
            XCTAssertEqual(first.texts, ["Kept"])
            // The first question's answer isn't this one's.
            first.discard[0]()
            fails.withLock { $0 = false }
            _ = try await reopen(pane, another: true, on: store)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, ["1 Kept"], name)
        }
    }

    /// Answered with that save not yet over, or a while later, by when saves
    /// work again.
    @MainActor func testWordsDiscardedAsASaveFailsAreNotTriedAgain() async throws {
        for (isUnderWay, isAtOnce) in [(true, true), (true, false), (false, true), (false, false)] {
            let name = "under way \(isUnderWay), at once \(isAtOnce)"
            let (pane, store, fails) = try await failingPanel()
            let asked = Asked(pane)
            asked.discardsAtOnce = isAtOnce
            type("Kept", in: pane, to: store)
            if isUnderWay { pane.flushNotes(store: store) }
            pane.closed(store: store)
            try await asked.wait(for: 1, "the save, \(name)")
            fails.withLock { $0 = false }
            try await Task.sleep(for: .milliseconds(300))
            if !isAtOnce { asked.discard[0]() }
            await pane.waitForSaves()
            XCTAssertFalse(pane.hasUnsavedNotes, name)
            XCTAssertEqual(pane.sections.map(\.content), ["Here"], name)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, ["1 Here"], name)
            XCTAssertEqual(asked.texts, ["Kept"], name)
        }
    }

    /// Another panel can have them tried again under the question. Stored by
    /// that try they stay; if it fails they go, with no second question.
    @MainActor func testWordsDiscardedDuringAnotherTry() async throws {
        for isStored in [true, false] {
            let (pane, store, _) = try await failingPanel()
            let asked = Asked(pane)
            type("Kept", in: pane, to: store)
            pane.closed(store: store)
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts, ["Kept"])
            let state = OSAllocatedUnfairLock(initialState: (isUnderWay: false, isHeld: true))
            var slow = store
            slow.beforeWrite = {
                state.withLock { $0.isUnderWay = true }
                while state.withLock({ $0.isHeld }) { try await Task.sleep(for: .milliseconds(10)) }
                if !isStored { throw CocoaError(.fileWriteUnknown) }
            }
            pane.flushNotes(store: slow)
            let deadline = Date().addingTimeInterval(60)
            while !state.withLock({ $0.isUnderWay }), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            asked.discard[0]()
            state.withLock { $0.isHeld = false }
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts, ["Kept"])
            XCTAssertFalse(pane.hasUnsavedNotes)
            XCTAssertEqual(pane.sections.map(\.content), [isStored ? "Kept" : "Here"])
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, [isStored ? "1 Kept" : "1 Here"])
        }
    }

    /// A note is stored at its first verse alone, so one whose verses take in
    /// another's leaves that one its place.
    @MainActor func testANoteDiscardedBesideOneOverItsVersesIsLetGo() async throws {
        for index in [0, 1] {
            var store = try await claimedNotes()
            try await store.saveChapter(
                [.verseRange(start: 3, end: 7, content: "Range"), .verse(5, content: "Five")], base: [], in: scope
            )
            let fails = OSAllocatedUnfairLock(initialState: true)
            store.beforeWrite = { if fails.withLock({ $0 }) { throw CocoaError(.fileWriteUnknown) } }
            let pane = await panel(on: store), asked = Asked(pane)
            XCTAssertEqual(pane.sections.map(\.content), ["Range", "Five"])
            pane.editing(pane.sections[index], store: store).wrote("Kept")
            pane.closed(store: store)
            await pane.waitForSaves()
            asked.discard[0]()
            await pane.waitForSaves()
            XCTAssertEqual(pane.sections.map(\.content), ["Range", "Five"])
            XCTAssertFalse(pane.hasUnsavedNotes)
            fails.withLock { $0 = false }
            _ = try await reopen(pane, another: true, on: store)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, ["3 Range", "5 Five"])
        }
    }

    /// Its save waits for another window's when they are discarded.
    @MainActor func testASaveAlreadyWaitingLeavesOutWordsDiscarded() async throws {
        let (pane, store, fails) = try await failingPanel()
        let window = await panel(on: store), asked = Asked(pane)
        type("Kept", in: pane, to: store)
        pane.closed(store: store)
        await pane.waitForSaves()
        let isHeld = OSAllocatedUnfairLock(initialState: true)
        var slow = store
        slow.beforeWrite = { while isHeld.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) } }
        window.sections.append(.verse(4, content: "Four"))
        window.scheduleSave(store: slow)
        window.flushNotes(store: slow)
        fails.withLock { $0 = false }
        pane.flushNotes(store: store)
        asked.discard[0]()
        isHeld.withLock { $0 = false }
        await window.waitForSaves()
        await pane.waitForSaves()
        let rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Here", "4 Four"])
    }

    /// Changed by a sync since it was read, or since the question, a note
    /// discarded here shows as it is stored now. Nothing older goes over it.
    @MainActor func testANoteChangedElsewhereStaysSoAfterADiscard() async throws {
        for more in [false, true] {
            let (pane, store, fails) = try await failingPanel()
            let asked = Asked(pane)
            pane.sections.append(.verse(4, content: ""))
            let editors = pane.sections.map { pane.editing($0, store: store) }
            editors[0].wrote("Kept")
            pane.closed(store: store)
            await pane.waitForSaves()
            if more {
                editors[1].wrote("Four")
                await pane.waitForSaves()
            }
            fails.withLock { $0 = false }
            try await store.saveChapter([.verse(1, content: "Newer")], base: [.verse(1, content: "Here")], in: scope)
            asked.discard[0]()
            await pane.waitForSaves()
            let expected = ["Newer"] + (more ? ["Four"] : [])
            let shown = try await reopen(pane, another: false, on: store)
            XCTAssertEqual(shown, expected)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, ["1 Newer"] + (more ? ["4 Four"] : []))
        }
    }

    /// What can't be read isn't empty: the words stay, and are saved once
    /// that works.
    @MainActor func testWordsDiscardedStayWhereTheStoreCannotBeRead() async throws {
        let (pane, plain, fails) = try await failingPanel()
        var store = plain
        let unreadable = OSAllocatedUnfairLock(initialState: false)
        store.beforeRead = { if unreadable.withLock({ $0 }) { throw CocoaError(.fileReadUnknown) } }
        let asked = Asked(pane)
        type("Kept", in: pane, to: store)
        pane.closed(store: store)
        await pane.waitForSaves()
        unreadable.withLock { $0 = true }
        asked.discard[0]()
        await pane.waitForSaves()
        XCTAssertEqual(pane.sections.map(\.content), ["Kept"])
        XCTAssertTrue(pane.hasUnsavedNotes)
        // Asked about again, as nothing came of the answer.
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        XCTAssertEqual(asked.texts, ["Kept", "Kept"])
        unreadable.withLock { $0 = false }
        fails.withLock { $0 = false }
        _ = try await reopen(pane, another: true, on: store)
        let rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Kept"])
    }

    /// The last words of a chapter that has left the panel, handed back twice.
    @MainActor func testLateWordsDiscardedAreNotStoredWhenHandedBackAgain() async throws {
        let (pane, store, fails) = try await failingPanel()
        let asked = Asked(pane), editor = pane.editing(pane.sections[0], store: store)
        let left = await pane.loadNote(NotesScope(moduleId: "notes", book: 1, chapter: 2), store: store)
        XCTAssertTrue(left)
        editor.wrote("Kept")
        await pane.waitForSaves()
        XCTAssertEqual(asked.texts, ["Kept"])
        asked.discard[0]()
        await pane.waitForSaves()
        fails.withLock { $0 = false }
        editor.wrote("Kept")
        await pane.waitForSaves()
        var rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Here"])
        editor.wrote("Kept and more")
        await pane.waitForSaves()
        rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Kept and more"])
    }

    /// The answer was for words typed there before, not for these.
    @MainActor func testLateWordsDiscardedAreAskedAboutOnceTypedAgainThere() async throws {
        let (pane, store, _) = try await failingPanel()
        let asked = Asked(pane), editor = pane.editing(pane.sections[0], store: store)
        let left = await pane.loadNote(NotesScope(moduleId: "notes", book: 1, chapter: 2), store: store)
        XCTAssertTrue(left)
        editor.wrote("Kept")
        await pane.waitForSaves()
        asked.discard[0]()
        await pane.waitForSaves()
        let back = await pane.loadNote(scope, store: store)
        XCTAssertTrue(back)
        type("Kept", in: pane, to: store)
        pane.closed(store: store)
        await pane.waitForSaves()
        XCTAssertEqual(asked.texts, ["Kept", "Kept"])
        XCTAssertEqual(pane.sections.map(\.content), ["Kept"])
    }

    /// Words copied, not let go, are the reader's own to save. Shown again
    /// with their module gone, the panel has nowhere to, and has asked.
    @MainActor func testWordsCopiedAreNotAskedAboutAgain() async throws {
        let (pane, store) = try await openStudy()
        let asked = Asked(pane)
        try await deleteStudy(in: store)
        pane.scheduleSave(store: store)
        pane.closed(store: store)
        try await asked.wait(for: 1, "closed")
        await pane.waitForSaves()
        let again = Asked(pane)
        let left = await pane.loadNote(scope, store: store)
        XCTAssertTrue(left)
        XCTAssertEqual(again.texts, [])
        XCTAssertEqual(asked.texts, ["Draft"])
    }

    /// A note given other verses is back at its own, as it is stored. Newer
    /// words there would take its row, so then nothing is let go.
    @MainActor func testAMovedNoteDiscardedIsBackWhereItWas() async throws {
        for newer in [false, true] {
            let (pane, store, fails) = try await failingPanel()
            let asked = Asked(pane)
            pane.sections = [pane.sections[0].changingVerses(start: 3, end: 3)]
            pane.scheduleSave(store: store)
            pane.closed(store: store)
            await pane.waitForSaves()
            XCTAssertEqual(asked.texts, ["Here"])
            if newer { pane.sections.insert(.verse(1, content: "Newer"), at: 0) }
            asked.discard[0]()
            if newer {
                // Nothing came of the answer, so they are asked about again.
                pane.flushNotes(store: store)
                await pane.waitForSaves()
                XCTAssertEqual(asked.texts, ["Here", "v. 1\n\nNewer\n\nv. 3\n\nHere"])
            }
            fails.withLock { $0 = false }
            _ = try await reopen(pane, another: true, on: store)
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, newer ? ["1 Newer", "3 Here"] : ["1 Here"])
        }
    }

    /// A note deleted, then back because the one put in its place was
    /// discarded, takes what is typed in it.
    @MainActor func testADeletedNoteThatComesBackCanBeTypedIn() async throws {
        let (pane, store, fails) = try await failingPanel()
        let asked = Asked(pane), first = pane.sections[0].identity
        XCTAssertTrue(pane.delete(.init(scope: scope, sectionID: "v1")))
        XCTAssertEqual(pane.addSection(1, 1, in: scope), "v1")
        func note() throws -> Int { try XCTUnwrap(pane.sections.firstIndex { $0.id == "v1" }) }
        pane.sections[try note()].content = "New"
        pane.scheduleSave(store: store)
        pane.closed(store: store)
        await pane.waitForSaves()
        XCTAssertEqual(asked.texts, ["New"])
        asked.discard[0]()
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        XCTAssertEqual(pane.sections[try note()].content, "Here")
        XCTAssertNotEqual(pane.sections[try note()].identity, first)
        fails.withLock { $0 = false }
        pane.editing(pane.sections[try note()], store: store).wrote("Here, and more")
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        let rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Here, and more"])
    }

    /// Nothing of a recovered note stays in memory after a wipe, whether or
    /// not a pane is open.
    @MainActor func testAWipeForgetsWhatWasRecovered() async throws {
        let store = try await claimedNotes()
        try await store.database.phone.library.createEditableModule(kind: .notes, name: "Study", id: "class")
        let pane = NotesPane()
        let loaded = await pane.loadNote(installedScope, store: store)
        XCTAssertTrue(loaded)
        pane.sections = [.verse(1, content: "Draft")]
        try await deletedElsewhere("class", leaving: [], in: store)
        await pane.save(in: installedScope, store: store).value
        XCTAssertTrue(NotesPane.remembersRecovered(of: store.database))
        SyncCoordinator.commitWipe(of: store.database, manager: ModuleSyncManager.forPass(in: store.database))
        XCTAssertFalse(NotesPane.remembersRecovered(of: store.database))
    }

    /// The library copies a note's pictures as it moves, so once its words
    /// are discarded it is back at its old verse.
    @MainActor func testAMovedNoteWithPicturesGoesBackOnceDiscarded() async throws {
        let store = try await storeWithANote()
        var failing = store
        failing.beforeWrite = { throw CocoaError(.fileWriteUnknown) }
        let pane = await panel(on: store), asked = Asked(pane)
        var note = pane.sections[0].changingVerses(start: 3, end: 3)
        note.mediaJson = #"[{"id":"a","type":"image","filename":"a.png"}]"#
        pane.sections = [note]
        pane.scheduleSave(store: failing)
        pane.closed(store: failing)
        await pane.waitForSaves()
        XCTAssertEqual(asked.texts, ["Here"])
        asked.discard.first?()
        await pane.waitForSaves()
        XCTAssertEqual(pane.sections.map(\.id), ["v1"])
    }

    /// The same words in the same place, in a module made again under the ID
    /// of the one the question was about.
    @MainActor func testAnOldQuestionTakesNothingFromAModuleMadeAgain() async throws {
        let (pane, store) = try await openStudy()
        let library = store.database.phone.library, asked = Asked(pane)
        try await deleteStudy(in: store)
        pane.scheduleSave(store: store)
        pane.closed(store: store)
        try await asked.wait(for: 1, "the first module's words")
        await pane.waitForSaves()
        try await library.createEditableModule(kind: .notes, name: "New", id: "class")
        pane.appeared { _ in }
        pane.debounce = { try await Task.sleep(for: .seconds(60)) }
        let loaded = await pane.loadNote(installedScope, store: store)
        XCTAssertTrue(loaded)
        pane.sections = [.verse(1, content: "Draft")]
        pane.scheduleSave(store: store)
        asked.discard[0]()
        await pane.waitForSaves()
        XCTAssertEqual(pane.sections.map(\.content), ["Draft"])
        XCTAssertTrue(pane.hasUnsavedNotes)
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        let rows = try await library.verseNotes(moduleID: "class").map(\.content)
        XCTAssertEqual(rows, ["Draft"])
    }

    /// Though the pane can save nothing any more.
    @MainActor func testNewerWordsInADeletedModuleAreAskedAboutAfterADiscard() async throws {
        let (pane, store) = try await openStudy()
        let asked = Asked(pane), editor = pane.editing(pane.sections[0], store: store)
        try await deleteStudy(in: store)
        await pane.save(in: installedScope, store: store).value
        pane.closed(store: store)
        try await asked.wait(for: 1, "closed")
        await pane.waitForSaves()
        asked.discard[0]()
        await pane.waitForSaves()
        XCTAssertFalse(pane.hasUnsavedNotes)
        for words in ["Draft", "Draft and more"] {
            editor.wrote(words)
            await pane.waitForSaves()
        }
        XCTAssertEqual(asked.texts, ["Draft", "Draft and more"])
    }

    /// The alert itself, and the panel shown again after it.
    @MainActor func testTheAlertsAnswerDecidesWhetherTheWordsAreStored() async throws {
        for way in ["Discard", "Copy Text"] {
            let suite = TemporaryDefaults()
            defer { withExtendedLifetime(suite) {} }
            let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
            tools.mode = .notes
            let (_, store, fails) = try await failingPanel()
            let reader = Reader(store, tools: tools), pane = reader.pane
            reader.module = scope.moduleId
            let shown = Hosted(ReaderView(reader: reader))
            defer { shown.close() }
            try await shown.eventually("the notes") { pane.load.scope == scope }
            type("Kept", in: pane, to: store)
            reader.isOpen = false
            UIPasteboard.general.string = ""
            try await shown.choose(way)
            XCTAssertEqual(UIPasteboard.general.string ?? "", way == "Discard" ? "" : "Kept")
            fails.withLock { $0 = false }
            let before = pane.load.number
            reader.isOpen = true
            try await shown.eventually("the notes again, \(way)") { pane.load.number > before && !pane.isLoading }
            let rows = try await stored(in: store)
            XCTAssertEqual(rows, [way == "Discard" ? "1 Here" : "1 Kept"], way)
            XCTAssertNil(shown.alertOverAll, way)
        }
    }

    /// The panel can be up again under the question, with the words in it.
    @MainActor func testThePanelUnderTheQuestionShowsWhatIsStoredOnceDiscarded() async throws {
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let tools = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        tools.mode = .notes
        let (_, store, fails) = try await failingPanel()
        let reader = Reader(store, tools: tools), pane = reader.pane
        reader.module = scope.moduleId
        let shown = Hosted(ReaderView(reader: reader))
        defer { shown.close() }
        try await shown.eventually("the notes") { pane.load.scope == scope }
        type("Kept", in: pane, to: store)
        reader.isOpen = false
        try await shown.eventually("the question") { shown.alertOverAll != nil }
        reader.isOpen = true
        try await shown.eventually("the panel again") { !pane.isClosed && !pane.isLoading && !pane.isSaving }
        XCTAssertEqual(pane.sections.map(\.content), ["Kept"])
        var elsewhere = store
        elsewhere.beforeWrite = {}
        try await elsewhere.saveChapter([.verse(1, content: "Newer")], base: [.verse(1, content: "Here")], in: scope)
        try await shown.choose("Discard")
        try await shown.eventually("the stored note") { pane.sections.map(\.content) == ["Newer"] }
        fails.withLock { $0 = false }
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        let rows = try await stored(in: store)
        XCTAssertEqual(rows, ["1 Newer"])
    }

    @MainActor func testLocalDeletionStillSkipsLateEditAfterUnrelatedError() async throws {
        let (pane, store) = try await openStudy()
        let held = pane.sections[0]
        let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
        try await deletion.perform(in: store.database, removed: {})
        await pane.save(in: installedScope, store: store).value
        _ = await pane.loadNote(scope, store: store)
        var failing = store
        failing.beforeWrite = { throw CocoaError(.fileWriteUnknown) }
        pane.sections = [.verse(2, content: "Unrelated")]
        await pane.save(in: scope, store: failing).value
        XCTAssertTrue(pane.hasUnsavedNotes)
        await pane.save(in: installedScope, store: store, lateEdit: (held, "Last key")).value
        let notes = try await store.database.phone.library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertTrue(notes.isEmpty)
        XCTAssertNil(pane.recovery)
        XCTAssertTrue(pane.hasUnsavedNotes)
    }

    @MainActor func testReinstalledNotesCanRecoverWithoutRevivingDeletedEditor() async throws {
        let (old, store) = try await openStudy()
        let library = store.database.phone.library
        let deletion = ModuleDeletion(type: .notes, moduleID: "class", name: "Study")
        try await deletion.perform(in: store.database, removed: {})
        try await library.createEditableModule(kind: .notes, name: "Study", id: "class")
        let fresh = NotesPane()
        let opened = await fresh.loadNote(installedScope, store: store)
        XCTAssertTrue(opened)
        fresh.sections = [.verse(1, content: "New draft")]
        try await library.deleteEditableModule(id: "class")
        await old.save(in: installedScope, store: store).value
        await fresh.save(in: installedScope, store: store).value
        let notes = try await library.verseNotes(moduleID: LampPersonalModule.notes.id)
        XCTAssertEqual(notes.map(\.content), ["New draft"])
        XCTAssertNil(old.recovery)
        XCTAssertNotNil(fresh.recovery)
    }

    @MainActor func testUnchangedDraftDoesNotAnnounceDiscard() async throws {
        let (pane, store) = try await openStudy()
        pane.sections = pane.load.savedSections
        try await store.database.phone.library.deleteEditableModule(id: "class")
        await pane.save(in: installedScope, store: store).value
        XCTAssertNil(pane.recovery)
        XCTAssertFalse(pane.hasUnsavedNotes)
    }

    @MainActor func testPendingDraftForInstalledReadOnlyModuleIsNotRecovered() async throws {
        let store = try await installedNotes()
        let pane = NotesPane()
        pane.load.apply(.success(.init(sections: [], isReadOnly: false)), for: installedScope)
        pane.sections = [.verse(1, content: "Keep pending")]
        await pane.save(in: installedScope, store: store).value
        let notes = try await store.database.phone.library.verseNotes(reference: scope.verseId(1))
        XCTAssertTrue(notes.isEmpty)
        XCTAssertTrue(pane.hasUnsavedNotes)
        XCTAssertNil(pane.recovery)
    }

    @MainActor func testRecoveryCarriesLoadedTitle() async throws {
        let (pane, store) = try await openStudy(title: "From Mac")
        let library = store.database.phone.library
        try await library.deleteEditableModule(id: "class")
        await pane.save(in: installedScope, store: store).value
        let notes = try await library.verseNotes(reference: scope.verseId(1))
        XCTAssertEqual(notes.first?.title, "From Mac")
    }

    @MainActor func testDeletionAloneDoesNotAnnounceDiscardedDraft() async throws {
        let (pane, store) = try await openStudy()
        try await store.database.phone.library.deleteEditableModule(id: "class")
        pane.sections = []
        await pane.save(in: installedScope, store: store).value
        XCTAssertNil(pane.recovery)
        XCTAssertFalse(pane.hasUnsavedNotes)
    }

    @MainActor func testPaneKeepsDraftOnUnrelatedSaveFailures() async throws {
        let claimed = try await claimedNotes()
        let cases: [(NotesStore, NotesScope, Error)] = [
            (claimed, scope, ModuleSyncError.moduleNotEditable(scope.moduleId)),
            (claimed, installedScope, CocoaError(.fileWriteUnknown)),
            (claimed, installedScope, ModuleSyncError.moduleNotEditable("other"))
        ]
        for (fixture, target, failure) in cases {
            var store = fixture
            store.beforeWrite = { throw failure }
            let pane = NotesPane()
            pane.load.apply(.success(.init(sections: [], isReadOnly: false)), for: target)
            pane.sections = [.verse(1, content: "Keep this")]
            await pane.save(in: target, store: store).value
            XCTAssertTrue(pane.hasUnsavedNotes)
            XCTAssertNil(pane.recovery)
            XCTAssertEqual(pane.sections.map(\.content), ["Keep this"])
            XCTAssertEqual(pane.load.scope, target)
            let notes = try await store.database.phone.library.verseNotes(reference: scope.verseId(1))
            XCTAssertTrue(notes.isEmpty)
        }
        try await claimed.database.phone.library.createEditableModule(kind: .notes, name: "Class", id: "class")
        var store = claimed
        store.beforeWrite = { throw ModuleSyncError.moduleNotEditable("class") }
        let pane = NotesPane()
        _ = await pane.loadNote(installedScope, store: store)
        pane.sections = [.verse(1, content: "Keep this too")]
        await pane.save(in: installedScope, store: store).value
        XCTAssertTrue(pane.hasUnsavedNotes)
        XCTAssertNil(pane.recovery)
    }

    @MainActor func testPaneReadsInstalledNotes() async throws {
        let store = try await installedNotes()
        let pane = NotesPane()
        let loaded = await pane.loadNote(installedScope, store: store)
        XCTAssertTrue(loaded)
        XCTAssertEqual(pane.sections.map(\.content), ["Opening words."])
        XCTAssertEqual(pane.load.scope, installedScope)
        XCTAssertTrue(pane.load.isReadOnly)
        pane.scheduleSave(store: store)
        XCTAssertFalse(pane.hasUnsavedNotes)
        let personal = await pane.loadNote(scope, store: store)
        XCTAssertTrue(personal)
        XCTAssertFalse(pane.load.isReadOnly)
    }

    @concurrent private func searchableNotes() async throws -> NotesStore {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        _ = try await library.createEditableModule(kind: .notes, name: "Study", id: "study")
        for (id, ref) in [(LampPersonalModule.notes.id, 43_003_016), ("study", 43_003_017)] {
            _ = try await library.saveVerseNote(.init(
                id: LampLibrary.noteID(moduleID: id, reference: ref), moduleID: id,
                reference: ref, content: "Zuntz in \(id)"
            ))
        }
        let file = store.database.documentsURL.appendingPathComponent("published.lamp")
        _ = try LampModuleCompiler().compile(data: Data(#"""
            {
              "meta": {"schemaVersion":"1.1","id":"published","type":"notes","name":"Published","isEditable":false},
              "book":"John","bookNumber":43,
              "chapters":[{"chapter":3,"verses":[{"sv":43003018,"commentary":"Zuntz in published"}]}]
            }
            """#.utf8), sourceFilename: "published.json", destinationURL: file)
        _ = try await library.install(from: file)
        return store
    }

    @concurrent func testClaimedNotesSearchOpensEachModuleAndVerse() async throws {
        let store = try await searchableNotes()
        let search = ModuleSearch(database: store.database)
        let page = try await search.searchByKind(query: "zuntz", filter: .init(types: [.notes]))
        let hits = page.results.sorted { ($0.verseId ?? 0) < ($1.verseId ?? 0) }
        XCTAssertEqual(hits.map { LampExactID($0.moduleId) }, [LampPersonalModule.notes.id, "study", "published"].map(LampExactID.init))
        XCTAssertEqual(hits.map(\.verseId), [43_003_016, 43_003_017, 43_003_018])
        for hit in hits {
            XCTAssertEqual(hit.moduleType, .notes)
            XCTAssertTrue(hit.snippet.contains("<mark>Zuntz</mark>"))
            let opened = try await store.note(moduleId: hit.moduleId, verseId: XCTUnwrap(hit.verseId), named: hit.id)
            XCTAssertEqual(opened?.content, "Zuntz in \(hit.moduleId)")
            XCTAssertEqual(opened.map { LampExactID($0.id) }, LampExactID(hit.id))
        }
    }

    @MainActor func testNoteEntrySheetKeepsTopInsetButRevealsLowMatches() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 700))
        scroll.contentInset.top = 64
        scroll.contentSize = CGSize(width: 360, height: 690)
        scroll.contentOffset.y = -64
        XCTAssertNil(NoteEntrySheet.scrollTarget(for: 50, in: scroll))
        XCTAssertEqual(NoteEntrySheet.scrollTarget(for: 650, in: scroll), 0)
    }

    @concurrent func testNoteEntrySheetTitlesForSearchHits() async throws {
        let store = try await searchableNotes()
        let page = try await ModuleSearch(database: store.database)
            .searchByKind(query: "zuntz", filter: .init(types: [.notes]))
        let hits = page.results.sorted { ($0.verseId ?? 0) < ($1.verseId ?? 0) }
        XCTAssertEqual(hits.map { store.searchTitle(moduleId: $0.moduleId) }, ["My Notes", "Study", "Published"])
    }

    @concurrent func testClaimedMyNotesReadsAcceptSearchOwner() async throws {
        let store = try await searchableNotes()
        let owner = LampPersonalModule.notes.id
        let scope = NotesScope(moduleId: owner, book: 43, chapter: 3)
        let chapter = try await store.readChapter(scope)
        XCTAssertFalse(chapter.isReadOnly)
        XCTAssertEqual(chapter.sections.map(\.content), ["Zuntz in \(owner)"])
        let rows = try await store.all(moduleId: owner)
        XCTAssertEqual(rows.map(\.verseId), [43_003_016])
        XCTAssertEqual(try store.pictureFolder(moduleId: owner, verseId: 43_003_016),
                       try store.pictureFolder(moduleId: "notes", verseId: 43_003_016))
    }

    @concurrent func testNotesListingFailureKeepsScriptureAndCommentary() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        // Block creation of the personal search index in this scratch library.
        try Data().write(to: library.rootURL.appendingPathComponent("Indexes"))
        let search = ModuleSearch(database: store.database, translationDb: TranslationDatabase(userDb: store.database))
        var filter = ModuleSearchFilter(types: [.translation, .commentary, .notes])
        filter.moduleIds = ["BSB", "tske", "notes"]
        let page = try await search.searchByKind(query: "earth", filter: filter)
        XCTAssertTrue(page.results.contains { $0.moduleType == .translation && $0.moduleId == "BSB" })
        XCTAssertTrue(page.results.contains { $0.moduleType == .commentary })
        XCTAssertFalse(page.results.contains { $0.moduleType == .notes })
    }

    @concurrent func testEditableDevotionalDoesNotShadowInstalledNotesHit() async throws {
        let store = try await searchableNotes()
        let library = store.database.phone.library
        // Creation normally reserves installed IDs. Reproduce a collision in existing data.
        let queue = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO editable_modules (id, kind, name, created) VALUES ('published', ?, 'Journal', 0)
                """, arguments: [ModuleType.devotional.rawValue])
        }
        let search = ModuleSearch(database: store.database)
        let filter = ModuleSearchFilter(types: [.notes], moduleIds: ["published"])
        let page = try await search.searchByKind(query: "zuntz", filter: filter)
        let hit = try XCTUnwrap(page.results.first)
        let opened = try await store.note(moduleId: hit.moduleId, verseId: XCTUnwrap(hit.verseId), named: hit.id)
        XCTAssertEqual(opened?.content, "Zuntz in published")
    }

    @concurrent func testClaimedNotesSearchSkipsThrowingFile() async throws {
        let store = try await searchableNotes()
        let search = ModuleSearch(database: store.database)
        let url = try XCTUnwrap(store.database.phone.library.installedDatabaseURL(moduleID: "published"))
        let page = try await search.searchByKind(query: "zuntz", filter: .init(types: [.notes])) { file in
            guard file == url else { return try LampLibrary.openSearchDatabase(at: file) }
            // Opening succeeds. Core's SELECT fails on the missing columns.
            let broken = try DatabaseQueue()
            try broken.write { try $0.execute(sql: "CREATE TABLE note_entries(id TEXT)") }
            return broken
        }
        XCTAssertEqual(page.results.compactMap(\.verseId).sorted(), [43_003_016, 43_003_017])
    }

    @concurrent func testClaimedNotesSearchKeepsOpenFileForSnippets() async throws {
        let store = try await searchableNotes()
        let search = ModuleSearch(database: store.database)
        let url = try XCTUnwrap(store.database.phone.library.installedDatabaseURL(moduleID: "published"))
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let page = try await search.searchByKind(query: "zuntz", filter: .init(types: [.notes])) { file in
            if file == url, opens.withLock({ $0 += 1; return $0 }) > 1 { return nil }
            return try LampLibrary.openSearchDatabase(at: file)
        }
        XCTAssertEqual(opens.withLock { $0 }, 1)
        let published = try XCTUnwrap(page.results.first { $0.moduleId == "published" })
        XCTAssertTrue(published.snippet.contains("<mark>Zuntz</mark>"))
    }

    @concurrent func testClaimedNotesSearchFiltersModules() async throws {
        let store = try await searchableNotes()
        let search = ModuleSearch(database: store.database)
        for (ids, verses): (Set<String>, [Int]) in [([], []), (["study"], [43_003_017]), (["notes"], [43_003_016])] {
            let filter = ModuleSearchFilter(types: [.notes], moduleIds: ids)
            let page = try await search.searchByKind(query: "zuntz", filter: filter)
            XCTAssertEqual(page.results.compactMap(\.verseId), verses)
        }
    }

    @concurrent func testClaimedNotesSearchOpensFreshConnections() async throws {
        let store = try await searchableNotes()
        let search = ModuleSearch(database: store.database)
        let opens = OSAllocatedUnfairLock(initialState: [URL: Int]())
        for expected in 1...2 {
            let page = try await search.searchByKind(query: "zuntz", filter: .init(types: [.notes])) { file in
                opens.withLock { $0[file, default: 0] += 1 }
                return try LampLibrary.openSearchDatabase(at: file)
            }
            XCTAssertEqual(page.results.count, 3)
            // My Notes and Study share one index. Published has its own file.
            XCTAssertEqual(opens.withLock { Array($0.values) }, [expected, expected])
        }
    }

    /// A writing in My Writing, and another device's copy of it.
    private func setAsideWriting(_ store: NotesStore) async throws {
        let library = store.database.phone.library, writing = LampPersonalModule.writing.id
        func copy(_ text: String, _ second: TimeInterval) -> LampDevotional {
            .init(id: "entry", moduleID: writing, moduleName: "My Writing", title: "Study", content: text,
                  lastModified: Date(timeIntervalSince1970: second), isEditable: true)
        }
        try await library.savePersonalDevotional(copy("here", 4_000_000_000), preserveLastModified: true)
        let file = store.database.documentsURL.appendingPathComponent("writing.lamp")
        try LampPersonalWritingFile.archive([copy("there", 4_000_000_010)], moduleID: "writing").write(to: file)
        let result = try await library.setAsideSyncConflicts(from: file)
        XCTAssertEqual(result.setAside, ["entry"])
    }

    private func setAside(
        _ store: NotesStore, module: String = "notes", verse: Int = 1,
        bodylessCloud: (title: String, footnote: String)? = nil
    ) async throws {
        let library = store.database.phone.library
        let owner = NoteMedia.isKeptByVerse(module) ? LampPersonalModule.notes.id : module
        let ref = scope.verseId(verse)
        let id = LampLibrary.noteID(moduleID: owner, reference: ref)
        func copy(_ text: String, time: TimeInterval, end: Int) -> LampVerseNote {
            .init(id: id, moduleID: owner, reference: ref, title: "\(text) title", content: text,
                  verseReferences: [end], footnotes: [.init(id: "one", kind: "f", content: "\(text) footnote")],
                  mediaJSON: #"[{"id":"\#(text)","type":"image","filename":"\#(text).jpg","mimeType":"image/jpeg"}]"#,
                  lastModified: Date(timeIntervalSince1970: time))
        }
        try await library.saveVerseNote(copy("local", time: 4_000_000_000, end: 2), preserveLastModified: true)
        let file = store.database.documentsURL.appendingPathComponent("\(module).lamp")
        let cloud: LampVerseNote
        if let bodylessCloud {
            cloud = LampVerseNote(
                id: id, moduleID: owner, reference: ref, title: bodylessCloud.title, content: "\n",
                footnotes: [.init(id: "one", kind: "f", content: bodylessCloud.footnote)],
                lastModified: Date(timeIntervalSince1970: 4_000_000_010)
            )
        } else {
            cloud = copy("cloud", time: 4_000_000_010, end: 3)
        }
        try LampPersonalNotesFile.archive([cloud], moduleID: module).write(to: file)
        let result = try await library.setAsideSyncConflicts(from: file)
        XCTAssertEqual(result.setAside, [id])
    }

    func testClaimRoutesEveryOperationAndFreezesOldStore() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let observer = try DatabaseQueue(path: store.database.fileURL.path)
        func version() throws -> Int {
            try observer.read { try XCTUnwrap(Int.fetchOne($0, sql: "PRAGMA data_version")) }
        }
        let before = try version()
        let ref = scope.verseId(1)
        // Phone imports always write the canonical ID. A separate legacy row
        // would be outside the verse-based save and deletion checked here.
        let count = try await store.importNotes([
            .init(verseId: ref, content: "newer", lastModified: 123),
            .init(verseId: scope.verseId(2), content: "second")
        ], into: "notes", named: "Study")
        XCTAssertEqual(count, 2)
        let chapter = try await store.chapter(scope)
        XCTAssertEqual(chapter.map(\.content), ["newer", "second"])
        let note = try await store.note(moduleId: "notes", verseId: ref, named: "legacy")
        XCTAssertEqual(note?.id, LampLibrary.noteID(moduleID: LampPersonalModule.notes.id, reference: ref))
        XCTAssertEqual(note?.content, "newer")
        XCTAssertEqual(note?.moduleId, "notes")
        XCTAssertEqual(note?.lastModified, 123)
        let rows = try await store.all(moduleId: "notes")
        XCTAssertEqual(rows.map(\.content), ["newer", "second"])
        try await store.saveChapter([.general(content: "intro")], base: chapter, in: scope)
        let saved = try await library.verseNotes()
        XCTAssertEqual(saved.map(\.content), ["intro"])
        _ = try await store.importNotes([.init(verseId: ref, content: "class")], into: "group", named: "Group")
        let group = try await library.verseNotes(moduleID: "group")
        XCTAssertEqual(group.map(\.content), ["class"])
        try await setAside(store)
        try await setAside(store, module: "group")
        let list = try await store.conflicts(droppingSettled: true)
        XCTAssertEqual(list?.moduleId, "group")
        XCTAssertEqual(list?.conflicts.count, 1)
        let resolved = try await store.resolve(XCTUnwrap(list?.conflicts.first), in: "group", keeping: .keepCloud)
        XCTAssertTrue(resolved)
        let next = try await store.conflicts(droppingSettled: false)
        XCTAssertEqual(next?.moduleId, "notes")
        try await store.publish(moduleId: "notes")
        XCTAssertEqual((store.manager as? FixtureManager)?.scheduled.withLock { $0 }, 1)
        try await store.reset(moduleId: "notes")
        let cleared = try await library.verseNotes()
        XCTAssertTrue(cleared.isEmpty)
        let other = try await library.verseNotes(moduleID: "group")
        XCTAssertEqual(other.map(\.content), ["cloud"])
        XCTAssertEqual(try version(), before)
    }

    @concurrent func testImportRecreatesOnlyTheExactRemovedNotesID() async throws {
        let store = try await claimedNotes()
        let source = UserModulesFixture.source
        let id = "caf\u{e9}"
        let twin = "Notes/cafe\u{301}.lamp"
        try store.database.recordSyncLocalDeletion(source: source, path: "Notes/\(id).lamp")
        try store.database.recordSyncLocalDeletion(source: source, path: twin)
        _ = try await store.importNotes([.init(verseId: scope.verseId(1), content: "Here")],
                                        into: id, named: "Imported")
        let pending = try store.database.pendingManifestChanges(source: source)
        XCTAssertEqual(pending.map { LampExactID($0.path) }, [LampExactID(twin)])
        let rows = try await store.database.phone.library.verseNotes(moduleID: id)
        XCTAssertEqual(rows.map(\.content), ["Here"])
    }

    func testClaimedChapterDatesOnlyEditsAndLedgersOneRemoval() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        _ = try await store.importNotes([
            .init(verseId: scope.verseId(1), content: "one", verseRefs: [4], lastModified: 101,
                  footnotes: [.init(id: "f", content: .text("aside"), type: "note")]),
            .init(verseId: scope.verseId(2), content: "two", lastModified: 102),
            .init(verseId: scope.verseId(3), content: "three", lastModified: 103)
        ], into: "notes", named: "Study")
        let base = try await store.chapter(scope)
        XCTAssertEqual(base.first?.footnotes?.first?.type, "note")
        try await library.setPersonalVerseNote(reference: scope.verseId(4), content: "arrived")
        let queue = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        func revision() throws -> Int {
            try queue.read { try XCTUnwrap(Int.fetchOne($0, sql: "SELECT revision FROM personal_revisions WHERE kind='note'")) }
        }
        let before = try revision()
        try await store.saveChapter([.verse(1, content: "edited"), .verse(2, content: "two")], base: base, in: scope)
        XCTAssertEqual(try revision(), before + 1)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["edited", "two", "arrived"])
        XCTAssertEqual(rows.first?.verseReferences, [scope.verseId(1)])
        XCTAssertEqual(rows.first?.footnotes, [])
        XCTAssertGreaterThan(try XCTUnwrap(rows.first?.lastModified.timeIntervalSince1970), 101)
        XCTAssertEqual(rows.first { $0.content == "two" }?.lastModified.timeIntervalSince1970, 102)
        let ledger = try await library.personalDeletionLedger()
        XCTAssertEqual(ledger.entries(of: .note).filter { $0.value.deletedAt != nil }.map(\.key), ["personal-notes:1001003"])
    }

    func testClaimedBlankSectionsNeverCreateLedgerEntries() async throws {
        let store = try await claimedNotes()
        try await store.saveChapter([.general(content: ""), .verse(2, content: "")],
                                    base: [.general(content: ""), .verse(1, content: "")], in: scope)
        let ledger = try await store.database.phone.library.personalDeletionLedger()
        XCTAssertTrue(ledger.isEmpty, "\(ledger)")
    }

    func testClaimedRemovalDoesNotRedateRemoteDeletion() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let base: [NoteSection] = [.verse(1, content: "still on screen")]
        let id = LampLibrary.noteID(moduleID: LampPersonalModule.notes.id, reference: scope.verseId(1))
        // Sync already removed the row while the pane held its base.
        var remote = LampPersonalDeletionLedger()
        remote.recordDeletion(.note, id, at: 123)
        try await library.mergePersonalDeletionLedger(remote)
        try await store.saveChapter([], base: base, in: scope)
        let ledger = try await library.personalDeletionLedger()
        XCTAssertEqual(ledger.entry(.note, id)?.deletedAt, 123)
    }

    func testClaimedDatedAndUndatedImportsKeepPictureList() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let verse = scope.verseId(1)
        let (json, _) = try picture(store)
        try await library.setPersonalVerseNote(reference: verse, content: "before", mediaJSON: json)

        _ = try await store.importNotes([.init(verseId: verse, content: "dated", lastModified: 123)],
                                        into: "notes", named: "Study")
        let dated = try await library.verseNotes(reference: verse).first
        XCTAssertEqual(dated?.content, "dated")
        XCTAssertEqual(dated?.mediaJSON, json)

        _ = try await store.importNotes([.init(verseId: verse, content: "undated")],
                                        into: "notes", named: "Study")
        let undated = try await library.verseNotes(reference: verse).first
        XCTAssertEqual(undated?.content, "undated")
        XCTAssertEqual(undated?.mediaJSON, json)
    }

    // This records the decision. testClaimedPaneWithNilMediaKeepsPictureThatArrivedWhileTyping guards it.
    @MainActor
    func testClaimedPaneRemovingLastPictureLinkKeepsPictureList() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let (json, ref) = try picture(store)
        try await library.setPersonalVerseNote(reference: scope.verseId(1),
                                               content: "caption\n![](media/\(ref.id))", mediaJSON: json)
        let pane = NotesPane()
        let loaded = await pane.loadNote(scope, store: store)
        XCTAssertTrue(loaded)
        // The editor returns Markdown only. Removing the last link cannot
        // send an empty picture list while the note itself survives.
        await pane.save(in: scope, store: store, lateEdit: (pane.sections[0], "caption")).value
        XCTAssertEqual(pane.load.savedSections.first?.mediaJson, json)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.first?.content, "caption")
        XCTAssertEqual(rows.first?.mediaJSON, json)
    }

    @MainActor
    func testClaimedPaneWithNilMediaKeepsPictureThatArrivedWhileTyping() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let verse = scope.verseId(1)
        try await library.setPersonalVerseNote(reference: verse, content: "before")
        let pane = NotesPane()
        let loaded = await pane.loadNote(scope, store: store)
        XCTAssertTrue(loaded)
        let index = try XCTUnwrap(pane.sections.firstIndex { $0.verseStart == 1 })
        XCTAssertNil(pane.sections[index].mediaJson)
        pane.sections[index].content = "edited"
        let (json, _) = try picture(store)
        try await library.setPersonalVerseNote(reference: verse, content: "before", mediaJSON: json)
        await pane.save(in: scope, store: store).value
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.first?.content, "edited")
        XCTAssertEqual(rows.first?.mediaJSON, json)
    }

    private func picture(_ store: NotesStore, module: String = "notes") throws -> (String, DevotionalMediaReference) {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 3, height: 3)).image {
            $0.fill(CGRect(x: 0, y: 0, width: 3, height: 3))
        }
        let ref = try store.savePicture(image, moduleId: module, verseId: scope.verseId(1))
        return (try NoteMedia.appending(ref, to: nil), ref)
    }

    func testClaimedRangeMovesPicturesBeforeDeletingOriginal() async throws {
        let store = try await claimedNotes()
        let root = store.database.phone.library.rootURL.appendingPathComponent("Media/Notes")
        let (json, ref) = try picture(store)
        let old = scope.verseId(1), new = scope.verseId(3)
        try store.movePictures(moduleId: "notes", from: scope.verseId(5), to: scope.verseId(7))
        let base: [NoteSection] = [.verseRange(start: 1, end: 2, content: "words", mediaJson: json)]
        try await store.saveChapter(base, base: [], in: scope)
        let data = try Data(contentsOf: root.appendingPathComponent("1001001/\(ref.filename)"))
        try store.movePictures(moduleId: "notes", from: old, to: new)
        try await store.saveChapter([.verseRange(start: 3, end: 4, content: "words", mediaJson: json)], base: base, in: scope)
        let target = try XCTUnwrap(store.pictures(json, moduleId: "notes", verseId: new)[ref.id])
        XCTAssertEqual(target.path, root.appendingPathComponent("1001003/\(ref.filename)").path)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1001001").path))
        let (shared, other) = try picture(store, module: "group")
        try store.movePictures(moduleId: "group", from: old, to: new)
        XCTAssertEqual(store.pictures(shared, moduleId: "group", verseId: new)[other.id]?.path,
                       root.appendingPathComponent("module-group/\(other.filename)").path)
    }

    /// A picture an earlier version left in the old folder, its note's row
    /// never saved with it.
    private func oldPicture(_ store: NotesStore) throws -> (String, DevotionalMediaReference, Data) {
        let folder = store.database.documentsURL.appendingPathComponent("NoteMedia/notes/1001001")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = Data("A picture".utf8)
        try data.write(to: folder.appendingPathComponent("photo.jpg"))
        return (#"[{"id":"photo","type":"image","filename":"photo.jpg","mimeType":"image/jpeg"}]"#,
                .init(id: "photo", type: .image, filename: "photo.jpg", mimeType: "image/jpeg"), data)
    }

    func testPictureInsertionFindsAFileStillInTheOldFolder() async throws {
        let store = try await claimedNotes()
        let (json, ref, data) = try oldPicture(store)
        let map = try store.picturesAfterAdding(ref, to: json, moduleId: "notes", verseId: scope.verseId(1))
        let kept = store.database.phone.library.rootURL.appendingPathComponent("Media/Notes/1001001/photo.jpg")
        XCTAssertEqual(map["photo"]?.path, kept.path)
        XCTAssertEqual(try Data(contentsOf: kept), data)
    }

    func testAPictureInTheOldFolderIsCopiedOnlyWhenMissing() async throws {
        let store = try await claimedNotes()
        let (json, _, data) = try oldPicture(store)
        let first: [NoteSection] = [.verse(1, content: "first", mediaJson: json)]
        try await store.saveChapter(first, base: [], in: scope)
        let target = store.database.phone.library.rootURL.appendingPathComponent("Media/Notes/1001001/photo.jpg")
        XCTAssertEqual(try Data(contentsOf: target), data)
        try Data("newer".utf8).write(to: target)
        try await store.saveChapter([.verse(1, content: "second", mediaJson: json)], base: first, in: scope)
        XCTAssertEqual(try Data(contentsOf: target), Data("newer".utf8))
    }

    func testClaimedPictureIDsStayByteExactThroughEditorMap() async throws {
        let store = try await claimedNotes()
        let verse = scope.verseId(1)
        let folder = try store.pictureFolder(moduleId: "notes", verseId: verse)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var json: String?
        for (id, name) in [("é", "a.jpg"), ("e\u{301}", "b.jpg")] {
            try Data().write(to: folder.appendingPathComponent(name))
            json = try NoteMedia.appending(.init(id: id, type: .image, filename: name, mimeType: "image/jpeg"), to: json)
        }
        let pictures = store.pictures(json, moduleId: "notes", verseId: verse)
        XCTAssertEqual(pictures["é"]?.lastPathComponent, "a.jpg")
        XCTAssertEqual(pictures["e\u{301}"]?.lastPathComponent, "b.jpg")
        let editor = pictures.editorJSON
        XCTAssertTrue(editor.contains("a.jpg"))
        XCTAssertTrue(editor.contains("b.jpg"))
    }

    func testClaimedMoveFailureLeavesOriginalPicturesForRetry() async throws {
        let store = try await claimedNotes()
        let from = scope.verseId(1), to = scope.verseId(3)
        let (json, ref) = try picture(store)
        let original = try XCTUnwrap(store.pictures(json, moduleId: "notes", verseId: from)[ref.id])
        let target = try store.pictureFolder(moduleId: "notes", verseId: to)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let collision = target.appendingPathComponent(ref.filename)
        try Data("different".utf8).write(to: collision)
        XCTAssertThrowsError(try store.movePictures(moduleId: "notes", from: from, to: to))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: collision), Data("different".utf8))
        try FileManager.default.removeItem(at: collision)
        try store.movePictures(moduleId: "notes", from: from, to: to)
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: collision))
    }

    func testBlankImportCannotDeleteClaimedNote() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(1), content: "keep")
        let before = try await library.personalDeletionLedger()
        let count = try await store.importNotes([
            .init(verseId: scope.verseId(1), content: ""),
            .init(verseId: scope.verseId(2), content: "  ")
        ], into: "notes", named: "Study")
        XCTAssertEqual(count, 0)
        let rows = try await library.verseNotes()
        let after = try await library.personalDeletionLedger()
        XCTAssertEqual(rows.map(\.content), ["keep"])
        XCTAssertEqual(before, after)
    }

    func testBlankDatedImportSkipsClaimedNote() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        let verse = scope.verseId(1)
        try await library.setPersonalVerseNote(reference: verse, content: "keep")
        let before = try await library.verseNotes()
        let count = try await store.importNotes([
            .init(verseId: verse, title: " ", content: "\n", lastModified: 123)
        ], into: "notes", named: "Study")
        XCTAssertEqual(count, 0)
        let after = try await library.verseNotes()
        XCTAssertEqual(after, before)
    }

    func testClaimedPaneCarriesForeignTitle() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: scope.verseId(1), title: "From Mac", content: "first")
        let base = try await store.chapter(scope)
        // Edited as the pane does: the section it loaded, with new text.
        var draft = base
        draft[0].content = "second"
        try await store.saveChapter(draft, base: base, in: scope)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.first?.title, "From Mac")
        XCTAssertEqual(rows.first?.content, "second")
    }

    private func storedNoteConflicts(_ store: NotesStore) async throws -> [String] {
        let url = store.database.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        let queue = try DatabaseQueue(path: url.path)
        return try await queue.read { try String.fetchAll($0, sql: "SELECT id FROM sync_conflicts WHERE kind = 'note'") }
    }

    func testDeletedNoteConflictDoesNotReturnWhenIDIsReused() async throws {
        let store = try await claimedNotes()
        try await setAside(store)
        let library = store.database.phone.library
        let id = "personal-notes:1001001"
        let base = try await store.chapter(scope)
        try await store.saveChapter([], base: base, in: scope)
        let deleted = try await library.verseNotes()
        XCTAssertTrue(deleted.isEmpty)
        let replacement = try await library.setPersonalVerseNote(reference: scope.verseId(1), content: "new")
        XCTAssertEqual(replacement?.id, id)
        let reloaded = try await store.conflicts(droppingSettled: false)
        XCTAssertNil(reloaded)
    }

    func testClaimedSheetDropsSettledPair() async throws {
        let store = try await claimedNotes()
        try await setAside(store)
        let library = store.database.phone.library
        guard case let .note(_, cloud) = try await library.syncConflictCopies(id: "note:personal-notes:1001001")
        else { return XCTFail("Missing note pair") }
        try await library.saveVerseNote(cloud)
        let list = try await store.conflicts(droppingSettled: true)
        XCTAssertNil(list)
        let stored = try await storedNoteConflicts(store)
        XCTAssertEqual(stored, [])
    }

    func testKeepingTitleOnlyOrFootnoteOnlyCopySavesTheNote() async throws {
        for (title, footnote) in [("Only title", " "), (" ", "Only footnote")] {
            let store = try await claimedNotes()
            try await setAside(store, bodylessCloud: (title, footnote))
            let list = try await store.conflicts(droppingSettled: false)
            let shown = try XCTUnwrap(list?.conflicts.first)
            let last = try await store.resolve(shown, in: "notes", keeping: .keepCloud)
            XCTAssertTrue(last)
            let rows = try await store.database.phone.library.verseNotes()
            if title != " " {
                XCTAssertEqual(rows.first?.title, title)
            } else {
                XCTAssertEqual(rows.first?.footnotes.first?.content, footnote)
            }
        }
    }

    func testKeepingBlankCopyDeletesAfterBothCopiesAndClearsConflict() async throws {
        let store = try await claimedNotes()
        try await setAside(store, bodylessCloud: (" ", " "))
        let list = try await store.conflicts(droppingSettled: false)
        let shown = try XCTUnwrap(list?.conflicts.first)
        let last = try await store.resolve(shown, in: "notes", keeping: .keepCloud)
        XCTAssertTrue(last)
        let library = store.database.phone.library
        let rows = try await library.verseNotes()
        XCTAssertTrue(rows.isEmpty)
        let ledger = try await library.personalDeletionLedger()
        let deletion = try XCTUnwrap(ledger.entry(.note, shown.localEntry.id)?.deletedAt)
        XCTAssertGreaterThanOrEqual(deletion, 4_000_000_011_000)
        let stored = try await storedNoteConflicts(store)
        XCTAssertEqual(stored, [])
    }

    func testStaleBlankChoiceReturnsFalse() async throws {
        let store = try await claimedNotes()
        try await setAside(store, bodylessCloud: (" ", " "))
        let list = try await store.conflicts(droppingSettled: false)
        let shown = try XCTUnwrap(list?.conflicts.first)
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: shown.verseId, content: "edited")
        let accepted = try await store.resolve(shown, in: "notes", keeping: .keepCloud)
        XCTAssertFalse(accepted)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["edited"])
        let reloaded = try await store.conflicts(droppingSettled: false)
        let current = try XCTUnwrap(reloaded?.conflicts.first)
        XCTAssertEqual(current.localEntry.content, "edited")

        try await library.deleteVerseNote(id: current.localEntry.id)
        let gone = try await store.resolve(current, in: "notes", keeping: .keepCloud)
        XCTAssertFalse(gone)
        let stored = try await storedNoteConflicts(store)
        XCTAssertEqual(stored, [])
    }

    func testEachChoiceSavesItsCopyAndResolvesOnlyOnce() async throws {
        func media(_ names: String...) -> String {
            "[" + names.map { #"{"id":"\#($0)","type":"image","filename":"\#($0).jpg","mimeType":"image/jpeg"}"# }
                .joined(separator: ",") + "]"
        }
        let choices: [(ConflictResolution, content: String, title: String, references: [Int], footnotes: [String], media: String)] = [
            (.keepLocal, "local", "local title", [2], ["local footnote"], media("local")),
            (.keepCloud, "cloud", "cloud title", [3], ["cloud footnote"], media("cloud")),
            (.keepBoth, "local\n\n[From other device]\ncloud", "local title", [2, 3], ["local footnote", "cloud footnote"],
             media("local", "cloud"))
        ]
        for (choice, content, title, references, footnotes, media) in choices {
            let store = try await claimedNotes()
            try await setAside(store)
            let list = try await store.conflicts(droppingSettled: false)
            let conflict = try XCTUnwrap(list?.conflicts.first)
            XCTAssertEqual(conflict.libraryID, "note:personal-notes:1001001")
            XCTAssertEqual(conflict.locationDescription, "Genesis 1:1")
            let payload = try JSONEncoder().encode(conflict)
            let old = try JSONDecoder().decode(NoteConflict.self, from: payload)
            XCTAssertNil(old.libraryID)
            XCTAssertNil(old.libraryCopies)
            let last = try await store.resolve(conflict, in: "notes", keeping: choice)
            XCTAssertTrue(last)
            let library = store.database.phone.library
            let rows = try await library.verseNotes()
            XCTAssertEqual(rows.count, 1)
            let result = try XCTUnwrap(rows.first)
            XCTAssertEqual(result.content, content)
            XCTAssertEqual(result.title, title)
            XCTAssertEqual(result.verseReferences, references)
            XCTAssertEqual(result.footnotes.map(\.content), footnotes)
            XCTAssertEqual(Set(result.footnotes.map { LampExactID($0.id) }).count, result.footnotes.count)
            XCTAssertTrue(LampSyncJSONComparison.sameValue(result.mediaJSON, media))
            XCTAssertGreaterThan(result.lastModified.timeIntervalSince1970, 4_000_000_010)
            let remaining = try await library.pendingSyncConflicts(kind: .note)
            XCTAssertTrue(remaining.isEmpty)
            let again = try await store.resolve(conflict, in: "notes", keeping: choice)
            XCTAssertFalse(again)
            let after = try await library.verseNotes()
            XCTAssertEqual(after, rows)
        }
    }

    func testSingleSideChoicesRejectReplacedIncomingCopy() async throws {
        let store = try await claimedNotes()
        try await setAside(store)
        let library = store.database.phone.library
        let list = try await store.conflicts(droppingSettled: false)
        let shown = try XCTUnwrap(list?.conflicts.first)
        let before = try await library.verseNotes()
        let replacement = LampVerseNote(id: shown.cloudEntry.id, reference: shown.verseId,
                                        content: "replacement", lastModified: Date(timeIntervalSince1970: 4_000_000_010))
        let file = store.database.documentsURL.appendingPathComponent("notes.lamp")
        try LampPersonalNotesFile.archive([replacement], moduleID: "notes").write(to: file)
        let result = try await library.setAsideSyncConflicts(from: file)
        XCTAssertEqual(result.setAside, [replacement.id])
        for choice in [ConflictResolution.keepCloud, .keepLocal] {
            let accepted = try await store.resolve(shown, in: "notes", keeping: choice)
            XCTAssertFalse(accepted)
            let after = try await library.verseNotes()
            XCTAssertEqual(after, before)
            let pending = try await store.conflicts(droppingSettled: false)
            XCTAssertEqual(pending?.conflicts.first?.cloudEntry.content, "replacement")
        }
    }

    @MainActor
    func testStaleKeepBothReturnsFalseAndReloadsChangedPair() async throws {
        let store = try await claimedNotes()
        try await setAside(store)
        let manager = store.manager
        try await manager.reloadPendingModuleConflicts()
        let stale = try XCTUnwrap(manager.pendingConflicts.first)
        let library = store.database.phone.library
        try await library.setPersonalVerseNote(reference: stale.verseId, content: "new local")
        let accepted = try await store.resolve(stale, in: "notes", keeping: .keepBoth)
        XCTAssertFalse(accepted)
        manager.resolveConflict(stale, resolution: .keepBoth)
        try await manager.conflictTask?.value
        XCTAssertEqual(manager.pendingConflicts.map(\.localEntry.content), ["new local"])
        XCTAssertEqual(manager.pendingConflicts.map(\.cloudEntry.content), ["cloud"])
        XCTAssertEqual((manager as? FixtureManager)?.scheduled.withLock { $0 }, 0)
        let rows = try await library.verseNotes()
        XCTAssertEqual(rows.map(\.content), ["new local"])
    }

    func testWritingConflictsLoadWhenClaimedNotesThrow() async throws {
        let store = try await claimedNotes()
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        try await setAside(store)
        try await setAsideWriting(store)
        // A column that no whole row can be read with.
        try await file(of: store).write {
            try $0.execute(sql: "ALTER TABLE personal_notes ADD COLUMN lost GENERATED ALWAYS AS (json('lost')) VIRTUAL")
        }
        do {
            try await store.manager.reloadPendingModuleConflicts()
            XCTFail("Expected a failed notes read")
        } catch {
            XCTAssertTrue(String(describing: error).contains("personal_notes"), "\(error)")
        }
        XCTAssertEqual(store.manager.pendingConflicts.map(\.id), [])
        XCTAssertEqual(store.manager.devotionalConflictModuleId, "writing")
        XCTAssertEqual(store.manager.pendingDevotionalConflicts.map(\.id), ["entry"])
    }

    @MainActor
    func testClaimedStoreRoutesOffMain() async throws {
        // The library is an actor. Check the caller too, at the synchronous
        // ownership check before the first database access in each operation.
        final class Probe: ModuleDatabase {
            let calls = OSAllocatedUnfairLock(initialState: [Bool]())
            override func requireClaimed(_ kind: ModuleType) throws {
                if kind == .notes { calls.withLock { $0.append(Thread.isMainThread) } }
                try super.requireClaimed(kind)
            }
        }
        let fixture = try await claimedNotes()
        let db = try await Task.detached {
            try Probe(at: fixture.database.fileURL, phone: fixture.database.phone)
        }.value
        let store = NotesStore(database: db, manager: FixtureManager(database: db))
        await store.manager.initialConflictLoad?.value
        try await setAside(store)
        @MainActor func check(_ name: String, _ operation: @MainActor () async throws -> Void) async throws {
            db.calls.withLock { $0.removeAll() }
            try await operation()
            let threads = db.calls.withLock { $0 }
            XCTAssertFalse(threads.isEmpty, name)
            XCTAssertFalse(threads.contains(true), name)
        }
        try await check("chapter") { _ = try await store.chapter(scope) }
        try await check("note") { _ = try await store.note(moduleId: "notes", verseId: scope.verseId(1), named: nil) }
        try await check("all") { _ = try await store.all(moduleId: "notes") }
        try await check("save") { try await store.saveChapter([.general(content: "new")], base: [], in: scope) }
        try await check("import") {
            _ = try await store.importNotes([.init(verseId: scope.verseId(2), content: "text")], into: "notes", named: "Study")
        }
        var pending: NoteConflict?
        try await check("conflicts") { pending = try await store.conflicts(droppingSettled: false)?.conflicts.first }
        try await check("resolve") { _ = try await store.resolve(XCTUnwrap(pending), in: "notes", keeping: .keepLocal) }
        try await check("publish") { try await store.publish(moduleId: "notes") }
        try await check("reset") { try await store.reset(moduleId: "notes") }
    }

    func testClaimedChapterRecognizesByteDistinctFootnoteIDs() async throws {
        let store = try await claimedNotes()
        func draft(_ id: String) -> [NoteSection] {
            [.verse(1, content: "same", footnotes: [.init(id: id, content: .text("words"))])]
        }
        let base = draft("é")
        try await store.saveChapter(base, base: [], in: scope)
        try await store.saveChapter(draft("e\u{301}"), base: base, in: scope)
        let rows = try await store.database.phone.library.verseNotes()
        XCTAssertTrue(LampExactID.same(rows.first?.footnotes.first?.id, "e\u{301}"))
    }

    /// A verse of a module written in here has one note, whatever row a link
    /// names.
    func testAnyHintOpensTheNoteOnTheVerse() async throws {
        let store = try await moved(["group"], rows: [
            row("new"), row("other", verse: 2), row("group", module: "group")
        ])
        for hint in ["old", "missing", "other", "group", nil] {
            let note = try await store.note(moduleId: "notes", verseId: scope.verseId(1), named: hint)
            XCTAssertEqual(note?.content, "new", hint ?? "none")
            XCTAssertEqual(note?.id, "personal-notes:1001001")
        }
    }

    /// An installed module can have several on a verse.
    func testNamedRowOfAnInstalledModuleWinsEvenWhenOlder() async throws {
        let store = try await installedNotes()
        try await UserModulesFixture.alter("class", in: store.database) { db in
            try db.execute(sql: """
                INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, content, last_modified)
                VALUES ('older', 'class', 1001001, 1, 1, 1, 'Older', 1), ('newer', 'class', 1001001, 1, 1, 1, 'Newer', 4000000000)
                """)
        }
        for (hint, content) in [("older", "Older"), ("newer", "Newer"), ("missing", "Newer"), (nil, "Newer")] {
            let note = try await store.note(moduleId: "class", verseId: scope.verseId(1), named: hint)
            XCTAssertEqual(note?.content, content, hint ?? "none")
        }
    }

    func testExactModuleAndRowIDs() async throws {
        let a = "Café", b = "Cafe\u{301}"
        let left = NotesScope(moduleId: a, book: 1, chapter: 1)
        let right = NotesScope(moduleId: b, book: 1, chapter: 1)
        XCTAssertNotEqual(left, right)
        let store = try await moved([a], rows: [row("one", module: a)]), library = store.database.phone.library
        let named = try await store.note(moduleId: a, verseId: left.verseId(1), named: a + ":1001001")
        XCTAssertTrue(LampExactID.same(try XCTUnwrap(named?.id), a + ":1001001"))
        try await store.saveChapter([.verse(1, content: "changed")], base: [], in: left)

        // The file system takes the two spellings for one name, so the
        // library has room for one. The other finds and changes nothing.
        do {
            try await library.createEditableModule(kind: .notes, name: "Other", id: b)
            XCTFail("Expected one module of the two spellings")
        } catch let error as LampLibraryError {
            guard case .reservedModuleIdentifier(let id) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(LampExactID.same(id, b))
        }
        do {
            _ = try await store.note(moduleId: b, verseId: right.verseId(1), named: nil)
            XCTFail("Expected no module of the second spelling")
        } catch ModuleSyncError.moduleNotFound(let id) {
            XCTAssertTrue(LampExactID.same(id, b))
        }
        do {
            try await store.saveChapter([.verse(1, content: "other")], base: [], in: right)
            XCTFail("Expected a refusal")
        } catch ModuleSyncError.moduleNotEditable(let id) {
            XCTAssertTrue(LampExactID.same(id, b))
        }
        let rows = try await held(in: store, a)
        XCTAssertEqual(rows.map(\.content), ["changed"])
        XCTAssertTrue(LampExactID.same(try XCTUnwrap(rows.first?.id), a + ":1001001"))
        try await setAside(store, module: a)
        let list = try await store.conflicts(droppingSettled: false)
        XCTAssertEqual(list?.conflicts.count, 1)
        XCTAssertTrue(LampExactID.same(try XCTUnwrap(list?.moduleId), a))
    }

    /// The first module's alone, by its ID.
    func testConflictListLocationsAndStoredPayload() async throws {
        let store = try await claimedNotes()
        try await store.database.phone.library.createEditableModule(kind: .notes, name: "Study", id: "study")
        try await setAside(store, module: "study")
        _ = try await threeConflicts(store)
        let result = try await store.conflicts(droppingSettled: false)
        let list = try XCTUnwrap(result)
        XCTAssertEqual(list.moduleId, "notes")
        XCTAssertEqual(list.conflicts.map(\.id), ["1001000", "1001001", "1001002"])
        XCTAssertEqual(list.conflicts.map(\.localEntry.content), ["local0", "local1", "local2"])
        XCTAssertEqual(list.conflicts.map(\.cloudEntry.content), ["cloud0", "cloud1", "cloud2"])
        XCTAssertEqual(list.conflicts.map(\.locationDescription), ["Genesis 1 - Introduction", "Genesis 1:1", "Genesis 1:2"])

        // What an earlier version stored, which the move still reads.
        struct Legacy: Encodable {
            let id: String
            let verseId: Int
            let localEntry: NoteEntry
            let cloudEntry: NoteEntry
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let old = try XCTUnwrap(list.conflicts.first)
        let data = try encoder.encode(Legacy(id: old.id, verseId: old.verseId,
                                             localEntry: old.localEntry, cloudEntry: old.cloudEntry))
        let payload = try encoder.encode(old)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(keys.keys.sorted(), ["cloudEntry", "id", "localEntry", "verseId"])
        XCTAssertEqual(payload, data)
        do {
            let decoded = try JSONDecoder().decode(NoteConflict.self, from: data)
            XCTAssertEqual(try encoder.encode(decoded), data)
        } catch {
            XCTFail("Cannot decode the old conflict: \(error)")
        }
    }

    @MainActor func testChoicesPublishOnlyAfterLastAndCannotResolveTwice() async throws {
        let store = try await claimedNotes()
        _ = try await threeConflicts(store)
        let manager = try XCTUnwrap(store.manager as? FixtureManager)
        try await manager.reloadPendingModuleConflicts()
        let list = manager.pendingConflicts
        XCTAssertEqual(list.map(\.id), ["1001000", "1001001", "1001002"])
        for (index, choice) in [ConflictResolution.keepLocal, .keepCloud, .keepBoth].enumerated() {
            manager.resolveConflict(list[index], resolution: choice)
            try await manager.conflictTask?.value
            XCTAssertEqual(manager.scheduled.withLock { $0 }, index == 2 ? 1 : 0)
            let before = try await held(in: store)
            XCTAssertGreaterThan(before[index].lastModified.timeIntervalSince1970, 200)
            let again = try await store.resolve(list[index], in: "notes", keeping: .keepCloud)
            XCTAssertFalse(again)
            let after = try await held(in: store)
            XCTAssertEqual(after, before)
        }
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["local0", "cloud1", "local2\n\n[From other device]\ncloud2"])
    }

    @MainActor
    func testManagerRestoresRefusedChoice() async throws {
        let store = try await claimedNotes()
        try await setAside(store)
        try await file(of: store).write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse BEFORE INSERT ON personal_notes
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        let manager = FixtureManager(database: store.database)
        await manager.initialConflictLoad?.value
        XCTAssertEqual(manager.pendingConflicts.map(\.id), ["1001001"])
        let conflict = try XCTUnwrap(manager.pendingConflicts.first)
        manager.resolveConflict(conflict, resolution: .keepCloud)
        XCTAssertTrue(manager.pendingConflicts.isEmpty)
        try await manager.conflictTask?.value
        XCTAssertEqual(manager.pendingConflicts.map(\.id), ["1001001"])
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["local"])
    }

    @MainActor
    func testResolveAllSavesAndRemovesEachInListOrder() async throws {
        let store = try await claimedNotes()
        let ids = try await threeConflicts(store)
        let file = try file(of: store)
        try await file.write { db in
            try db.execute(sql: """
                CREATE TABLE steps (step TEXT);
                CREATE TRIGGER saved AFTER INSERT ON personal_notes
                BEGIN INSERT INTO steps VALUES ('save ' || NEW.verse_id); END;
                CREATE TRIGGER removed AFTER DELETE ON sync_conflicts
                BEGIN INSERT INTO steps VALUES ('remove ' || OLD.id); END;
                """)
        }
        let manager = store.manager
        try await manager.reloadPendingModuleConflicts()
        XCTAssertEqual(manager.pendingConflicts.map(\.id), ids)
        manager.resolveAllConflicts(resolution: .keepCloud)
        XCTAssertTrue(manager.pendingConflicts.isEmpty)
        try await manager.conflictTask?.value
        let steps = try await file.read { try String.fetchAll($0, sql: "SELECT step FROM steps ORDER BY rowid") }
        XCTAssertEqual(steps, ids.flatMap { ["save \($0)", "remove personal-notes:\($0)"] })
        XCTAssertTrue(manager.pendingConflicts.isEmpty)
        XCTAssertNil(manager.conflictModuleId)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["cloud0", "cloud1", "cloud2"])
    }

    @MainActor
    func testResolveAllRestoresListOrderWhenReloadAlsoFails() async throws {
        let store = try await claimedNotes()
        let ids = try await threeConflicts(store)
        let manager = store.manager
        try await manager.reloadPendingModuleConflicts()
        // Refuses both the choices and the reads that follow.
        try await file(of: store).write { try $0.execute(sql: "ALTER TABLE sync_conflicts RENAME COLUMN detected TO hidden") }
        manager.resolveAllConflicts(resolution: .keepLocal)
        XCTAssertTrue(manager.pendingConflicts.isEmpty)
        try await manager.conflictTask?.value
        XCTAssertEqual(manager.pendingConflicts.map(\.id), ids)
    }

    func testRestoredConflictsStayQuietAndLaterConflictsOpenBothSheets() async throws {
        let store = try await claimedNotes()
        await store.manager.initialConflictLoad?.value
        try store.database.write { try store.database.recordClaim(.devotional, in: $0) }
        func populate() async throws {
            try await setAside(store)
            try await setAsideWriting(store)
        }
        try await populate()
        // Capture both values before the detached read can publish on main.
        let (manager, notes, writings) = await MainActor.run {
            let manager = ModuleSyncManager(database: store.database)
            return (manager, manager.noteConflictState, manager.devotionalConflictState)
        }
        await manager.initialConflictLoad?.value
        XCTAssertEqual(manager.noteConflictState, .pending)
        XCTAssertEqual(manager.devotionalConflictState, .pending)
        XCTAssertFalse(manager.noteConflictState.shouldPresent(after: notes))
        XCTAssertFalse(manager.devotionalConflictState.shouldPresent(after: writings))

        try await store.database.phone.library.deleteVerseNote(id: "personal-notes:1001001")
        try await store.database.phone.library.deletePersonalDevotional(id: "entry")
        try await manager.reloadPendingModuleConflicts()
        let emptyNotes = manager.noteConflictState
        let emptyWritings = manager.devotionalConflictState
        try await populate()
        try await manager.reloadPendingModuleConflicts()
        XCTAssertTrue(manager.noteConflictState.shouldPresent(after: emptyNotes))
        XCTAssertTrue(manager.devotionalConflictState.shouldPresent(after: emptyWritings))
    }

    /// The library drops a pair with nothing left to choose, which leaves the
    /// next module's.
    func testReloadDropsSettledConflicts() async throws {
        let store = try await claimedNotes()
        let library = store.database.phone.library
        try await library.createEditableModule(kind: .notes, name: "Study", id: "study")
        try await setAside(store, module: "study")
        try await setAside(store)
        let manager = store.manager
        try await manager.reloadPendingModuleConflicts()
        XCTAssertEqual(manager.conflictModuleId, "notes")
        guard case let .note(_, cloud) = try await library.syncConflictCopies(id: "note:personal-notes:1001001")
        else { return XCTFail("Missing note pair") }
        try await library.saveVerseNote(cloud)
        try await manager.reloadPendingModuleConflicts()
        let left = try await storedNoteConflicts(store)
        XCTAssertEqual(left, ["study:1001001"])
        XCTAssertEqual(manager.conflictModuleId, "study")
        XCTAssertEqual(manager.pendingConflicts.map(\.id), ["1001001"])
    }

    @MainActor
    func testEmptyConflictReadIsOneRead() async throws {
        var store = try await claimedNotes()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.afterRead = { reads.withLock { $0 += 1 } }
        let empty = try await store.conflicts(droppingSettled: false)
        XCTAssertNil(empty)
        XCTAssertEqual(reads.withLock { $0 }, 1)
    }

    private actor FirstWrite {
        let started = AsyncStream<Void>.makeStream()
        private var waiting: CheckedContinuation<Void, Never>?
        private var used = false

        func hold() async {
            guard !used else { return }
            used = true
            await withCheckedContinuation { continuation in
                waiting = continuation
                started.continuation.finish()
            }
        }

        func release() { waiting?.resume() }
    }

    @concurrent private func originalNote() async throws -> NotesStore {
        try await moved(rows: [row("original")])
    }

    @MainActor
    private func paneFixture() async throws -> (NotesPane, NotesStore, FirstWrite) {
        var store = try await originalNote()
        let pane = NotesPane()
        let loaded = await pane.loadNote(scope, store: store)
        XCTAssertTrue(loaded)
        let gate = FirstWrite()
        store.beforeWrite = { await gate.hold() }
        return (pane, store, gate)
    }

    /// Also one that has asked for the chapter and not read it yet.
    @MainActor
    func testASaveTellsTheOtherPanesOnItsChapterEvenOneStillLoading() async throws {
        let (saver, store, gate) = try await paneFixture()
        let shows = NotesPane(), loading = NotesPane(), elsewhere = NotesPane()
        let next = NotesScope(moduleId: "notes", book: 1, chapter: 2)
        _ = await shows.loadNote(scope, store: store)
        for pane in [loading, elsewhere] { _ = await pane.loadNote(next, store: store) }

        saver.sections[0].content = "changed"
        saver.save(in: scope, store: store)
        for await _ in gate.started.stream {}
        // It waits for that save before it reads.
        let load = Task { await loading.loadNote(scope, store: store) }
        while !loading.isLoading { await Task.yield() }
        await gate.release()
        _ = await load.value
        XCTAssertEqual([saver, shows, loading, elsewhere].map(\.unseenNotes), [0, 1, 1, 0])
        XCTAssertEqual(loading.sections.map(\.content), ["changed"])
    }

    @MainActor
    func testPaneSavesInOrderAndReadsDraftAtStart() async throws {
        let (pane, store, gate) = try await paneFixture()
        var saved: [[String]] = []
        func record() { saved.append(pane.load.savedSections.map(\.content)) }
        pane.sections = [.verse(1, content: "first")]
        pane.save(in: scope, store: store, didSave: record)
        XCTAssertTrue(pane.isSaving)
        for await _ in gate.started.stream {}
        pane.sections = [.verse(1, content: "queued")]
        pane.save(in: scope, store: store, didSave: record)
        pane.sections[0].content = "second"
        pane.save(in: scope, store: store, lateEdit: (.verse(2, content: ""), "late"), didSave: record)
        await gate.release()
        await pane.waitForSaves()
        XCTAssertFalse(pane.isSaving)
        // The pane never showed verse 2. In its base, the next save would delete it.
        XCTAssertEqual(saved, [["first"], ["second"], ["second"]])
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["second", "late"])
    }

    @MainActor
    func testPaneDeleteThenRetypeUsesNewBase() async throws {
        let (pane, store, gate) = try await paneFixture()
        pane.sections = []
        let deletion = pane.save(in: scope, store: store)
        for await _ in gate.started.stream {}
        // Identical text is a new edit only against the just-deleted base.
        pane.sections = [.verse(1, content: "original")]
        pane.save(in: scope, store: store)
        await gate.release()
        await deletion.value
        await pane.waitForSaves()
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["original"])
        let ledger = try await store.database.phone.library.personalDeletionLedger()
        XCTAssertNotNil(ledger.entry(.note, "personal-notes:1001001")?.deletedAt)
    }

    @MainActor
    func testPaneCancelsOnlyDebounceWhileSavingAndQueued() async throws {
        let (pane, fixture, gate) = try await paneFixture()
        var store = fixture
        store.beforeWrite = {
            await gate.hold()
            try Task.checkCancellation()
        }
        var saved: [String] = []
        func flush(_ text: String) {
            pane.sections[0].content = text
            pane.scheduleSave(store: store)
            pane.flushNotes(store: store) { saved.append(pane.load.savedSections[0].content) }
        }
        flush("started")
        for await _ in gate.started.stream {}
        flush("queued")
        // Another keystroke replaces the debounce while both writes are
        // outstanding. The queued write reads this latest draft at its start.
        pane.scheduleSave(store: store)
        let debounce = try XCTUnwrap(pane.saveTask)
        pane.sections[0].content = "latest"
        pane.scheduleSave(store: store)
        XCTAssertTrue(debounce.isCancelled)
        pane.flushNotes(store: store)
        await gate.release()
        await pane.waitForSaves()
        XCTAssertEqual(saved, ["started", "latest"])
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["latest"])
    }

    @MainActor
    func testPaneSaveAfterFailedLoadDoesNotBlockNextLoad() async throws {
        let store = try await originalNote()
        let pane = NotesPane()
        let failed = Task { await pane.loadNote(scope, store: store) }
        failed.cancel()
        let loaded = await failed.value
        XCTAssertFalse(loaded)
        XCTAssertNil(pane.load.scope)

        pane.scheduleSave(store: store)
        let applied = await pane.loadNote(scope, store: store)
        XCTAssertTrue(applied)
        XCTAssertEqual(pane.load.scope, scope)
        XCTAssertEqual(pane.sections.map(\.content), ["original"])
        XCTAssertFalse(pane.hasUnsavedNotes)
    }

    @MainActor
    func testPaneChapterSwitchRetriesWriteThatFailsDuringSwitch() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let (pane, store, gate) = try await paneFixture()
        var failing = store
        failing.beforeWrite = {
            await gate.hold()
            throw CocoaError(.fileWriteUnknown)
        }
        pane.sections[0].content = "in flight"
        pane.save(in: scope, store: failing)
        for await _ in gate.started.stream {}
        let next = NotesScope(moduleId: scope.moduleId, book: scope.book, chapter: 2)
        let request = Task.immediate { await pane.loadNote(next, store: store) }
        XCTAssertTrue(pane.isLoading)
        XCTAssertTrue(pane.isSaving)
        await gate.release()

        let switched = await request.value
        XCTAssertTrue(switched)
        XCTAssertEqual(pane.load.scope, next)
        XCTAssertFalse(pane.hasUnsavedNotes)
        let rows = try await store.chapter(scope)
        XCTAssertEqual(rows.map(\.content), ["in flight"])
    }

    @MainActor
    func testPaneChapterSwitchRetriesFailedSave() async throws {
        let (pane, fixture, _) = try await paneFixture()
        var store = fixture
        let refused = OSAllocatedUnfairLock(initialState: false)
        store.beforeWrite = {
            if refused.withLock({ value in
                defer { value = true }
                return !value
            }) { throw CocoaError(.fileWriteUnknown) }
        }
        pane.sections[0].content = "carry me"
        pane.scheduleSave(store: store)
        pane.flushNotes(store: store)
        await pane.waitForSaves()
        XCTAssertTrue(pane.hasUnsavedNotes)
        XCTAssertEqual(pane.load.savedSections.map(\.content), ["original"])
        let next = NotesScope(moduleId: scope.moduleId, book: scope.book, chapter: 2)
        let switched = await pane.loadNote(next, store: store)
        XCTAssertTrue(switched)
        XCTAssertEqual(pane.load.scope, next)
        XCTAssertFalse(pane.hasUnsavedNotes)
        let rows = try await store.chapter(scope)
        XCTAssertEqual(rows.map(\.content), ["carry me"])
    }

    @MainActor
    func testPaneKeepsDraftWhenSwitchCannotSave() async throws {
        let (pane, fixture, _) = try await paneFixture()
        var store = fixture
        store.beforeWrite = { throw CocoaError(.fileWriteUnknown) }
        let next = NotesScope(moduleId: scope.moduleId, book: scope.book, chapter: 2)
        await pane.save(in: next, store: store, lateEdit: (.verse(1, content: ""), "elsewhere")).value
        XCTAssertFalse(pane.hasUnsavedNotes)
        pane.sections[0].content = "keep me"
        pane.scheduleSave(store: store)
        let switched = await pane.loadNote(next, store: store)
        XCTAssertFalse(switched)
        XCTAssertFalse(pane.isLoading)
        XCTAssertTrue(pane.hasUnsavedNotes)
        XCTAssertEqual(pane.load.scope, scope)
        XCTAssertEqual(pane.sections.map(\.content), ["keep me"])
    }

    @MainActor
    func testPaneFailedSaveLeavesEditForNextSave() async throws {
        let (pane, store, gate) = try await paneFixture()
        let file = try file(of: store)
        try await file.write {
            try $0.execute(sql: """
                CREATE TRIGGER refuse BEFORE INSERT ON personal_notes
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        pane.sections[0].content = "carry me"
        let first = pane.save(in: scope, store: store)
        for await _ in gate.started.stream {}
        await gate.release()
        await first.value
        XCTAssertEqual(pane.load.savedSections.map(\.content), ["original"])
        try await file.write { try $0.execute(sql: "DROP TRIGGER refuse") }
        pane.sections.append(.verse(2, content: "next"))
        await pane.save(in: scope, store: store).value
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), ["carry me", "next"])
    }

    @MainActor
    func testPaneLoadDuringSaveAppliesAfterIt() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let (pane, store, gate) = try await paneFixture()
        pane.sections[0].content = "first"
        pane.save(in: scope, store: store)
        for await _ in gate.started.stream {}
        pane.sections[0].content = "second"
        pane.save(in: scope, store: store)
        let request = Task.immediate { await pane.loadNote(scope, store: store) }
        XCTAssertTrue(pane.isLoading)
        XCTAssertTrue(pane.isSaving)
        await gate.release()
        let applied = await request.value
        XCTAssertTrue(applied)
        XCTAssertFalse(pane.isSaving)
        XCTAssertEqual(pane.sections.map(\.content), ["second"])
        XCTAssertEqual(pane.load.savedSections.map(\.content), ["second"])
    }

    /// My Notes keeps a folder for each verse, and any other module one for
    /// all of its own.
    func testPicturesStayInTheLibraryAndOnlyMyNotesMoves() async throws {
        let files = FileManager.default
        let documents = try XCTUnwrap(files.urls(for: .documentDirectory, in: .userDomainMask).first)
        let media = documents.appendingPathComponent("NoteMedia")
        func paths() throws -> [String]? {
            guard files.fileExists(atPath: media.path) else { return nil }
            return try files.subpathsOfDirectory(atPath: media.path).sorted()
        }
        let before = try paths()
        defer { XCTAssertEqual(try paths(), before) }

        let store = try await claimedNotes()
        let root = store.database.phone.library.rootURL.appendingPathComponent("Media/Notes")
        for (id, from, to) in [("notes", "1001001", "1001002"), ("group", "module-group", "module-group")] {
            let folder = try store.pictureFolder(moduleId: id, verseId: 1_001_001)
            XCTAssertEqual(folder.standardizedFileURL.path, root.appendingPathComponent(from).standardizedFileURL.path)
            let (json, ref) = try picture(store, module: id)
            XCTAssertEqual(store.pictures(json, moduleId: id, verseId: 1_001_001)[ref.id]?.path,
                           root.appendingPathComponent(from).appendingPathComponent(ref.filename).path)
            try store.movePictures(moduleId: id, from: 1_001_001, to: 1_001_002)
            XCTAssertEqual(store.pictures(json, moduleId: id, verseId: 1_001_002)[ref.id]?.path,
                           root.appendingPathComponent(to).appendingPathComponent(ref.filename).path)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path).sorted(), ["1001001", "1001002", "module-group"])
        XCTAssertFalse(files.fileExists(atPath: store.database.documentsURL.appendingPathComponent("NoteMedia").path))
    }

    func testMarkdownAndImportDates() async throws {
        let store = try await claimedNotes()
        let count = try await store.importNotes([
            .init(verseId: scope.verseId(2), content: "Second.", lastModified: 123),
            .init(verseId: scope.verseId(1), content: "Old.", lastModified: 4_000_000_000)
        ], into: "notes", named: "Study")
        XCTAssertEqual(count, 2)
        let imported = try await MarkdownConverter.importNotesFromMarkdown(
            "## Genesis 1:1\nFirst.", moduleId: "notes", store: store
        )
        XCTAssertEqual(imported, 1)
        let headings = try await MarkdownConverter.importNotesFromMarkdown(
            "## John\n### Chapter 1\n#### Introduction\n**Title:** Study", moduleId: "notes", store: store
        )
        XCTAssertEqual(headings, 1)
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map { Int($0.lastModified.timeIntervalSince1970) }, [4_000_000_001, 123])
        XCTAssertEqual(rows.map(\.content), ["First.", "Second."])
        let text = try await MarkdownConverter.exportNotesToMarkdown(moduleId: "notes", store: store)
        XCTAssertEqual(text, "# My Notes\n\n> Personal Bible study notes\n\n---\n\n## Genesis\n\n### Chapter 1\n\n#### 1:1\n\nFirst.\n\n#### 1:2\n\nSecond.\n\n")
    }

    func testResetRecordsEveryDeletionAndKeepsModule() async throws {
        let store = try await moved(["group"], rows: [
            row("a"), row("b", verse: 2), row("c", module: "group"), row("d", verse: 2, module: "group")
        ])
        try await store.reset(moduleId: "group")
        let group = try await held(in: store, "group"), mine = try await held(in: store)
        XCTAssertEqual(group.map(\.content), [])
        XCTAssertEqual(mine.map(\.content), ["a", "b"])
        try await store.reset(moduleId: "notes")
        let rows = try await held(in: store)
        XCTAssertEqual(rows.map(\.content), [])
        let modules = try await store.database.phone.library.editableModules(kind: .notes)
        XCTAssertEqual(modules.map(\.id), ["group"])
        XCTAssertEqual(try store.database.registry.getAllModules(type: .notes).map(\.id).sorted(), ["group", "notes"])
        let recorded = try await deleted(in: store)
        XCTAssertEqual(recorded, ["group:1001001", "group:1001002", "personal-notes:1001001", "personal-notes:1001002"])
    }

    @MainActor func testPublishAsksForAPassAndASaveDoesNot() async throws {
        let store = try await claimedNotes(), manager = try XCTUnwrap(store.manager as? FixtureManager)
        try await store.saveChapter([.general(content: "Introduction")], base: [], in: scope)
        XCTAssertEqual(manager.scheduled.withLock { $0 }, 0)
        try await store.publish(moduleId: "notes")
        XCTAssertEqual(manager.scheduled.withLock { $0 }, 1)
    }
}

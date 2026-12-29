//
//  DevotionalFolderTransferTests.swift
//  Lamp BibleTests
//
//  The folder way in and out: writings dropped into an Import folder as
//  Markdown, and written back out to an Export folder. What the Import folder
//  holds is planned by core's writing import and offered for review; nothing
//  in it is written or deleted, and importing it again updates what it made.
//

import GRDB
import LampCore
import XCTest
@testable import Lamp_Bible

final class DevotionalFolderTransferTests: XCTestCase {
    private var manager: DevotionalImportExportManager!
    private var folder: URL!
    private let moduleId = "folder-transfer"
    private var store: WritingStore!
    private var defaults: UserDefaults!
    private var suiteName: String!

    private final class Quiet: ModuleSyncManager {
        override func scheduleLibraryPass() async {}
    }

    override func setUp() async throws {
        manager = DevotionalImportExportManager.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("devotional-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suiteName = "folder-transfer-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        try await open()
    }

    /// A library that took these in as the app converted it.
    private func open(_ writings: Devotional...) async throws {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(
            id: moduleId, type: .devotional, name: "Folder transfers", filePath: "\(moduleId).lamp", isEditable: true
        ))
        for writing in writings { try database.saveDevotionalEntry(DevotionalEntry(from: writing, moduleId: moduleId)) }
        try await UserModulesFixture.move([.devotional], in: database)
        let manager = Quiet(database: database)
        await manager.initialConflictLoad?.value
        store = WritingStore(database: database, manager: manager)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// What the folder offers now.
    private func offered() async -> PendingWritingImport? {
        await WritingDropFolder.pendingImport(in: folder, defaults: defaults, store: store)
    }

    /// What the folder offers now, which a test expects there to be.
    private func offeredImport(file: StaticString = #filePath, line: UInt = #line) async throws -> PendingWritingImport {
        let pending = await offered()
        return try XCTUnwrap(pending, "The folder offered nothing", file: file, line: line)
    }

    /// Imports what the sheet ticks to begin with.
    @discardableResult
    private func importTicked(_ pending: PendingWritingImport) async throws -> LampWritingImportResult {
        try await WritingImporter.apply(
            pending, selecting: Set(pending.plan.items.filter(\.importsByDefault).map(\.id)), into: moduleId, in: store
        )
    }

    func testPortablePictureExportsBesideTheMarkdown() throws {
        let id = UUID().uuidString
        let source = store.database.phone.library.rootURL.appendingPathComponent("Media/Devotionals/\(id)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let bytes = Data([4, 6])
        try bytes.write(to: source.appendingPathComponent("map.jpg"))
        var row = DevotionalEntry(id: id, moduleId: moduleId, title: "Map", content: "", lastModified: 1)
        row.contentJson = "![Map](lamp-media://\(id)/map.jpg)"
        let output = try manager.exportDevotional(XCTUnwrap(row.toDevotional()), moduleId: moduleId, to: folder, store: store)
        XCTAssertTrue(try String(contentsOf: output, encoding: .utf8).contains("![Map](media/map.jpg)"))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("media/map.jpg")), bytes)
    }

    /// A deck beside a writing is refused on the phone, which keeps no decks
    /// of its own, while its writing comes in; the Mac imports the deck.
    func testADeckBesideAWritingIsLeftToTheMac() async throws {
        _ = try write("# Watch\n\nBe ready.", named: "watch.md")
        let deck = LampPresentationDeck(id: "deck-watch", title: "Watch", slides: [
            LampPresentationSlide(layout: .title, blocks: [.init(kind: .title, text: "Watch")]),
        ])
        try JSONEncoder().encode(deck).write(to: folder.appendingPathComponent("watch.lampdeck"))

        let imports = try await store.importStore(newWritingsInto: moduleId)
        let plan = try await LampWritingImport.plan(LampWritingImport.files(at: folder), in: imports, workspace: LampWritingImportNoWorkspace())
        XCTAssertEqual(plan.items.map(\.kind), [.writing, .deck])
        XCTAssertEqual(plan.items.map(\.action), [.create, .rejected])
        XCTAssertEqual(plan.items[1].errors, ["Decks are imported on the Mac."])
        XCTAssertFalse(imports.supportsDecks)

        let result = try await LampWritingImport.apply(plan, selecting: Set(plan.items.map(\.id)), to: imports, workspace: LampWritingImportNoWorkspace())
        XCTAssertEqual(result.imported.map(\.kind), [.writing])
        XCTAssertTrue(result.undo.decks.isEmpty)
        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.title), ["Watch"])
        do {
            _ = try await imports.saveImportedDeck(deck, assets: [:], expecting: nil)
            XCTFail("The phone imported a deck")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Decks are imported on the Mac.")
        }
    }

    /// A writing's documents and sources are the Mac's too: their row is
    /// refused here, shown under Imported on the Mac rather than among the
    /// files that cannot be imported, and the writing still comes in, alone
    /// counted as imported.
    func testAWritingsDocumentsAndSourcesAreLeftToTheMac() async throws {
        _ = try write("# Watch\n\nBe ready.", named: "watch.md")
        _ = try write("# Outline\n\n1. Watch", named: "outline.md")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("research"), withIntermediateDirectories: true)
        _ = try write("A made-up note.", named: "research/note.txt")
        _ = try write("""
            {"writings": [{"file": "watch.md", "documents": [{"file": "outline.md"}], "sources": [{"folder": "research"}]}]}
            """, named: "lamp-import.json")

        let imports = try await store.importStore(newWritingsInto: moduleId)
        let plan = try await LampWritingImport.plan(
            LampWritingImport.files(at: folder), in: imports, workspace: LampWritingImportNoWorkspace()
        )
        XCTAssertEqual(plan.items.map(\.kind), [.writing, .workspace])
        XCTAssertEqual(plan.items.map(\.action), [.create, .rejected])
        XCTAssertEqual(plan.items[1].errors, ["Documents and sources are imported on the Mac."])
        let sections = WritingImportSheet.sections.filter { _, holds in holds(plan.items[1]) }.map(\.title)
        XCTAssertEqual(sections, ["Imported on the Mac"])
        XCTAssertEqual(WritingImportSheet.workspaceFacts(plan.items[1].workspace), "1 document, 1 source")

        let result = try await LampWritingImport.apply(
            plan, selecting: Set(plan.items.map(\.id)), to: imports, workspace: LampWritingImportNoWorkspace()
        )
        XCTAssertEqual(result.imported.map(\.kind), [.writing])
        XCTAssertEqual(result.outcomes.map(\.state), [.imported, .rejected])
        XCTAssertNil(result.undo.workspaceFiles)
        XCTAssertEqual(WritingImporter.summary(of: result).title, "1 writing imported")
        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.title), ["Watch"])
    }

    // MARK: - Helpers

    private func write(_ contents: String, named name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// As core reads them, by title.
    private func storedEntries() async throws -> [LampDevotional] {
        try await store.database.phone.library.devotionals(moduleID: moduleId).sorted { $0.title < $1.title }
    }

    /// Another device's edit of the only writing here, as a sync takes it in.
    private func edit(content: String? = nil, summary: String? = nil) async throws {
        let entries = try await storedEntries()
        let held = try XCTUnwrap(entries.first)
        try await store.database.phone.library.savePersonalDevotional(LampDevotional(
            id: held.id, moduleID: held.moduleID, moduleName: held.moduleName, title: held.title,
            summary: summary ?? held.summary, content: content ?? held.content, created: held.created,
            lastModified: held.lastModified, isEditable: true
        ), preserveLastModified: true)
    }

    private func makeDevotional(id: String? = nil, title: String = "Walking by Faith") -> Devotional {
        Devotional(
            meta: DevotionalMeta(
                id: id ?? "folder-\(title.replacingOccurrences(of: " ", with: "-"))",
                title: title,
                author: "John Smith",
                date: "2026-01-18",
                tags: ["faith"]
            ),
            content: .blocks([.paragraph("The journey of faith is not always easy.")])
        )
    }

    // MARK: - Import

    func testAMarkdownFileInTheFolderIsOfferedAndBecomesAWriting() async throws {
        let url = try write("""
            ---
            title: "Dropped In"
            author: "John Smith"
            tags: ["hope"]
            ---

            Hope begins here.
            """, named: "dropped.md")

        let pending = try await offeredImport()
        XCTAssertEqual(pending.plan.items.map(\.action), [.create])
        XCTAssertEqual(pending.plan.items.map(\.title), ["Dropped In"])
        let before = try await storedEntries()
        XCTAssertEqual(before, [], "Nothing is written until the person imports")

        let result = try await importTicked(pending)

        XCTAssertEqual(result.imported.count, 1)
        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.title), ["Dropped In"])
        XCTAssertEqual(stored.first?.author, "John Smith")
        XCTAssertEqual(stored.first?.tags, ["hope"])
        XCTAssertEqual(stored.first?.content, "Hope begins here.")
        XCTAssertEqual(stored.first?.id, pending.plan.items.first?.writingID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "The person's file is left where it is")
    }

    /// The point of a path's id: the same file imported again, changed, is
    /// the same writing changed, not a second one.
    func testAFileChangedAndImportedAgainUpdatesItsWriting() async throws {
        let url = try write("---\ntitle: \"Once\"\nlastModified: 2026-01-01\n---\n\nFirst draft.", named: "once.md")
        try await importTicked(try await offeredImport())

        try "---\ntitle: \"Once\"\nlastModified: 2026-02-01\n---\n\nSecond draft.".write(to: url, atomically: true, encoding: .utf8)
        let pending = try await offeredImport()
        XCTAssertEqual(pending.plan.items.map(\.action), [.update])
        XCTAssertEqual(pending.plan.items.first?.changes, ["text"])
        try await importTicked(pending)

        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.content), ["Second draft."])
    }

    /// A folder already seen as it is isn't put in front of the person again,
    /// imported from or cancelled; one with nothing new is never shown.
    func testAFolderAlreadySeenIsNotOfferedAgain() async throws {
        _ = try write("---\ntitle: \"Seen\"\n---\n\nBody.", named: "seen.md")
        let pending = try await offeredImport()
        WritingDropFolder.reviewed(pending, defaults: defaults)
        let again = await offered()
        XCTAssertNil(again)

        // Imported, then looked at afresh: everything is unchanged.
        try await importTicked(pending)
        defaults.removeObject(forKey: WritingDropFolder.reviewedKey)
        let afresh = await offered()
        XCTAssertNil(afresh)
    }

    /// A file that cannot be imported is shown, with why, and stops nothing
    /// beside it.
    func testAFileThatCannotBeImportedIsShownAndStopsNothing() async throws {
        let broken = try write("---\nid: bad/id\ntitle: \"Broken\"\n---\n\nBody.", named: "broken.md")
        _ = try write("---\ntitle: \"Good\"\n---\n\nBody.", named: "good.md")

        let pending = try await offeredImport()
        let byTitle = Dictionary(uniqueKeysWithValues: pending.plan.items.map { ($0.title, $0) })
        XCTAssertEqual(byTitle["Good"]?.action, .create)
        XCTAssertEqual(byTitle["Broken"]?.action, .rejected)
        XCTAssertFalse(byTitle["Broken"]?.errors.isEmpty ?? true)
        try await importTicked(pending)

        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.title), ["Good"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
    }

    /// A writing kept as blocks, headings among them, written out and dropped
    /// back unchanged, still reads as unchanged, and keeps its blocks.
    func testABlockWritingComesBackUnchanged() async throws {
        let devotional = Devotional(
            meta: DevotionalMeta(id: "folder-blocks", title: "Grace", lastModified: 1_700_000_000),
            content: .blocks([.heading("Grace Abounds", level: 2), .paragraph("Where sin increased.")])
        )
        try await open(devotional)
        _ = try manager.exportDevotional(devotional, moduleId: moduleId, to: folder, store: store)

        let files = try LampWritingImport.files(at: folder)
        let imports = try await store.importStore(newWritingsInto: moduleId)
        let plan = try await LampWritingImport.plan(files, in: imports, workspace: LampWritingImportNoWorkspace(), comparingWithLibrary: true)

        XCTAssertEqual(plan.items.map(\.action), [.unchanged], "\(plan.items.map(\.changes))")
    }

    /// A change outside its text — a link added to the summary by sync —
    /// still stops an import planned before it.
    func testAChangeOnlyTheSummaryShowsIsKept() async throws {
        let url = try write("---\ntitle: \"Draft\"\nsummary: \"In short.\"\nlastModified: 2026-01-01\n---\n\nFirst.", named: "draft.md")
        try await importTicked(try await offeredImport())
        try "---\ntitle: \"Draft\"\nsummary: \"In short.\"\nlastModified: 2026-02-01\n---\n\nFrom the file.".write(to: url, atomically: true, encoding: .utf8)
        let pending = try await offeredImport()
        XCTAssertEqual(pending.plan.items.map(\.action), [.update])

        try await edit(summary: "In [short](https://example.org).")
        let result = try await importTicked(pending)

        XCTAssertEqual(result.refused.map(\.title), ["Draft"])
        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.summary), ["In [short](https://example.org)."])
        XCTAssertEqual(stored.map(\.content), ["First."])
    }

    /// A subscription's writing is someone else's: a file carrying its id
    /// never writes over it.
    func testASubscriptionsWritingIsNeverWrittenOver() async throws {
        let library = store.database.phone.library
        let theirs = LampDevotional(
            id: "their-words", moduleID: "daily", moduleName: "Daily", title: "Their Words", content: "As they wrote it.",
            lastModified: Date(timeIntervalSince1970: 42)
        )
        let file = store.database.documentsURL.appendingPathComponent("daily.lamp")
        try LampPersonalWritingFile.archive([theirs], moduleID: "daily", name: "Daily").write(to: file)
        try await library.install(from: file)
        _ = try write("---\nid: their-words\ntitle: \"Mine Now\"\n---\n\nOverwritten.", named: "theirs.md")

        // Planned as Writing's import would: the drop folder doesn't put a
        // sheet up for a file there's nothing to choose about.
        let offered = await offered()
        XCTAssertNil(offered)
        let pending = try await WritingImporter.plan([folder], in: store)
        XCTAssertEqual(pending.plan.items.map(\.action), [.rejected])
        XCTAssertEqual(pending.plan.items.first?.errors, [
            "“Their Words” belongs to a subscription or a collection you can’t edit, so an import can’t change it.",
        ])
        try await WritingImporter.apply(pending, selecting: Set(pending.plan.items.map(\.id)), into: moduleId, in: store)

        let kept = try await library.devotional(moduleID: "daily", id: "their-words")
        XCTAssertEqual(kept?.title, "Their Words")
        XCTAssertEqual(kept?.content, "As they wrote it.")
        let own = try await library.heldWritingIDs()
        XCTAssertEqual(own, [])
    }

    /// An edit made after the plan, by sync or in the editor, is kept: the
    /// import refuses to write over a copy it didn't compare with.
    func testAnEditMadeWhileTheSheetIsOpenIsKept() async throws {
        let url = try write("---\ntitle: \"Draft\"\nlastModified: 2026-01-01\n---\n\nFirst.", named: "draft.md")
        try await importTicked(try await offeredImport())
        try "---\ntitle: \"Draft\"\nlastModified: 2026-02-01\n---\n\nFrom the file.".write(to: url, atomically: true, encoding: .utf8)
        let pending = try await offeredImport()
        XCTAssertEqual(pending.plan.items.map(\.action), [.update])

        try await edit(content: "Edited meanwhile.")
        let result = try await importTicked(pending)

        XCTAssertEqual(result.imported.count, 0)
        XCTAssertEqual(result.refused.map(\.title), ["Draft"])
        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.content), ["Edited meanwhile."])
    }

    /// A footnote in the file stays a footnote: core keeps it in the body,
    /// which the phone reads back as the Markdown it was.
    func testAFootnoteInTheFileStaysAFootnote() async throws {
        _ = try write("---\ntitle: \"Noted\"\n---\n\n## Grace\n\nGrace abounds.[^1]\n\n[^1]: Romans 5:20.", named: "noted.md")

        try await importTicked(try await offeredImport())

        let stored = try await storedEntries()
        XCTAssertEqual(stored.map(\.content), ["## Grace\n\nGrace abounds.[^1]\n\n[^1]: Romans 5:20."])
        let rows = try await store.all(moduleId: moduleId)
        let devotional = try XCTUnwrap(rows.first?.toDevotional())
        let markdown = MarkdownDevotionalConverter.contentToMarkdown(devotional)
        XCTAssertTrue(markdown.contains("## Grace"), markdown)
        XCTAssertTrue(markdown.contains("[^1]: Romans 5:20."), markdown)
    }

    /// The Mac's footnotes, which core stores apart from the body as one
    /// string of definitions, read as footnotes rather than being dropped.
    func testTheMacsStoredFootnotesAreRead() throws {
        let stored = try XCTUnwrap(LampPersonalFile.jsonFragment(
            "[^b]: Romans 5:20.\n    Where sin increased.\n[^a]: Ephesians 2:8."
        ))
        let footnotes = try XCTUnwrap(Devotional.footnotesText(fromStoredJSON: stored).flatMap(Devotional.footnotes(in:)))
        XCTAssertEqual(footnotes.map(\.id), ["b", "a"])
        XCTAssertEqual(footnotes.first?.content, .plain("Romans 5:20.\nWhere sin increased."))
    }

    /// A picture whose file iCloud hasn't brought down yet doesn't settle the
    /// folder as seen: once it's here, the writing is offered.
    func testAFolderStillDownloadingIsNotSettled() async throws {
        _ = try write("---\ntitle: \"Pictured\"\n---\n\n![](media/photo.png)", named: "pictured.md")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("media"), withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("media/.photo.png.icloud"))

        let early = await offered()
        XCTAssertNil(defaults.string(forKey: WritingDropFolder.reviewedKey), "Not settled while a file is on its way")
        _ = early
    }

    /// Anything that is not Markdown is left alone — the folder is shared with
    /// whatever else the person keeps there.
    func testFilesThatAreNotMarkdownAreLeftAlone() async throws {
        let other = try write("{}", named: "notes.json")

        let pending = await offered()

        XCTAssertNil(pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testAnEmptyFolderOffersNothing() async throws {
        let pending = await offered()
        XCTAssertNil(pending)
    }

    /// A folder that is not there yet is made, so the person has somewhere to
    /// drop files next time.
    func testAMissingFolderIsCreatedRatherThanFailing() async throws {
        let missing = folder.appendingPathComponent("Import", isDirectory: true)

        let pending = await WritingDropFolder.pendingImport(in: missing, defaults: defaults, store: store)

        XCTAssertNil(pending)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: missing.path, isDirectory: &isDirectory
        ))
        XCTAssertTrue(isDirectory.boolValue)
    }

    // MARK: - The earlier folder name

    /// `Import/Devotionals`, from before writing was renamed, is moved to
    /// `Import/Writing` whole, and what it holds is offered from there.
    func testAnEarlierDevotionalsFolderIsMovedToWritingAndOffered() async throws {
        let fileManager = FileManager.default
        let earlier = folder.appendingPathComponent("Devotionals", isDirectory: true)
        let current = folder.appendingPathComponent("Writing", isDirectory: true)
        try fileManager.createDirectory(at: earlier.appendingPathComponent("media"), withIntermediateDirectories: true)
        try "---\ntitle: \"Moved\"\nlastModified: 2026-02-01\n---\n\nFrom the old folder."
            .write(to: earlier.appendingPathComponent("moved.md"), atomically: true, encoding: .utf8)
        try Data([1]).write(to: earlier.appendingPathComponent("media/photo.png"))

        let pending = await WritingDropFolder.pendingImport(in: current, earlierFolder: earlier, defaults: defaults, store: store)

        XCTAssertFalse(fileManager.fileExists(atPath: earlier.path))
        XCTAssertTrue(fileManager.fileExists(atPath: current.appendingPathComponent("moved.md").path))
        XCTAssertTrue(fileManager.fileExists(atPath: current.appendingPathComponent("media/photo.png").path))
        XCTAssertEqual(try XCTUnwrap(pending).plan.items.map(\.title), ["Moved"])
    }

    /// Where both folders hold something, nothing is moved or merged, so no
    /// writing is parted from its pictures; an empty earlier folder, as an
    /// older Lamp makes, is removed, and an empty new one gives way.
    func testFoldersThatBothHoldSomethingAreLeftAsTheyAre() throws {
        let fileManager = FileManager.default
        let earlier = folder.appendingPathComponent("Devotionals", isDirectory: true)
        let current = folder.appendingPathComponent("Writing", isDirectory: true)
        try fileManager.createDirectory(at: earlier, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: current, withIntermediateDirectories: true)
        try "old".write(to: earlier.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)
        try "new".write(to: current.appendingPathComponent("new.md"), atomically: true, encoding: .utf8)

        DevotionalImportExportManager.moveEarlierFolder(from: earlier, to: current)

        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: earlier.path), ["old.md"])
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: current.path), ["new.md"])

        // Emptied, the earlier folder goes, `.DS_Store` and all.
        try fileManager.removeItem(at: earlier.appendingPathComponent("old.md"))
        try Data().write(to: earlier.appendingPathComponent(".DS_Store"))
        DevotionalImportExportManager.moveEarlierFolder(from: earlier, to: current)
        XCTAssertFalse(fileManager.fileExists(atPath: earlier.path))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: current.path), ["new.md"])
    }

    /// A new folder made empty, at a look before anything was dropped in,
    /// gives way to the earlier folder with everything in it.
    func testAnEmptyNewFolderGivesWayToTheEarlierOne() throws {
        let fileManager = FileManager.default
        let earlier = folder.appendingPathComponent("Devotionals", isDirectory: true)
        let current = folder.appendingPathComponent("Writing", isDirectory: true)
        try fileManager.createDirectory(at: earlier, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: current, withIntermediateDirectories: true)
        try "old".write(to: earlier.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)

        DevotionalImportExportManager.moveEarlierFolder(from: earlier, to: current)

        XCTAssertFalse(fileManager.fileExists(atPath: earlier.path))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: current.path), ["old.md"])
    }

    /// A folder named `.DS_Store` is not Finder's file, and isn't removed.
    func testAFolderNamedLikeFindersFileIsKept() throws {
        let fileManager = FileManager.default
        let earlier = folder.appendingPathComponent("Devotionals", isDirectory: true)
        let current = folder.appendingPathComponent("Writing", isDirectory: true)
        try fileManager.createDirectory(at: earlier.appendingPathComponent(".DS_Store"), withIntermediateDirectories: true)
        try "kept".write(to: earlier.appendingPathComponent(".DS_Store/kept.md"), atomically: true, encoding: .utf8)
        try fileManager.createDirectory(at: current, withIntermediateDirectories: true)
        try "new".write(to: current.appendingPathComponent("new.md"), atomically: true, encoding: .utf8)

        DevotionalImportExportManager.moveEarlierFolder(from: earlier, to: current)

        XCTAssertTrue(fileManager.fileExists(atPath: earlier.appendingPathComponent(".DS_Store/kept.md").path))
    }

    // MARK: - Export

    func testAWritingIsWrittenOutAsMarkdownNamedAfterIt() throws {
        let url = try manager.exportDevotional(
            makeDevotional(), moduleId: moduleId, to: folder, store: store
        )

        XCTAssertEqual(url.lastPathComponent, "Walking by Faith.md")
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(contents.contains("title: \"Walking by Faith\""))
        XCTAssertTrue(contents.contains("The journey of faith is not always easy."))
    }

    func testEveryWritingIsWrittenOutAsItsOwnFile() throws {
        let devotionals = ["First Light", "Second Wind", "Third Day"].map {
            makeDevotional(title: $0)
        }

        let urls = try manager.exportAllDevotionals(
            devotionals, moduleId: moduleId, to: folder, store: store
        )

        XCTAssertEqual(
            urls.map(\.lastPathComponent).sorted(),
            ["First Light.md", "Second Wind.md", "Third Day.md"]
        )
        for url in urls {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    /// Titles alike, or alike once what a file name can't hold is taken out,
    /// each keep a file of their own.
    func testWritingsOfOneTitleAreWrittenOutApart() throws {
        let titles = ["Morning", "morning", "A/B", "A:B", "Morning 2", "Caf\u{E9}", "Cafe\u{301}", "Stra\u{DF}e", "Strasse"]
        let ids = titles.indices.map { "writing-\($0)" }
        let urls = try manager.exportAllDevotionals(
            zip(titles, ids).map { makeDevotional(id: $1, title: $0) }, moduleId: moduleId, to: folder, store: store
        )
        XCTAssertEqual(urls.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }, [
            "Morning.md", "morning 2.md", "A-B.md", "A-B 2.md", "Morning 2 2.md", "Caf\u{E9}.md", "Caf\u{E9} 2.md",
            "Stra\u{DF}e.md", "Strasse 2.md",
        ])
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
        XCTAssertEqual(files.count, titles.count)
        for (url, id) in zip(urls, ids) {
            XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(id), id)
        }
    }

    /// A file here from another writing, edited since perhaps, is left as it
    /// is. A writing's own is written over, whatever it's exported with.
    func testAnExportLeavesAnotherWritingsFileAlone() throws {
        func names(_ ids: [String], _ title: String = "Morning") throws -> [String] {
            try manager.exportAllDevotionals(
                ids.map { makeDevotional(id: $0, title: title) }, moduleId: moduleId, to: folder, store: store
            ).map(\.lastPathComponent)
        }
        XCTAssertEqual(try names(["earlier"], "Morning 2"), ["Morning 2.md"])
        let earlier = folder.appendingPathComponent("Morning 2.md")
        let edited = try String(contentsOf: earlier, encoding: .utf8) + "\nMine."
        try edited.write(to: earlier, atomically: true, encoding: .utf8)
        let own = folder.appendingPathComponent("Evening.md")
        try "No front matter.".write(to: own, atomically: true, encoding: .utf8)

        XCTAssertEqual(try names(["a", "b"]), ["Morning.md", "Morning 3.md"])
        XCTAssertEqual(try names(["b", "a"]), ["Morning 3.md", "Morning.md"])
        let one = try manager.exportDevotional(makeDevotional(id: "c", title: "Evening"), moduleId: moduleId, to: folder, store: store)
        XCTAssertEqual(one.lastPathComponent, "Evening 2.md")
        XCTAssertEqual(try String(contentsOf: earlier, encoding: .utf8), edited)
        XCTAssertEqual(try String(contentsOf: own, encoding: .utf8), "No front matter.")
    }

    /// The combined document is what someone reads outside the app: every
    /// writing in order, separated by rules.
    func testTheCombinedDocumentHoldsEveryWritingInOrder() throws {
        let devotionals = ["First Light", "Second Wind"].map { makeDevotional(title: $0) }

        let url = try manager.exportAllToSingleFile(devotionals, to: folder)

        XCTAssertEqual(url.lastPathComponent, "All_Writing.md")
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(contents.hasPrefix("# My Writing"))
        let first = try XCTUnwrap(contents.range(of: "First Light"))
        let second = try XCTUnwrap(contents.range(of: "Second Wind"))
        XCTAssertTrue(first.lowerBound < second.lowerBound)
        XCTAssertTrue(contents.hasSuffix("---\n"))
    }

    func testWritingOutNothingIsAnErrorRatherThanAnEmptyFile() throws {
        XCTAssertThrowsError(try manager.exportAllToSingleFile([], to: folder))
        XCTAssertThrowsError(
            try manager.exportAllDevotionals([], moduleId: moduleId, to: folder, store: store)
        )
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("All_Writing.md").path
        ))
    }

    /// A title with a colon or a slash in it still names one file.
    func testATitleWithPathCharactersStillNamesOneFile() throws {
        let url = try manager.exportDevotional(
            makeDevotional(title: "Psalm 23: The Lord/My Shepherd"),
            moduleId: moduleId, to: folder, store: store
        )

        XCTAssertFalse(url.lastPathComponent.contains("/"))
        XCTAssertFalse(url.lastPathComponent.contains(":"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Out and back

    /// The whole point of the folder: a writing taken out of the app and put
    /// back in is the same writing.
    func testAWritingWrittenOutAndDroppedBackInIsTheSame() async throws {
        _ = try manager.exportDevotional(makeDevotional(), moduleId: moduleId, to: folder, store: store)

        try await importTicked(try await offeredImport())

        let entries = try await storedEntries()
        let stored = try XCTUnwrap(entries.first)
        XCTAssertEqual(stored.id, "folder-Walking-by-Faith")
        XCTAssertEqual(stored.title, "Walking by Faith")
        XCTAssertEqual(stored.author, "John Smith")
        XCTAssertEqual(stored.date, "2026-01-18")
        XCTAssertEqual(stored.tags, ["faith"])
        XCTAssertEqual(stored.content, "The journey of faith is not always easy.")
    }

    /// A writing still in Lamp, written out and dropped back unchanged, reads
    /// as unchanged: the phone's writing compares as the Mac reads it.
    func testAWritingStillInLampComesBackUnchanged() async throws {
        let devotional = makeDevotional()
        try await open(devotional)
        _ = try manager.exportDevotional(devotional, moduleId: moduleId, to: folder, store: store)

        let files = try LampWritingImport.files(at: folder)
        let imports = try await store.importStore(newWritingsInto: moduleId)
        let plan = try await LampWritingImport.plan(files, in: imports, workspace: LampWritingImportNoWorkspace(), comparingWithLibrary: true)

        XCTAssertEqual(plan.items.map(\.action), [.unchanged], "\(plan.items.map(\.changes))")
    }
}

import XCTest
import GRDB
import LampCore
import LampModuleKit
import SwiftUI
import UIKit
@testable import Lamp_Bible

/// The read a tap on a commentary link makes: a 2.3 volume of John installed
/// here as itself and in a series file, read from the user's database.
final class CommentaryLinkReadTests: XCTestCase {
    private var manager: ModuleSyncManager!
    private var store: ModuleDatabase { manager.database }
    private var installed: [String] = []
    private var installedInTheApp: [String] = []

    override func setUpWithError() throws {
        manager = ModuleSyncManager(database: try UserModulesFixture.empty(in: self))
    }

    override func tearDown() {
        for id in installed { CommentaryPictureFixture.removeDecoys(for: id) }
        installed = []
        manager = nil
        let database = ModuleDatabase.shared
        for id in installedInTheApp {
            try? database.deleteAllEntriesForModule(moduleId: id)
            try? database.deleteModule(id: id)
            try? database.write { db in
                try db.execute(sql: "DELETE FROM commentary_series WHERE id = ?", arguments: [id])
            }
        }
        installedInTheApp = []
        super.tearDown()
    }

    /// A section on John 1:1 declaring the id `prologue`, sharing its verse
    /// with a note on 1:1; the section's subsection starts in chapter 2 and
    /// holds a figure whose table is `sign-jars`; front matter `intro`.
    private static func volume(id: String, seriesFull: String) -> String {
        #"""
        {"meta":{"schemaVersion":"2.3","id":"\#(id)","type":"commentary","seriesAbbrev":"LINK","seriesFull":"\#(seriesFull)","title":"John"},
         "book":"John","bookNumber":43,
         "frontMatter":{"sections":[{"id":"intro","title":"Introduction",
           "blocks":[{"type":"paragraph","id":"intro-open","content":{"text":"About John."}}]}]},
         "chapters":[{"chapter":1,
           "sections":[{"id":"prologue","title":"Prologue","sv":43001001,
             "blocks":[{"type":"paragraph","id":"pro-open","content":{"text":"The prologue opens the Gospel."}}],
             "subsections":[{"title":"The First Sign","sv":43002001,
               "blocks":[{"type":"paragraph","content":{"text":"Water becomes wine."}},
                 {"type":"figure","id":"sign-figure","title":"The sign","children":[
                   {"type":"table","id":"sign-jars","columnCount":1,"rows":[{"cells":[{"column":0,"content":{"text":"Six jars"}}]}]}]}]}]}],
           "verses":[{"sv":43001001,"commentary":{"text":"In the beginning was the Word."}}]}]}
        """#
    }

    /// The volume compiled as itself, or in a series file of that id, whose
    /// units the phone names `<module>:<id>`.
    private static func compile(
        id: String, series: Bool, volume: (_ id: String, _ seriesFull: String) -> String, in folder: URL
    ) throws -> URL {
        let seriesFull = "Link Notes \(id)"
        let volumes = folder.appendingPathComponent("volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        let compiled = folder.appendingPathComponent("\(id).lamp")
        if series {
            let manifest = #"""
                {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "commentary-series", "name": "\#(seriesFull)", "abbreviation": "LINK"},
                 "volumes": [{"id": "\#(id)_John", "book": "John", "bookNumber": 43, "title": "John"}]}
                """#
            try Data(manifest.utf8).write(to: folder.appendingPathComponent("series.json"))
            try Data(volume("\(id)_John", seriesFull).utf8)
                .write(to: volumes.appendingPathComponent("\(id)_John.json"))
            _ = try LampModuleCompiler().compileSeries(
                seriesURL: folder.appendingPathComponent("series.json"), volumesDirectory: volumes, destinationURL: compiled
            )
        } else {
            _ = try LampModuleCompiler().compile(
                data: Data(volume(id, seriesFull).utf8),
                sourceFilename: "\(id).json", destinationURL: compiled
            )
        }
        return compiled
    }

    /// Installs the volume in this test's store.
    private func install(
        id: String, series: Bool, volume: (_ id: String, _ seriesFull: String) -> String = CommentaryLinkReadTests.volume(id:seriesFull:)
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = try Self.compile(id: id, series: series, volume: volume, in: folder)
        installed.append(id)
        try await manager.importModuleFromFile(url: compiled, moduleType: .commentary)
    }

    /// Installs the volume in the app's own store, for a screen or manager
    /// that reads no other. There a hand import goes up to a synced library,
    /// so not where one is. `XcodeProjectSourcesTests` lists who calls it.
    private func installInTheAppsOwnStore(_ tag: String, series: Bool) async throws -> String {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        guard !syncing else { throw XCTSkip("Sync is on: an import would publish to the library") }
        let id = "\(tag)\(UUID().uuidString.prefix(6).uppercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = try Self.compile(id: id, series: series, volume: Self.volume(id:seriesFull:), in: folder)
        installedInTheApp.append(id)
        try await ModuleSyncManager.shared.importModuleFromFile(url: compiled, moduleType: .commentary)
        return id
    }

    /// Both installs, each under a fresh id.
    private func installBoth(_ tag: String) async throws -> [String] {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        let ids = ["\(tag)V\(suffix)", "\(tag)S\(suffix)"]
        try await install(id: ids[0], series: false)
        try await install(id: ids[1], series: true)
        return ids
    }

    private static func link(
        _ module: String, _ reference: Int = 43_001_001, unit: String? = nil, anchor: String? = nil
    ) -> LampApplicationLink {
        .commentaryPassage(moduleID: module, reference: reference, endReference: nil, suffix: nil, unit: unit, anchor: anchor)
    }

    /// The read in the user's database, inside a read of it.
    private static func read(_ link: LampApplicationLink, in db: Database) throws -> CommentaryLinkOpening? {
        try CommentaryLinkRead.read(link, fontSize: 17, in: db, books: {
            try CommentaryRows.book(moduleID: $0, bookNumber: $1, in: $2)
        })
    }

    private func read(_ link: LampApplicationLink) throws -> CommentaryLinkOpening? {
        try store.read { db in try Self.read(link, in: db) }
    }

    /// Where an opening goes, as a test names it: a note by its title or
    /// words, its chapter, anchor and trail.
    private static func describe(_ opening: CommentaryLinkOpening?) -> String {
        switch opening {
        case nil:
            return "not here"
        case .nothing?:
            return "nothing"
        case .passage(let reference, let endReference)?:
            return "passage \(reference)" + (endReference.map { "-\($0)" } ?? "")
        case .frontMatter(let place)?:
            let anchor = place.anchor.map { " @ \($0.block)" + ($0.child.map { ".\($0)" } ?? "") } ?? ""
            return "front matter \(place.moduleID) \(place.bookNumber) \(place.sectionID ?? "∅")\(anchor)"
        case .missingSection(let name)?:
            return "missing section in \(name)"
        case .note(let note)?:
            let words = note.unit.title ?? note.unit.commentary ?? "∅"
            let anchor = note.anchor.map { " @ \($0.block)" + ($0.child.map { ".\($0)" } ?? "") } ?? ""
            return "note \(words) (\(note.unit.chapterNumber.map(String.init) ?? "∅"))\(anchor) \(note.trail)"
        }
    }

    /// The statements `body` makes in `db`.
    private static func statements(in db: Database, _ body: () throws -> Void) rethrows -> [String] {
        var made: [String] = []
        db.trace { made.append($0.expandedDescription) }
        defer { db.trace() }
        try body()
        return made
    }

    /// A link naming a unit's declared id opens that unit, not the note at
    /// its verse that a link naming none opens.
    func testALinkByDeclaredIDOpensThatUnit() async throws {
        for id in try await installBoth("LNKD") {
            XCTAssertEqual(Self.describe(try read(Self.link(id, unit: "prologue"))), "note Prologue (1) []", id)
            XCTAssertEqual(Self.describe(try read(Self.link(id))), "note In the beginning was the Word. (1) []", id)
            guard case .note(let note)? = try read(Self.link(id, unit: "prologue")) else { return XCTFail(id) }
            XCTAssertTrue(note.unit.unitID.hasPrefix("\(id):"), note.unit.unitID)
            XCTAssertEqual(note.book.moduleId, id)
            XCTAssertEqual(note.book.bookNumber, 43)
        }
    }

    /// An anchor in a row below, filed in another chapter, lands on that row,
    /// at its block and the figure's child, under the section above it; the
    /// index is the block's in what is drawn.
    func testAnAnchorInARowBelowLandsOnThatRow() async throws {
        for id in try await installBoth("LNKA") {
            let opening = try read(Self.link(id, unit: "prologue", anchor: "sign-jars"))
            XCTAssertEqual(Self.describe(opening), "note The First Sign (2) @ 1.0 [\"Prologue\"]", id)
            guard case .note(let note)? = opening, let anchor = note.anchor else { return XCTFail(id) }
            let documents = note.drawn.parts.compactMap { part -> BookSectionDocument? in
                if case .blocks(let document, _) = part { return document }
                return nil
            }
            let blocks = try XCTUnwrap(documents.first, id).blocks
            guard blocks.indices.contains(anchor.block) else { return XCTFail("\(id): no block \(anchor.block)") }
            XCTAssertEqual(blocks[anchor.block].type, "figure", id)
            let children = blocks[anchor.block].children
            let child = try XCTUnwrap(anchor.child, id)
            guard children.indices.contains(child) else { return XCTFail("\(id): no child \(child)") }
            XCTAssertEqual(children[child].id, "sign-jars", id)

            XCTAssertEqual(
                Self.describe(try read(Self.link(id, unit: "prologue", anchor: "pro-open"))),
                "note Prologue (1) @ 0 []", id
            )
            XCTAssertEqual(
                Self.describe(try read(Self.link(id, unit: "prologue", anchor: "nowhere"))),
                "note Prologue (1) []", id
            )
        }
    }

    /// A unit filed under no chapter (a NULL `chapter`) opens its note, with
    /// the section above it in its trail and the anchor's block: core's
    /// page with no chapter holds it, where before it sent the link to its
    /// passage.
    func testAUnitFiledUnderNoChapterOpensItsNote() async throws {
        for id in try await installBoth("LNKU") {
            try store.write { db in
                try db.execute(
                    sql: "UPDATE commentary_units SET chapter = NULL WHERE substr(id, 1, ?) = ? AND title = 'The First Sign'",
                    arguments: [id.count + 1, "\(id):"]
                )
                XCTAssertEqual(db.changesCount, 1, id)
            }
            XCTAssertEqual(
                Self.describe(try read(Self.link(id, unit: "prologue", anchor: "sign-jars"))),
                "note The First Sign (∅) @ 1.0 [\"Prologue\"]", id
            )
            let opened = try await CommentaryLinkOpener.read(Self.link(id, unit: "prologue", anchor: "sign-jars"), fontSize: 17, user: store)
            XCTAssertEqual(Self.describe(opened), "note The First Sign (∅) @ 1.0 [\"Prologue\"]", id)
        }
    }

    /// A unit filed under no chapter is on the commentary panel's unfiled
    /// page, core's page of no chapter, where the arrow opens it, and on no
    /// numbered page.
    func testAUnitFiledUnderNoChapterIsOnThePanelsUnfiledPage() async throws {
        for id in try await installBoth("LNKP") {
            try store.write { db in
                try db.execute(
                    sql: "UPDATE commentary_units SET chapter = NULL WHERE substr(id, 1, ?) = ? AND title = 'The First Sign'",
                    arguments: [id.count + 1, "\(id):"]
                )
                XCTAssertEqual(db.changesCount, 1, id)
            }
            guard case .note(let note)? = try read(Self.link(id, unit: "prologue", anchor: "sign-jars")) else {
                return XCTFail(id)
            }
            XCTAssertNil(note.unit.chapterNumber, id)
            let series = try XCTUnwrap(note.book.seriesFull, id)
            func rows(_ chapters: CommentaryPanelChapters) throws -> [CommentaryPanelRow] {
                let content = try XCTUnwrap(
                    try store.commentaries.commentaryPanelPages(seriesFull: series, bookNumber: 43, chapters: chapters), id
                )
                return try CommentaryPanelPages.rows(content, fontSize: 17)
            }
            XCTAssertNotNil(CommentaryPanelPages.rowIndex(holding: note.unit.unitID, in: try rows(.unfiled)), id)
            XCTAssertNotNil(CommentaryPanelPages.rowIndex(holding: note.unit.unitID, in: try rows(CommentaryPanelChapters(filedUnder: nil))), id)
            XCTAssertNil(CommentaryPanelPages.rowIndex(holding: note.unit.unitID, in: try rows(.numbered(1...1))), id)
            XCTAssertNil(CommentaryPanelPages.rowIndex(holding: note.unit.unitID, in: try rows(.numbered(2...2))), id)
        }
    }

    /// The note sheet drawn, with its arrow once the note's passage is found
    /// in the reader's translation: kept under `/tmp/p4y-landing` to look
    /// at, as no assertion can see a toolbar.
    @MainActor
    func testTheNoteSheetDrawsItsArrow() async throws {
        let id = try await installBoth("LNKR")[0]
        guard case .note(let note)? = try read(Self.link(id, 43_002_001)) else { return XCTFail(id) }
        let reader = bundledID("ASV")
        let start = await Task.detached { ReaderPlaces.opens(43_002_001, in: reader)?.start }.value
        XCTAssertEqual(start, 43_002_001, "the arrow's verse in \(reader)")
        XCTAssertNotNil(note.book.seriesFull)
        let sheet = CommentaryLinkSheet(
            root: .note(CommentaryNotePage(note)), translationID: reader, readerTranslationID: reader,
            onNavigateToVerse: { _ in }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: sheet)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(4))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let folder = URL(fileURLWithPath: "/tmp/p4y-landing", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: folder.appendingPathComponent("note-sheet.png"))
    }

    /// The panel's list on a note's own page, its rows as the panel reads
    /// them (chapter 2, beside a reader at John 1), landed on the note,
    /// under the away bar. Drawn light and dark under `/tmp/pc-away`, as no
    /// assertion can see it. (`ToolPanelView` itself doesn't redraw hosted
    /// in a test window, so its parts are hosted as it lays them out.)
    @MainActor
    func testTheNotesOwnPageIsDrawnUnderTheAwayBar() async throws {
        let id = try await installBoth("LNKW")[0]
        guard case .note(let note)? = try read(Self.link(id, unit: "prologue", anchor: "sign-jars")) else { return XCTFail(id) }
        let series = try XCTUnwrap(note.book.seriesFull)
        let landings = CommentaryLandings()
        landings.land(note, readerStart: 43_001_001)
        let reader = CommentaryReaderPlace(book: 43, chapters: 1...1)
        let landing = try XCTUnwrap(landings.pending)
        let away = try XCTUnwrap(CommentaryPanelAway.settled(nil, pending: landing, series: series, reader: reader, now: Date()))
        let request = CommentaryPanelRequest.shown(series: series, reader: reader, away: away, fontSize: 16)
        XCTAssertEqual(request.chapters, .numbered(2...2))
        let content = try XCTUnwrap(
            try store.commentaries.commentaryPanelPages(seriesFull: series, bookNumber: request.book, chapters: request.chapters)
        )
        let rows = try CommentaryPanelPages.rows(content, fontSize: request.fontSize)
        let row = try XCTUnwrap(CommentaryLanding.rowToLand(pending: landing, away: away, series: series, reader: reader, now: Date()))
        let index = try XCTUnwrap(CommentaryPanelPages.rowIndex(holding: row.unitID, in: rows))
        let text = LampToolText(size: 16, typeface: LampProseTypeface.serif.rawValue, lineSpacing: LampTextScale.toolLineSpacing.defaultValue)
        let title = away.barTitle { $0 == 43 ? "John" : "?" }
        XCTAssertEqual(title, "John 2 · Back to John 1")
        let page = UIKitVerseList(
            items: rows.map { (verse: $0.unit.startReference, data: $0) },
            cellContent: { row in
                CommentaryUnitCell(row: row, text: text, onScriptureTap: nil, onStrongsTap: nil, onFootnoteTap: nil)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            },
            listId: "away_\(request.pageKey)",
            topInset: CommentaryAwayBar.height,
            landing: VerseListLanding(index: index, serial: row.serial),
            syncsWithReader: false
        )
        .overlay(alignment: .top) { CommentaryAwayBar(title: title) {} }
        .background(Color(uiColor: .lampPanelBackground))
        for (style, name) in [(UIUserInterfaceStyle.light, "light"), (.dark, "dark")] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            window.windowLevel = .alert + 1
            window.overrideUserInterfaceStyle = style
            window.rootViewController = UIHostingController(rootView: page)
            window.makeKeyAndVisible()
            try await Task.sleep(for: .seconds(2))
            CommentaryPanelShots.keep(window, as: "page-\(name)")
            window.isHidden = true
        }
    }

    /// The panel settles the commentary's away whichever tool it shows: in
    /// Notes, beside a reader already where the arrow sends it, it takes
    /// the landing on a note filed elsewhere (and gives the landing up,
    /// the away holding it), where an observer living only in the
    /// commentary's content saw nothing until Commentary showed again, and
    /// so missed a reader leaving and coming back (found by Codex).
    @MainActor
    func testThePanelSettlesTheAwayWhileNotesShow() async throws {
        let id = try await installInTheAppsOwnStore("LNKZ", series: false)
        let opening = try ModuleDatabase.shared.read { try Self.read(Self.link(id, unit: "prologue", anchor: "sign-jars"), in: $0) }
        guard case .note(let note)? = opening else { return XCTFail(id) }
        let series = try XCTUnwrap(note.book.seriesFull)
        let defaults = UserDefaults.standard
        let kept = defaults.object(forKey: "selectedCommentarySeries")
        defer { defaults.set(kept, forKey: "selectedCommentarySeries") }
        defaults.set(series, forKey: "selectedCommentarySeries")
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        pane.mode = .notes
        // As an earlier panel would have: a hosted panel never redraws
        // after its first frame, so it must know its reader's numbering
        // there, or it waits for it.
        let translation = UserDatabase.shared.getSettings().readerTranslation
        _ = CommentaryReaderNumbering.read(translationID: translation)
        let landings = CommentaryLandings.shared
        landings.land(note, readerStart: 43_001_001)
        let serial = try XCTUnwrap(landings.pending?.serial)
        defer { landings.done(serial) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: ToolPanelView(
            verseSource: PhoneVerseSource(), highlightManager: HighlightManager(writes: .shared), book: 43, chapter: 1,
            currentVerse: 1, readerTranslationId: translation,
            toolbarsHidden: .constant(false), toolbarsCollapsed: .constant(false),
            requestAddNoteForVerse: .constant(nil), pane: pane
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let deadline = Date().addingTimeInterval(5)
        while landings.pending?.serial == serial, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNotEqual(landings.pending?.serial, serial, "the panel in Notes never settled the commentary's away")
    }

    /// A sync pass asks what is open. A screen says so for as long as it
    /// exists, and no longer, and takes over from the hold it was opened with.
    @MainActor
    func testAScreenHoldsItsFilesUntilItCloses() async throws {
        func wait(_ what: String, for condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(condition(), what)
        }
        let database = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: database)
        await manager.initialConflictLoad?.value
        let id = "open-files-\(UUID().uuidString)"
        let line = WritingSaveLine(moduleId: "journal", writingID: id, store: WritingStore(database: database, manager: manager))
        let reading = OpenFiles.Hold(writing: "reading-\(id)")
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: Text("Words").holdsOpenFiles(after: reading) { line.openFiles })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await wait("The writing was never held") { OpenFiles.writings.contains(id) }
        try await wait("The view never took over") { !OpenFiles.writings.contains("reading-\(id)") }
        XCTAssertTrue(OpenFiles.writings.contains(id))
        window.rootViewController = nil
        try await wait("The closed writing is still held") { !OpenFiles.writings.contains(id) }
        withExtendedLifetime(reading) {}
    }

    /// By the type of each screen's body. Shown, the writing and the notes
    /// panel would read the app's own library.
    @MainActor
    func testTheWritingAndTheNotesPanelHoldTheirFiles() {
        func holds<V: View>(_ screen: V.Type) -> Bool { String(reflecting: V.Body.self).contains("OpenFilesHold") }
        XCTAssertTrue(holds(DevotionalView.self))
        XCTAssertTrue(holds(ToolPanelView.self))
    }

    /// The pinned page shows the writing's pictures, and lets go of a
    /// writing that has gone.
    @MainActor
    func testAPinnedWritingHoldsItsFilesWhileItIsShown() async throws {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(id: "journal", type: .devotional, name: "Journal",
                                       filePath: "journal.lamp", isEditable: true))
        let manager = ModuleSyncManager(database: database)
        await manager.initialConflictLoad?.value
        let id = "pinned-\(UUID().uuidString)"
        let row = DevotionalEntry(id: id, moduleId: "journal", title: "Pinned", content: "Words", lastModified: 42)
        try database.write { try row.insert($0) }
        let suite = TemporaryDefaults()
        defer { withExtendedLifetime(suite) {} }
        let pane = PhoneStudyPane(defaults: suite.defaults, aiEnabled: false)
        let item = try XCTUnwrap(row.toDevotional()).writingPin(moduleID: "journal")
        pane.apply(.pin(item))
        func show() async throws -> Hosted {
            let shown = Hosted(PhonePinnedWriting(
                item: item, pane: pane, text: LampToolText(size: 16, typeface: "serif", lineSpacing: 4), translationID: "KJV",
                store: WritingStore(database: database, manager: manager)
            ))
            // The hold it was read under has ended by the time its page is up.
            try await shown.eventually("the pinned writing") { await shown.pageText()?.contains("Words") == true }
            XCTAssertTrue(OpenFiles.writings.contains(id), "Shown, and not held")
            return shown
        }
        var shown = try await show()
        shown.close()
        try await shown.eventually("the closed pin to let go") { !OpenFiles.writings.contains(id) }
        shown = try await show()
        defer { shown.close() }
        try database.write { _ = try DevotionalEntry.deleteOne($0, key: id) }
        NotificationCenter.default.post(name: .writingsDidChange, object: nil)
        try await shown.eventually("a writing that has gone to be let go") { !OpenFiles.writings.contains(id) }
    }

    /// A commentary link from outside the app, handed to the deep-link
    /// manager as the system hands it, opens its note in a sheet of the
    /// window it came to, at the anchor's block, and moves no reader.
    @MainActor
    func testACommentaryLinkFromOutsideOpensItsNote() async throws {
        let id = try await installInTheAppsOwnStore("LNKX", series: true)
        let manager = DeepLinkManager.shared
        manager.pendingCommentaryPage = nil
        manager.clearPending()
        defer {
            manager.pendingCommentaryPage = nil
            manager.clearPending()
        }
        let url = try XCTUnwrap(URL(string: "lampbible://commentary?module=\(id)&sv=43001001&unit=prologue&anchor=sign-jars"))
        // A window of the test's own, or the app's would take it.
        let window = AppNavigator.seeing()
        window.belongs(to: .init(scene: "links", isInFront: { true }, bringForward: { _ in true }))
        manager.handleURL(url, scene: "links", readerTranslationID: bundledID("ASV"))
        let deadline = Date().addingTimeInterval(10)
        while manager.arrival == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        manager.openArrival(in: window)
        guard case .commentary(.note(let page))? = window.presented?.item else {
            return XCTFail("no note sheet: \(String(describing: window.presented))")
        }
        XCTAssertEqual(Self.describe(.note(page.note)), "note The First Sign (2) @ 1.0 [\"Prologue\"]")
        XCTAssertNil(manager.pendingVerseId)
    }

    /// A link from outside handled while a commentary link is still being
    /// read supersedes it: the verse opens, and the note read before it
    /// opens nothing after it (found by Codex).
    @MainActor
    func testALaterLinkFromOutsideSupersedesACommentaryRead() async throws {
        let id = try await installInTheAppsOwnStore("LNKY", series: false)
        let manager = DeepLinkManager.shared
        manager.pendingCommentaryPage = nil
        manager.clearPending()
        defer {
            manager.pendingCommentaryPage = nil
            manager.clearPending()
        }
        // A window that takes nothing, where the app's would take both.
        let window = AppNavigator()
        window.belongs(to: .init(scene: "links", isInFront: { true }, bringForward: { _ in true }))
        manager.handleURL(try XCTUnwrap(URL(string: "lampbible://commentary?module=\(id)&sv=43001001&unit=prologue")), scene: "links")
        manager.handleURL(try XCTUnwrap(URL(string: "lampbible://verse/43003016")), scene: "links")
        XCTAssertEqual(manager.pendingVerseId, 43_003_016)
        try await Task.sleep(for: .seconds(2))
        XCTAssertNil(manager.pendingCommentaryPage, "the superseded note opened")
        XCTAssertEqual(manager.arrival?.wanted, .reader)
        withExtendedLifetime(window) {}
    }

    /// A module this database doesn't hold is left to the next, with only
    /// the book lookup made: core's resolver would answer its passage here.
    /// Held by neither database, the link opens its passage.
    func testAModuleNotInstalledGivesThePassageWithoutResolving() async throws {
        let id = "LNKN\(UUID().uuidString.prefix(6).uppercased())"
        let link = Self.link(id, 43_003_016, unit: "prologue", anchor: "pro-open")
        let made = try store.read { db -> [String] in
            var opening: CommentaryLinkOpening?
            let made = try Self.statements(in: db) { opening = try Self.read(link, in: db) }
            XCTAssertEqual(Self.describe(opening), "not here")
            return made
        }
        XCTAssertEqual(made.count, 1, "\(made)")
        XCTAssertTrue(made.allSatisfy { $0.contains("commentary_books") }, "\(made)")
        XCTAssertFalse(made.contains { $0.contains("commentary_units") }, "\(made)")

        let opened = try await CommentaryLinkOpener.read(link, fontSize: 17, user: store)
        XCTAssertEqual(Self.describe(opened), "passage 43003016")
    }

    /// The opener's read finds a module the user installed, past the bundled
    /// database, which doesn't hold it.
    func testTheOpenerReadsTheDatabaseHoldingTheModule() async throws {
        for id in try await installBoth("LNKO") {
            let opened = try await CommentaryLinkOpener.read(Self.link(id, unit: "prologue", anchor: "sign-jars"), fontSize: 17, user: store)
            XCTAssertEqual(Self.describe(opened), "note The First Sign (2) @ 1.0 [\"Prologue\"]", id)
        }
    }

    /// Two headings side by side, the first spanning a note's verse and the
    /// second starting nearer it: the note's trail names the nearer, which
    /// is the heading before it, though it doesn't cover its verse.
    func testATrailNamesTheHeadingBeforeTheNote() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        for (id, series) in [("LNKHV\(suffix)", false), ("LNKHS\(suffix)", true)] {
            try await install(id: id, series: series) { id, seriesFull in
                #"""
                {"meta":{"schemaVersion":"2.3","id":"\#(id)","type":"commentary","seriesAbbrev":"LINK","seriesFull":"\#(seriesFull)","title":"John"},
                 "book":"John","bookNumber":43,
                 "chapters":[{"chapter":1,
                   "sections":[{"id":"wide","title":"First heading","sv":43001001,"ev":43001010},
                               {"id":"near","title":"Second heading","sv":43001004}],
                   "verses":[{"sv":43001005,"commentary":{"text":"The note."}}]}]}
                """#
            }
            XCTAssertEqual(
                Self.describe(try read(Self.link(id, 43_001_005))), "note The note. (1) [\"Second heading\"]", id
            )
        }
    }

    /// Front matter opens the section core finds, by the id its author gave
    /// it, landed on the anchor's block; a section the installed volume
    /// lacks is said to be missing, in the commentary's name; front matter
    /// of a commentary not installed opens nothing.
    func testFrontMatterOpensItsSectionOrIsMissing() async throws {
        for id in try await installBoth("LNKF") {
            let link = LampApplicationLink.commentaryFrontMatter(moduleID: id, book: 43, sectionID: "intro", anchor: "intro-open")
            XCTAssertEqual(Self.describe(try read(link)), "front matter \(id) 43 intro @ 0", id)
            let top = LampApplicationLink.commentaryFrontMatter(moduleID: id, book: 43, sectionID: "intro", anchor: nil)
            let fromTop = try await CommentaryLinkOpener.read(top, fontSize: 17, user: store)
            XCTAssertEqual(Self.describe(fromTop), "front matter \(id) 43 intro", id)

            let absent = LampApplicationLink.commentaryFrontMatter(moduleID: id, book: 43, sectionID: "nowhere", anchor: nil)
            XCTAssertEqual(Self.describe(try read(absent)), "missing section in Link Notes \(id)", id)
            let opened = try await CommentaryLinkOpener.read(absent, fontSize: 17, user: store)
            XCTAssertEqual(Self.describe(opened), "missing section in Link Notes \(id)", id)
            XCTAssertEqual(opened.alert, .missingSection(in: "Link Notes \(id)"))
        }
        let elsewhere = LampApplicationLink.commentaryFrontMatter(
            moduleID: "LNKX\(UUID().uuidString.prefix(6))", book: 43, sectionID: "intro", anchor: nil
        )
        let nowhere = try await CommentaryLinkOpener.read(elsewhere, fontSize: 17, user: store)
        XCTAssertEqual(Self.describe(nowhere), "nothing")
    }

    /// A passage a commentary place opens is previewed in Lamp's numbering:
    /// it names no translation, so a host whose previews take Lamp's
    /// (`namedByLamp`) shows a psalm title's verse 0 where the reader's
    /// translation has one. The note sheet's previews are such a host.
    func testAPlacesPassageIsPreviewedInLampsNumbering() {
        let state = CommentaryLinkOpening.passagePreview(19_003_000, through: 19_003_001)
        XCTAssertEqual(state.currentItem.verseId, 19_003_000)
        XCTAssertNil(state.currentItem.translationId)
        XCTAssertTrue(PreviewSheet.isNamedByLamp(state.currentItem, hostNamesByLamp: true))
        XCTAssertEqual(state.allItems, [state.currentItem])
    }

    /// The bundle's opening stands where it holds the module; where it says
    /// a section is missing, the user's database is asked, as a module
    /// installed under a bundled module's id has its front matter only
    /// there; where neither holds it, nothing is found here.
    func testTheBundleGivesWayWhereItHasNoSuchSection() {
        let place = CommentaryFrontMatterPlace(moduleID: "M", bookNumber: 43, sectionID: "intro")
        var asked = 0
        func user(_ opening: CommentaryLinkOpening?) -> () -> CommentaryLinkOpening? {
            { asked += 1; return opening }
        }
        func preferring(_ bundled: CommentaryLinkOpening?, _ user: () -> CommentaryLinkOpening?) -> CommentaryLinkOpening? {
            CommentaryLinkOpener.preferring(bundled, else: user)
        }
        XCTAssertEqual(Self.describe(preferring(.missingSection(in: "M"), user(.frontMatter(place)))), "front matter M 43 intro")
        XCTAssertEqual(Self.describe(preferring(.missingSection(in: "M"), user(nil))), "missing section in M")
        XCTAssertEqual(asked, 2)
        asked = 0
        XCTAssertEqual(Self.describe(preferring(.passage(reference: 43_001_001, endReference: nil), user(.nothing))), "passage 43001001")
        XCTAssertEqual(Self.describe(preferring(.nothing, user(.frontMatter(place)))), "nothing")
        XCTAssertEqual(asked, 0, "the user's database isn't asked")
        XCTAssertEqual(Self.describe(preferring(nil, user(.frontMatter(place)))), "front matter M 43 intro")
        XCTAssertEqual(Self.describe(preferring(nil, user(nil))), "not here")
    }

    /// What a link in the sheet opens is pushed only over the page it was
    /// tapped on: gone Back from, or on from, it opens nothing.
    @MainActor
    func testTheSheetOpensALinkOnlyOverThePageItWasTappedOn() {
        let first = CommentaryLinkPage.frontMatter(CommentaryFrontMatterPlace(moduleID: "M", bookNumber: 43, sectionID: "a"))
        let second = CommentaryLinkPage.frontMatter(CommentaryFrontMatterPlace(moduleID: "M", bookNumber: 43, sectionID: "b"))
        XCTAssertTrue(CommentaryLinkSheet.isStill(on: [first], [first]))
        XCTAssertTrue(CommentaryLinkSheet.isStill(on: [], []))
        XCTAssertFalse(CommentaryLinkSheet.isStill(on: [first], []), "gone Back")
        XCTAssertFalse(CommentaryLinkSheet.isStill(on: [first], [first, second]), "gone on")
        XCTAssertFalse(CommentaryLinkSheet.isStill(on: [first], [second]))
    }

    /// A read whose task is cancelled stops, rather than reading on while
    /// holding the database's queue.
    func testACancelledReadThrows() async throws {
        let id = try await installBoth("LNKC")[0]
        let store = self.store
        let read = Task { () throws -> CommentaryLinkOpening? in
            withUnsafeCurrentTask { $0?.cancel() }
            return try store.read { try Self.read(Self.link(id, unit: "prologue", anchor: "sign-jars"), in: $0) }
        }
        switch await read.result {
        case .success(let opening): XCTFail("a cancelled read went on: \(Self.describe(opening))")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// The read makes core's statements, for the link, for the landing
    /// row's chapter page and for its book's pictures, and one of its own,
    /// the book lookup.
    func testTheReadMakesCoresStatementsAndTheBookLookup() async throws {
        for id in try await installBoth("LNKQ") {
            let link = Self.link(id, unit: "prologue", anchor: "sign-jars")
            try store.read { db in
                let book = try XCTUnwrap(try CommentaryBook.filter(Column("module_id") == id).fetchOne(db))
                func core() throws {
                    guard case .unit(_, let block?)? = try LampCommentaryReader.resolve(link, in: db) else {
                        return XCTFail("core found no block in \(id)")
                    }
                    _ = try LampCommentaryReader.page(
                        in: db,
                        module: LampCommentaryReader.Module(id: id, name: book.seriesFull ?? id, abbreviation: book.seriesAbbrev),
                        bookNumber: 43, chapterNumber: try XCTUnwrap(block.row.chapterNumber),
                        reference: nil, includingEarlierPassages: false
                    )
                    _ = try LampCommentaryReader.media(
                        in: db,
                        module: LampCommentaryReader.Module(id: id, name: book.seriesFull ?? id, abbreviation: book.seriesAbbrev),
                        bookNumber: 43
                    )
                }
                // Once untraced, so neither traced read pays for a cache the
                // other filled.
                _ = try Self.read(link, in: db)
                try core()
                let read = try Self.statements(in: db) { _ = try Self.read(link, in: db) }
                let cores = try Self.statements(in: db, core)
                XCTAssertFalse(cores.isEmpty, id)
                XCTAssertEqual(read.count, cores.count + 1, "\(id) \(read)")
                XCTAssertTrue(read.first?.contains("FROM commentary_books") == true, "\(id) \(read.first ?? "")")
                XCTAssertEqual(Array(read.dropFirst()), cores, id)
            }
        }
    }

    /// A note a link opens draws its book's pictures, read with it, from the
    /// commentary's own folder, as the panel's rows do.
    func testANotesPicturesAreFoundInTheCommentarysOwnFolder() async throws {
        let id = "LNKP\(UUID().uuidString.prefix(6).uppercased())"
        try await install(id: id, series: false) { id, seriesFull in
            CommentaryLinkReadTests.volume(id: id, seriesFull: seriesFull)
                .replacingOccurrences(of: #""book":"John","bookNumber":43,"#, with: #""book":"John","bookNumber":43,"media":\#(CommentaryPictureFixture.mediaJSON),"#)
                .replacingOccurrences(
                    of: #"{"type":"paragraph","id":"pro-open","content":{"text":"The prologue opens the Gospel."}}"#,
                    with: #"{"type":"paragraph","id":"pro-open","content":{"text":"The prologue opens the Gospel."}},\#(CommentaryPictureFixture.figure("plate-figure"))"#
                )
        }
        let plate = try CommentaryPictureFixture.keep(for: id, in: store)
        guard case .note(let note)? = try store.commentaries.opening(Self.link(id, unit: "prologue"), fontSize: 17) else { return XCTFail("no note") }
        XCTAssertEqual(Set(note.drawn.media.byID.keys), ["plate", "absent"])
        let found = try XCTUnwrap(note.drawn.media.lookup.url(for: try XCTUnwrap(note.drawn.media.byID["plate"]), moduleId: id))
        XCTAssertEqual(found.standardizedFileURL.path, plate.standardizedFileURL.path)
        XCTAssertNil(note.drawn.media.lookup.url(for: try XCTUnwrap(note.drawn.media.byID["absent"]), moduleId: id))
    }
}

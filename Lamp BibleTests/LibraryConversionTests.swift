import Foundation
import GRDB
import LampCore
import LampModuleKit
import os
import XCTest
@testable import Lamp_Bible

final class LibraryConversionTests: XCTestCase {
    private typealias Step = LibraryConversion.Step
    private let source = UserModulesFixture.source
    private let exceptionSuite = TemporaryDefaults()
    private let other = UserModulesFixture.otherSource
    private let review = "Quizzes/review.lamp"
    private let practice = "Quizzes/practice.lamp"
    private struct Stop: Error {}

    // These assertions check the rows left behind, even after the claim.
    private func oldQuiz(in store: ModuleDatabase, id: String) throws -> QuizModule? {
        try store.read { try QuizModule.fetchOne($0, key: id) }
    }

    private func conversion(_ store: ModuleDatabase, kind: ModuleType = .quiz) -> LibraryConversion {
        let support = store.documentsURL.appendingPathComponent("Support")
        return LibraryConversion(database: store, phone: store.phone, support: support, kinds: [kind], finalMode: false,
                                 exceptionDefaults: exceptionSuite.defaults, availableBytes: { _ in .max })
    }

    private func agreed() async throws -> (ModuleDatabase, LibraryServer, LibraryConversion.Server) {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self, editableBook: false)
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        return (store, server, .init(source: source, storage: LibraryServerStorage(server: server), manifest: manifest))
    }

    @MainActor private func runPass(
        _ store: ModuleDatabase, _ server: LibraryServer, endpoint: String? = nil
    ) async throws -> LibrarySyncPass.Report {
        await server.resetLog()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = LibrarySyncPass(storage: LibraryServerStorage(server: server), source: endpoint ?? source,
                                   database: store, defaults: defaults, finalMode: false)
        guard case .synced(_, let report) = try await pass.run() else { throw Stop() }
        return report
    }

    private func quiet(_ store: ModuleDatabase, _ server: LibraryServer, endpoint: String? = nil) async throws {
        let report = try await runPass(store, server, endpoint: endpoint)
        let writes = await server.attempts.filter { $0 != LampSyncSettingsStore.path }
        let fetches = await server.fetches.filter { $0 != LampSyncSettingsStore.path }
        let deletes = await server.deleteAttempts
        XCTAssertEqual(writes, [])
        XCTAssertEqual(fetches, [])
        XCTAssertEqual(deletes, [])
        XCTAssertEqual(report.missing, [:])
        XCTAssertEqual(report.line, "nothing to do")
    }

    /// Read from the owner a launch sees. Compare every retained column,
    /// including the nullable question count, in question order.
    private func answers(_ conversion: LibraryConversion) throws -> [Row] {
        let store = conversion.database
        var rows: [Row] = []
        for id in ["practice", "review"] {
            func read(_ db: Database) throws -> [Row] {
                var result: [Row] = []
                for table in LampModuleCompiledSchema.tables(for: .quiz) {
                    let landing = try XCTUnwrap(CompiledModuleLanding.table(table.table, of: .quiz))
                    let columns = table.columns.filter { landing.notKept[$0] == nil }.joined(separator: ", ")
                    let owner = table.table == "quiz_modules" ? "id" : "quiz_module_id"
                    let sql = "SELECT \(columns) FROM \(table.table) WHERE \(owner) = ? ORDER BY id"
                    result += try Row.fetchAll(db, sql: sql, arguments: [id])
                }
                return result
            }
            let selected = try store.isClaimed(.quiz)
                ? conversion.phone.read(moduleID: id, kind: .quiz, read) : store.read(read)
            XCTAssertEqual(selected.count, id == "practice" ? 2 : 3)
            rows += selected
        }
        return rows
    }

    private func verify(_ conversion: LibraryConversion, server: LibraryServer?, expected: [Row]) async throws {
        let store = conversion.database
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertEqual(try answers(conversion), expected)
        let files = try conversion.phone.installedModules().filter { $0.module.kind == .quiz }
        XCTAssertEqual(files.map { $0.module.id }.sorted(), ["practice", "review"])
        for file in files {
            let path = try file.syncPath()
            let bytes = try Data(contentsOf: file.fileURL)
            let digest = LibrarySyncPass.digest(bytes)
            let record = try XCTUnwrap(store.syncFileRecord(source: source, path: path))
            XCTAssertEqual(record.uploadedDigest, digest)
            if let server {
                let remote = await server.file(path)
                XCTAssertEqual(bytes, remote?.data)
                XCTAssertEqual(record.lastRevision, remote?.revision)
            }
            if path == review {
                let second = try XCTUnwrap(store.syncFileRecord(source: other, path: path))
                XCTAssertEqual(second.lastRevision, "other-q")
                XCTAssertEqual(second.uploadedDigest, digest)
            }
        }
    }

    func testXCTestHostDisablesLaunchAndSettledPassConversion() {
        XCTAssertTrue(LibraryConversion.enabledKinds.isEmpty)
        XCTAssertTrue(LibraryConversion.live.kinds.isEmpty)
    }

    func testProductionKindsIncludeHighlightsNotesAndWritingAlongsideReadOnlyKinds() {
        XCTAssertEqual(LibraryConversion.productionKinds(in: [:]),
                       [.quiz, .plan, .dictionary, .book, .commentary, .translation, .highlights, .notes, .devotional])
    }

    func testProductionConvertsReadOnlyKindsHighlightsNotesAndWritingAfterSettlement() async throws {
        let kinds = LibraryConversion.productionKinds(in: [:])
        let (store, server, _) = try await UserModulesFixture.agreed(
            in: self, editableBook: false, notes: .myNotesOnly, editableWriting: true
        )
        let support = store.documentsURL.appendingPathComponent("Support")
        let job = LibraryConversion(database: store, phone: store.phone, support: support, kinds: kinds, finalMode: false,
                                    availableBytes: { _ in .max })
        let before = try answers(job)
        XCTAssertFalse(store.isClaimed(.highlights))
        XCTAssertFalse(store.isClaimed(.notes))
        XCTAssertFalse(store.isClaimed(.devotional))
        let original = try XCTUnwrap(store.getDevotionalEntry(id: "evening"))
        XCTAssertNotNil(original.footnotesJson)
        let reviews = LampWritingReviewStore(rootURL: store.documentsURL)
        let marks = try reviews.review(writingID: original.id)
        XCTAssertFalse(marks.isEmpty)
        let picture = try Data(contentsOf: store.documentsURL.appendingPathComponent("WritingMedia/daily/evening/map.png"))
        try await migrated(job, server)
        XCTAssertTrue(store.isClaimed(.devotional))
        let library = store.phone.library
        let morning = try await library.devotional(moduleID: "daily", id: "morning")
        XCTAssertEqual(morning?.title, "Morning")
        let evening = try await library.devotional(moduleID: "daily", id: "evening")
        let writing = try XCTUnwrap(evening)
        XCTAssertEqual(try reviews.review(writingID: writing.id), marks)
        XCTAssertNil(writing.footnotes)
        let read = try XCTUnwrap(WritingStore.entry(writing).toDevotional())
        XCTAssertEqual(read.footnotes?.map(\.plainText), ["First"])
        let folder = try XCTUnwrap(LampPortableDevotionalMedia.folderURL(
            rootURL: library.rootURL, scope: .devotional, ownerID: writing.id
        ))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("map.png")), picture)
        let documents = LampWritingDocumentStore(rootURL: store.documentsURL.appendingPathComponent("WritingWorkspaces"))
        let outline = try documents.url(writingID: writing.id, name: "outline.md")
        XCTAssertEqual(try Data(contentsOf: outline), Data("Draft".utf8))
        let backups = try FileManager.default.contentsOfDirectory(at: store.setAsideParent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Before moving devotional ") && $0.lastPathComponent.hasSuffix("Z") }
        XCTAssertEqual(backups.count, 1)
        let files = try FileManager.default.contentsOfDirectory(at: XCTUnwrap(backups.first), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "lamp" }.count, 2)
        XCTAssertTrue(store.isClaimed(.highlights))
        XCTAssertTrue(store.isClaimed(.notes))
        let notes = try await store.phone.library.verseNotes(reference: UserModulesFixture.verse)
        XCTAssertEqual(notes.map(\.content), ["In the beginning.[^1]\n![Map](media/map)"])
        let sets = try await store.phone.library.highlightSets()
        XCTAssertEqual(sets.compactMap(\.moduleID).sorted(), ["heb1-highlights-2", "personal-highlights-HEB1", "verbs"])
        XCTAssertEqual(store.claimedKinds, Set(kinds))
        XCTAssertEqual(try store.plans.getPlan(id: "start")?.name, "Beginnings")
        // The library exports the two writing archives in its own format once.
        let first = try await runPass(store, server)
        XCTAssertEqual(first.sent, ["Writing/daily.lamp", "Writing/writing.lamp"])
        let uploads = await server.attempts.filter { $0 != LampSyncSettingsStore.path }
        XCTAssertEqual(uploads.sorted(), first.sent)
        XCTAssertEqual(first.broughtDown, [])
        XCTAssertEqual(first.deletedHere, [])
        XCTAssertEqual(first.deletionsSent, [])
        XCTAssertEqual(first.missing, [:])
        let fetches = await server.fetches.filter { $0 != LampSyncSettingsStore.path }
        let deletes = await server.deleteAttempts
        XCTAssertEqual(fetches, [])
        XCTAssertEqual(deletes, [])
        try await quiet(store, server)
        try await verify(job, server: server, expected: before)
    }

    func testPublishedPictureRetryUsesTheRecordBeforeTheSource() async throws {
        let phone = try UserModulesFixture.empty(in: self)
        let server = LibraryServer()
        let path = "WritingMedia/writing/map/old.jpg"
        let good = Data([1, 2, 3])
        let revision = await server.seed(path, good)
        let manifest = try LampSyncLibraryManifest().recordingWrite(path, revision: revision, replacing: nil, at: 1)
        let remote = LibraryConversion.Server(source: source, storage: LibraryServerStorage(server: server), manifest: manifest)
        let move = PersonalConversion(database: phone, library: phone.phone.library)
        let old = phone.documentsURL.appendingPathComponent(path)
        let target = phone.phone.library.rootURL.appendingPathComponent("Media/Devotionals/map/old.jpg")
        for file in [old, target] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data([1]).write(to: old)
        try good.write(to: target)
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files[path] = .init(uploadedDigest: LibrarySyncPass.digest(good))
        try move.keepPublishedPictures(remote, records: records)
        XCTAssertEqual(try Data(contentsOf: target), good)

        try good.write(to: old)
        try Data([1]).write(to: target)
        try move.keepPublishedPictures(remote, records: .init())
        XCTAssertEqual(try Data(contentsOf: target), good)
    }

    func testLegacyWritingKeepsItsRowsWhenTheOtherDeviceConverts() async throws {
        let phone = try UserModulesFixture.empty(in: self)
        let tablet = try UserModulesFixture.empty(in: self)
        let server = LibraryServer()
        await server.seed(LampSyncSettingsStore.path, try LampSyncSettingsBundle().encoded())
        let path = "Writing/writing.lamp"
        let id = WritingCollection.id
        try phone.saveModule(Module(id: id, type: .devotional, name: "My Writing",
                                    filePath: "\(id).lamp", isEditable: true))
        var evening = DevotionalEntry(id: "evening", moduleId: id, title: "Evening", content: "", lastModified: 123)
        evening.contentJson = "Read.[^1]\n\n[^1]: First"
        evening.footnotesJson = #"[{"id":"1","content":"First"}]"#
        try phone.saveDevotionalEntry(evening)
        var morning = DevotionalEntry(id: "morning", moduleId: id, tags: [], title: " Morning ",
                                      content: "Read Genesis.", lastModified: 124)
        morning.subtitle = " Dawn "
        morning.author = ""
        morning.date = " 2024-10-27 "
        morning.category = " Study "
        morning.seriesName = "Genesis"
        morning.seriesOrder = 1
        morning.relatedIds = ""
        morning.summaryJson = #"{"text":" Beginning ","annotations":[],"footnote_refs":[]}"#
        morning.keyScripturesJson = #"[{"sv":1001001,"label":"Genesis"}]"#
        try phone.saveDevotionalEntry(morning)
        var picture = DevotionalEntry(id: "map", moduleId: id, title: "Map", content: "", lastModified: 125)
        picture.contentJson = "![Map](lamp-media://map/map.png)"
        try phone.saveDevotionalEntry(picture)
        let mediaPath = try LampSyncFolderLayout.devotionalMediaPath(
            moduleID: id, devotionalID: picture.id, filename: "map.png"
        )
        _ = try UserModulesFixture.picture(in: phone, path: mediaPath)
        // The picture already belongs to the library. The old uploader only
        // discovers files listed in media_json, so seed its revision too.
        let bytes = try Data(contentsOf: phone.documentsURL.appendingPathComponent(mediaPath))
        let revision = await server.seed(mediaPath, bytes)
        _ = try await LampSyncSettingsStore.update(in: LibraryServerStorage(server: server)) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(mediaPath, revision: revision, replacing: nil, at: 125_000)
        }
        // The server still lists earlier pictures after their paragraphs
        // were removed. Legacy sync holds even those files by path.
        let earlier = (1...9).map { "WritingMedia/writing/\($0 < 5 ? "map" : "morning")/old-\($0).jpg" }
        for path in earlier { _ = try UserModulesFixture.picture(in: phone, path: path) }
        _ = try await runPass(phone, server)
        _ = try await runPass(tablet, server)
        func rows() throws -> [Row] {
            try tablet.read { try Row.fetchAll($0, sql: "SELECT * FROM devotional_entries ORDER BY id") }
        }
        let before = try rows()
        XCTAssertEqual(before.count, 3)
        let oldPicture = try XCTUnwrap(tablet.getDevotionalEntry(id: picture.id))
        XCTAssertEqual(oldPicture.contentJson, picture.contentJson)
        XCTAssertNil(oldPicture.mediaJson)
        let tabletPicture = tablet.documentsURL.appendingPathComponent(mediaPath)
        XCTAssertEqual(try Data(contentsOf: tabletPicture), bytes)
        let oldEvening = try XCTUnwrap(tablet.getDevotionalEntry(id: evening.id))
        XCTAssertNil(oldEvening.tags)
        XCTAssertNil(oldEvening.keyScripturesJson)
        XCTAssertEqual(oldEvening.footnotesJson, evening.footnotesJson)
        let oldMorning = try XCTUnwrap(tablet.getDevotionalEntry(id: morning.id))
        XCTAssertNil(oldMorning.seriesId)
        XCTAssertEqual(oldMorning.relatedIds, "")
        XCTAssertEqual(oldMorning.summaryJson, morning.summaryJson)
        XCTAssertEqual(oldMorning.contentJson, morning.contentJson)
        XCTAssertEqual(LampPortableDevotionalMedia.plainMarkdown(from: oldMorning.contentJson), "Read Genesis.")
        let legacy = await server.file(path)
        // A previous conversion died partway through copying an orphan.
        let interrupted = phone.phone.library.rootURL.appendingPathComponent("Media/Devotionals/map/old-1.jpg")
        try FileManager.default.createDirectory(at: interrupted.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.prefix(8).write(to: interrupted)
        var job = conversion(phone, kind: .devotional)
        job.logBlocker = { XCTFail($0.publicText) }
        job.logDeferred = { XCTFail($0.publicText) }
        try await migrated(job, server)
        guard phone.isClaimed(.devotional) else { return XCTFail("Writing did not convert") }
        let folder = try XCTUnwrap(LampPortableDevotionalMedia.folderURL(
            rootURL: phone.phone.library.rootURL, scope: .devotional, ownerID: picture.id
        ))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("map.png")), bytes)
        let installedMap = try await phone.phone.library.heldWriting(id: picture.id)
        let opened = try XCTUnwrap(WritingStore.entry(XCTUnwrap(installedMap)).toDevotional())
        XCTAssertEqual(opened.media?.first?.id, "lamp-media://map/map.png")
        XCTAssertEqual(opened.media?.first?.filename, "map.png")
        for path in earlier {
            let parts = LampPath.components(path)
            let target = folder.deletingLastPathComponent().appendingPathComponent(parts[2]).appendingPathComponent(parts[3])
            XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: phone.documentsURL.appendingPathComponent(path)))
        }
        let sent = try await runPass(phone, server)
        XCTAssertEqual(sent.fetchedAgain, [])
        XCTAssertEqual(sent.broughtDown.filter { $0.hasPrefix("WritingMedia/") }, [])
        let pictureUploads = await server.attempts.filter { $0.hasPrefix("WritingMedia/") }
        XCTAssertEqual(pictureUploads, [])
        let serverPicture = await server.file(earlier[0])
        XCTAssertEqual(serverPicture?.data, bytes)
        let convertedFetches = await server.fetches.filter { $0.hasPrefix("WritingMedia/") }
        XCTAssertEqual(convertedFetches, [])
        XCTAssertEqual(sent.sent, [path])
        let converted = await server.file(path)
        XCTAssertNotEqual(legacy?.data, converted?.data)
        let archive = try XCTUnwrap(converted).data
        try await LampSyncScratchFile.with { file in
            try LampZlib.decompress(archive, to: file)
            let queue = try DatabaseQueue(path: file.path)
            try await queue.read { db in
                let first = try XCTUnwrap(DevotionalEntry.fetchOne(db, key: "evening"))
                XCTAssertNil(first.footnotesJson)
                XCTAssertEqual(first.tags, "")
                XCTAssertEqual(first.keyScripturesJson, "[]")
                let second = try XCTUnwrap(DevotionalEntry.fetchOne(db, key: "morning"))
                XCTAssertEqual(second.title, "Morning")
                XCTAssertEqual(second.subtitle, "Dawn")
                XCTAssertNil(second.author)
                XCTAssertEqual(second.date, "2024-10-27")
                XCTAssertEqual(second.category, "Study")
                XCTAssertEqual(second.seriesId, "Genesis")
                XCTAssertEqual(second.seriesName, "Genesis")
                XCTAssertEqual(second.seriesOrder, 1)
                XCTAssertNil(second.relatedIds)
                XCTAssertEqual(second.keyScripturesJson, #"[{"label":"Genesis","sv":1001001}]"#)
                XCTAssertEqual(second.summaryJson, #""Beginning""#)
                XCTAssertEqual(second.contentJson, "Read Genesis.")
                let map = try XCTUnwrap(DevotionalEntry.fetchOne(db, key: "map"))
                XCTAssertEqual(map.contentJson, "![Map](lamp-media://map/map.png)")
                XCTAssertEqual(try LampPortableDevotionalMedia.filenames(in: map.mediaJson), ["map.png"])
            }
            try queue.close()
        }

        let arrival = try await runPass(tablet, server)
        XCTAssertFalse(tablet.isClaimed(.devotional))
        XCTAssertEqual(try Data(contentsOf: tabletPicture), bytes)
        XCTAssertEqual(arrival.broughtDown, [path])
        XCTAssertEqual(arrival.sent, [])
        let attempts = await server.attempts
        XCTAssertFalse(attempts.contains(path))
        XCTAssertEqual(attempts.filter { $0.hasPrefix("WritingMedia/") }, [])
        let mediaFetches = await server.fetches.filter { $0.hasPrefix("WritingMedia/") }
        XCTAssertEqual(mediaFetches, [])
        let pending = try tablet.firstPendingModuleConflicts(type: .devotional, as: DevotionalConflict.self)
        XCTAssertNil(pending?.conflicts.map(\.id))
        XCTAssertEqual(try tablet.pendingModulePublications(type: .devotional), [])
        XCTAssertEqual(try rows(), before)
        let record = try tablet.syncFileRecord(source: source, path: path)
        XCTAssertEqual(record?.uploadedDigest, LibrarySyncPass.digest(try XCTUnwrap(legacy).data))
        try await quiet(tablet, server)
        XCTAssertEqual(try Data(contentsOf: tabletPicture), bytes)
        let held = await server.file(path)
        XCTAssertEqual(held?.revision, converted?.revision)
    }

    @concurrent func testProductionRequiresMatchingReadOnlyNotes() async throws {
        for differs in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(
                in: self, editableBook: false, notes: .withReadOnlyClass
            )
            var job = LibraryConversion(database: store, phone: store.phone,
                                        support: store.documentsURL.appendingPathComponent("Support"),
                                        kinds: LibraryConversion.productionKinds(in: [:]), finalMode: false,
                                        availableBytes: { _ in .max })
            var blocked: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { blocked.append($0) }
            if differs {
                try store.write { try $0.execute(sql: "UPDATE note_entries SET content = 'My edit' WHERE module_id = 'class'") }
            }
            func oldNotes() throws -> [Row] {
                try store.read { try Row.fetchAll($0, sql: "SELECT * FROM note_entries ORDER BY id") }
            }
            let before = try oldNotes()
            try await migrated(job, server)
            if differs {
                XCTAssertTrue(blocked.contains(.init(
                    publicText: "Library conversion notes blocked: readOnlyRowsDiffer", moduleID: "class"
                )))
                XCTAssertFalse(store.isClaimed(.notes))
                XCTAssertEqual(try oldNotes(), before)
                let files = try await store.phone.library.installedModuleFiles()
                XCTAssertFalse(files.contains { $0.module.kind == .notes })
                let notes = try await store.phone.library.verseNotes()
                XCTAssertTrue(notes.isEmpty)
            } else {
                XCTAssertTrue(store.isClaimed(.notes))
                XCTAssertEqual(try store.registry.getModule(id: "class")?.isEditable, false)
                let rows = try store.phone.read(moduleID: "class", kind: .notes) { try NoteEntry.fetchAll($0) }
                XCTAssertEqual(rows.map(\.content), ["Opening words."])
            }
        }
    }

    func testTranslationInterruptions() async throws {
        for fetch in [true, false] {
            var stops: [Step] = [.preflight]
            if !fetch { stops.append(.staged("AUX1")) }
            stops += [.installed("HEB1"), .staged("HEB1"), .pruned, .checked,
                      .beforeFlip, .beforeCommit, .committed, .notified]
            for stop in stops {
                let store: ModuleDatabase
                let remote: LibraryServer?
                let server: LibraryConversion.Server?
                if fetch {
                    (store, remote, server) = try await agreed()
                } else {
                    store = try UserModulesFixture.settled(in: self)
                    try store.write { try UserModulesFixture.addTranslation("AUX1", in: $0) }
                    remote = nil
                    server = nil
                }
                let context = "\(fetch ? "fetch" : "rebuild") \(stop)"
                var job = conversion(store, kind: .translation)
                var reached = false
                job.hook = { step in
                    if step == stop { reached = true; throw Stop() }
                }
                await job.run(server)
                XCTAssertTrue(reached, context)
                let committed = stop == .committed || stop == .notified
                XCTAssertEqual(store.isClaimed(.translation), committed, context)

                let reopened = try ModuleDatabase(at: store.fileURL)
                try await reopened.phone.load()
                let reader = TranslationDatabase(userDb: reopened)
                let ids = (fetch ? ["HEB1"] : ["AUX1", "HEB1"]).map(LampExactID.init)
                func checkReads(claimed: Bool) throws {
                    XCTAssertEqual(reopened.isClaimed(.translation), claimed, context)
                    XCTAssertEqual(try reopened.translations.getAllTranslations().map { LampExactID($0.id) }.sorted(),
                                   ids, context)
                    for id in ids {
                        let hebrew = id == LampExactID("HEB1")
                        let source = try reader.verseSource(for: id.string)
                        XCTAssertEqual(source is InstalledTranslationSource, claimed, context)
                        XCTAssertEqual(source is ModuleDatabase, !claimed, context)
                        let chapter = try reader.getChapter(translationId: id.string, book: 1, chapter: 1)
                        XCTAssertEqual(chapter.verses.map(\.ref), [1_001_001], context)
                        XCTAssertEqual(chapter.verses.map(\.text), [hebrew ? "בראשית ברא אלהים" : "Beginning"], context)
                        XCTAssertEqual(chapter.headings.map(\.text), [hebrew ? "הבריאה" : "Opening"], context)
                    }
                }
                try checkReads(claimed: committed)
                await conversion(reopened, kind: .translation).run(server)
                try checkReads(claimed: true)
                let files = try reopened.phone.installedModules().filter { $0.module.kind == .translation }
                XCTAssertEqual(files.map { LampExactID($0.module.id) }.sorted(), ids, context)
                if let remote { try await quiet(reopened, remote) }
            }
        }
    }

    func testTranslationPassQuietBeforeAndAfterClaim() async throws {
        for fetch in [true, false] {
            let (store, server, evidence) = try await agreed()
            var job = conversion(store, kind: .translation)
            job.hook = { if $0 == .checked { throw Stop() } }
            await job.run(fetch ? evidence : nil)
            // Both copies exist. Only the old store can speak for this translation.
            XCTAssertFalse(store.isClaimed(.translation))
            XCTAssertTrue(try store.phone.library.installedDatabaseExists(moduleID: "HEB1"))
            try await quiet(store, server)
            await conversion(store, kind: .translation).run(fetch ? evidence : nil)
            XCTAssertTrue(store.isClaimed(.translation))
            try await quiet(store, server)
        }
    }

    func testTranslationClaimLeavesBundledRowsInBundle() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let bundle = BundledModuleDatabase.shared
        let ids = try bundle.getAllTranslations().map { LampExactID($0.id) }.sorted()
        XCTAssertTrue(ids.contains(LampExactID("BSB")))
        let reader = TranslationDatabase(userDb: store)
        await conversion(store, kind: .translation).run(nil)
        XCTAssertTrue(store.isClaimed(.translation))
        XCTAssertEqual(try store.phone.installedModules().map { LampExactID($0.module.id) }, [LampExactID("HEB1")])
        XCTAssertEqual(try store.translations.getAllTranslations().map { LampExactID($0.id) }, [LampExactID("HEB1")])
        XCTAssertEqual(try reader.getAllTranslations().map { LampExactID($0.id) }.sorted(), (ids + [LampExactID("HEB1")]).sorted())
        for id in ids {
            XCTAssertFalse(try store.phone.library.installedDatabaseExists(moduleID: id.string))
            XCTAssertTrue(try reader.isTranslationBundled(id: id.string))
            XCTAssertTrue(try reader.verseSource(for: id.string) is BundledModuleDatabase)
        }
    }

    func testUnreadableTranslationSummaryBlocksFlip() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store, kind: .translation)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        job.hook = { step in
            guard step == .pruned else { return }
            // Keep the archive and row counts intact, but make the summary undecodable.
            let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "HEB1"))
            let queue = try DatabaseQueue(path: url.path)
            try queue.write { try $0.execute(sql: "UPDATE verses SET ref = ?", arguments: [Int64(Int32.max) + 1]) }
        }
        await job.run(nil)
        try ConversionInventory.checkCounts(in: store, phone: store.phone, kind: .translation, id: "HEB1")
        XCTAssertNil(store.phone.summary(moduleID: "HEB1", kind: .translation))
        XCTAssertEqual(lines, [.init(publicText: "Library conversion translation blocked: summaryUnavailable", moduleID: "HEB1")])
        XCTAssertFalse(store.isClaimed(.translation))
        let reader = TranslationDatabase(userDb: store)
        XCTAssertEqual(try reader.getTranslation(id: "HEB1")?.name, "בראשית")
        XCTAssertEqual(try reader.getVerse(translationId: "HEB1", ref: 1_001_001)?.text, "בראשית ברא אלהים")
    }

    func testTranslationPreparationAndFlipLogs() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let budget = Budget()
        var job = conversion(store, budget: budget, kind: .translation)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logProgress = { lines.append($0) }
        var rollback = true
        job.hook = { step in
            switch step {
            case .preflight: budget.advance(2)
            case .beforeFlip: budget.advance(1)
            case .beforeCommit:
                budget.advance(by: .milliseconds(1234))
                if rollback { throw Stop() }
            case .committed: budget.advance(3)
            default: break
            }
        }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.translation))
        rollback = false
        await job.run(nil)
        XCTAssertTrue(store.isClaimed(.translation))
        XCTAssertEqual(lines, [
            .init(publicText: "Library conversion translation prepared: modules=1 staged=0 seconds=2"),
            .init(publicText: "Library conversion translation flip rolled back: modules=1 ms=1234"),
            .init(publicText: "Library conversion translation prepared: modules=1 staged=1 seconds=2"),
            .init(publicText: "Library conversion translation flip: modules=1 ms=1234")
        ])
    }

    private func preparationAndFlipLogs(
        _ store: ModuleDatabase, kind: ModuleType
    ) async -> [LibraryConversionPreflight.LogLine] {
        let budget = Budget()
        var job = conversion(store, budget: budget, kind: kind)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logProgress = { lines.append($0) }
        var rollback = true
        job.hook = { step in
            switch step {
            case .checked: budget.advance(2)
            case .beforeFlip: budget.advance(1)
            case .beforeCommit:
                budget.advance(by: .milliseconds(1234))
                if rollback { throw Stop() }
            case .committed: budget.advance(3)
            default: break
            }
        }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(kind))
        budget.advance(43)
        rollback = false
        await job.run(nil)
        XCTAssertTrue(store.isClaimed(kind))
        return lines
    }

    func testWritingPreparationAndFlipLogs() async throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        try store.write { try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = NULL") }
        let lines = await preparationAndFlipLogs(store, kind: .devotional)
        XCTAssertEqual(lines, [
            .init(publicText: "Library conversion devotional prepared: modules=2 staged=2 seconds=2 retryAfter=43"),
            .init(publicText: "Library conversion devotional flip rolled back: modules=2 ms=1234 retryAfter=43"),
            .init(publicText: "Library conversion devotional prepared: modules=2 staged=2 seconds=2"),
            .init(publicText: "Library conversion devotional flip: modules=2 ms=1234")
        ])
    }

    func testNotesPreparationAndFlipLogs() async throws {
        let (store, _) = try UserModulesFixture.personal(in: self, myNotesOnly: true)
        let lines = await preparationAndFlipLogs(store, kind: .notes)
        XCTAssertEqual(lines, [
            .init(publicText: "Library conversion notes prepared: modules=1 staged=1 seconds=2 retryAfter=43"),
            .init(publicText: "Library conversion notes flip rolled back: modules=1 ms=1234 retryAfter=43"),
            .init(publicText: "Library conversion notes prepared: modules=1 staged=1 seconds=2"),
            .init(publicText: "Library conversion notes flip: modules=1 ms=1234")
        ])
    }

    func testHighlightsPreparationAndFlipLogs() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let lines = await preparationAndFlipLogs(store, kind: .highlights)
        XCTAssertEqual(lines, [
            .init(publicText: "Library conversion highlights prepared: modules=3 staged=3 seconds=2 retryAfter=43"),
            .init(publicText: "Library conversion highlights flip rolled back: modules=3 ms=1234 retryAfter=43"),
            .init(publicText: "Library conversion highlights prepared: modules=3 staged=3 seconds=2"),
            .init(publicText: "Library conversion highlights flip: modules=3 ms=1234")
        ])
    }

    func testInterruptedHighlightsPreparationLogsTimeWithoutStagedCount() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let budget = Budget()
        var job = conversion(store, budget: budget, kind: .highlights)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logProgress = { lines.append($0) }
        job.hook = { step in
            if case .staged = step {
                budget.advance(2)
                throw Stop()
            }
        }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.highlights))
        XCTAssertEqual(lines, [
            .init(publicText: "Library conversion highlights prepared: modules=3 seconds=2 retryAfter=20")
        ])
    }

    func testTranslationRegistryRequiresExactUnbundledOwners() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            func matches(_ ids: [String]) throws -> Bool {
                try ConversionInventory.matches(.translation, ids.map(LampExactID.init).sorted(), in: db)
            }
            XCTAssertTrue(try matches(["HEB1"]))
            try db.execute(sql: "UPDATE translations SET is_bundled = 2 WHERE id = 'HEB1'")
            XCTAssertFalse(try matches(["HEB1"]))
            try db.execute(sql: "UPDATE translations SET is_bundled = 0 WHERE id = 'HEB1'")
            for id in ["Cafe\u{301}", "guide", "start", "review"] {
                try db.execute(sql: """
                    INSERT INTO translations(id, name, abbreviation, language) VALUES (?, 'Test', 'T', 'en')
                    """, arguments: [id])
                XCTAssertFalse(try matches(["HEB1"]))
                XCTAssertEqual(try matches([id, "HEB1"]), id == "Cafe\u{301}", id)
                XCTAssertFalse(try matches(["Café", "HEB1"]))
                try db.execute(sql: "DELETE FROM translations WHERE id = ?", arguments: [id])
            }
        }
    }

    func testTranslationFingerprintIncludesEveryTableAndOnlyThisTranslation() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            func fingerprint(_ id: String = "HEB1") throws -> String {
                try ConversionInventory.fingerprint(.translation, id: id, in: db)
            }
            try UserModulesFixture.addTranslation("Café", in: db)
            let original = try fingerprint()
            let composed = try fingerprint("Café")
            try UserModulesFixture.addTranslation("heb1", in: db)
            try UserModulesFixture.addTranslation("Cafe\u{301}", in: db)
            XCTAssertEqual(try fingerprint(), original)
            XCTAssertEqual(try fingerprint("Café"), composed)
            for sql in [
                "UPDATE translations SET versification_mappings = NULL WHERE id = 'HEB1'",
                "UPDATE translations SET file_hash = 'new' WHERE id = 'HEB1'",
                "UPDATE translation_books SET chapter_count = 2 WHERE translation_id = 'HEB1'",
                "UPDATE translation_verses SET cross_references_json = NULL WHERE translation_id = 'HEB1'",
                "UPDATE translation_headings SET kind = NULL WHERE translation_id = 'HEB1'"
            ] {
                let before = try fingerprint()
                try db.execute(sql: sql)
                XCTAssertNotEqual(try fingerprint(), before, sql)
            }
        }
    }

    func testTranslationFlipRechecksSameCountEditAndRetries() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store, kind: .translation)
        var reached = false
        job.hook = { step in
            if step == .beforeFlip {
                reached = true
                try store.write { try $0.execute(sql: "UPDATE translation_headings SET text = 'Changed'") }
            }
        }
        await job.run(nil)
        XCTAssertTrue(reached)
        XCTAssertFalse(store.isClaimed(.translation))
        await conversion(store, kind: .translation).run(nil)
        XCTAssertTrue(store.isClaimed(.translation))
        try store.phone.read(moduleID: "HEB1", kind: .translation) { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM translation_headings"), "Changed")
        }
    }

    private func translationCheck(_ store: ModuleDatabase, source: String?) throws -> LibraryConversionPreflight.ModuleCheck {
        let report = try LibraryConversionPreflight.read(store, kind: .translation, source: source, availableBytes: .max)
        return try XCTUnwrap(report.first?.modules.first { $0.id == "HEB1" })
    }

    private func recordedTranslation() throws -> ModuleDatabase {
        let store = try UserModulesFixture.settled(in: self)
        let path = try LampSyncFolderLayout.modulePath(kind: .translations, moduleID: "HEB1")
        try store.write { db in
            try SyncFileRecord(source: source, path: path, lastRevision: "held", uploadedDigest: nil, updatedAt: 1).insert(db)
        }
        return store
    }

    func testBundledTranslationRowBlocksFetchAndRebuildByName() async throws {
        let store = try recordedTranslation()
        // SQLite's integer affinity still permits fractional values.
        for flag in [0.5, 2, 1] {
            try store.write { try $0.execute(sql: "UPDATE translations SET is_bundled = ?", arguments: [flag]) }
            let fetch = try translationCheck(store, source: source)
            XCTAssertFalse(fetch.noRecord)
            XCTAssertEqual(fetch.blockers, [.bundledRow])
        }
        var job = conversion(store, kind: .translation)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await job.run(nil)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion translation blocked: bundledRow", moduleID: "HEB1")])
        XCTAssertFalse(store.isClaimed(.translation))
        XCTAssertTrue(try store.phone.installedModules().isEmpty)
        do {
            try await ModuleRebuild.withDatabase(kind: .translation, moduleID: "HEB1", from: store.fileURL) { _ in
                XCTFail("Rebuilt a bundled row as a user file")
            }
        } catch ModuleRebuild.Failure.missingModule("HEB1") {}
    }

    func testHeadingAloneRequiresItsTranslationBook() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: "UPDATE translation_headings SET book = 2 WHERE translation_id = 'HEB1'") }
        XCTAssertEqual(try translationCheck(store, source: nil).missingColumn, "translation_books")
        do {
            try await ModuleRebuild.withDatabase(kind: .translation, moduleID: "HEB1", from: store.fileURL) { _ in
                XCTFail("Rebuilt a heading without its book")
            }
        } catch ModuleRebuild.Failure.notRebuildable(.translation, "HEB1", "translation_books") {}
    }

    func testMissingTranslationBookBlocksOnlyRebuilds() async throws {
        let store = try recordedTranslation()
        // The number exists in another translation, and HEB1 still has a book.
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO translations(id, name, abbreviation, language) VALUES ('other', 'Test', 'T', 'en');
                UPDATE translation_books SET translation_id = 'other', id = 'other:1' WHERE translation_id = 'HEB1';
                INSERT INTO translation_books(id, translation_id, book_number, book_id, name, testament, chapter_count)
                VALUES ('HEB1:2', 'HEB1', 2, 'Exod', 'Exodus', 'OT', 1);
                """)
        }
        let fetch = try translationCheck(store, source: source)
        XCTAssertFalse(fetch.noRecord)
        XCTAssertTrue(fetch.blockers.isEmpty)
        for endpoint in [nil, other] {
            let rebuild = try translationCheck(store, source: endpoint)
            XCTAssertEqual(rebuild.blockers, [.notRebuildable])
            XCTAssertEqual(rebuild.missingColumn, "translation_books")
        }
        var job = conversion(store, kind: .translation)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await job.run(nil)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion translation blocked: notRebuildable translation_books",
                                     moduleID: "HEB1")])
        XCTAssertFalse(store.isClaimed(.translation))
        do {
            try await ModuleRebuild.withDatabase(kind: .translation, moduleID: "HEB1", from: store.fileURL) { _ in
                XCTFail("Rebuilt verses without their book")
            }
        } catch ModuleRebuild.Failure.notRebuildable(.translation, "HEB1", "translation_books") {}
    }

    func testDictionaryRollbackAndQuietRetry() async throws {
        for fetch in [true, false] {
            let (store, server, evidence) = try await agreed()
            var job = conversion(store, kind: .dictionary)
            var reached = false
            job.hook = { step in
                if step == .beforeCommit { reached = true; throw Stop() }
            }
            await job.run(fetch ? evidence : nil)
            XCTAssertTrue(reached)
            let reopened = try ModuleDatabase(at: store.fileURL)
            try await reopened.phone.load()
            XCTAssertFalse(reopened.isClaimed(.dictionary))
            XCTAssertEqual(try reopened.dictionaries.getAllModules().map(\.id), ["roots", "terms"])
            await conversion(reopened, kind: .dictionary).run(fetch ? evidence : nil)
            XCTAssertEqual(reopened.claimedKinds, [.dictionary])
            XCTAssertEqual(try reopened.dictionaries.media(moduleID: "terms").map(\.filename), ["dawn.png"])
            try await quiet(reopened, server)
        }
    }

    func testDictionaryPrunesOnlyItsUnchangedStage() async throws {
        for replace in [false, true] {
            let store = try UserModulesFixture.settled(in: self)
            var job = conversion(store, kind: .dictionary)
            job.hook = { if $0 == .staged("terms") { throw Stop() } }
            await job.run(nil)
            XCTAssertFalse(store.isClaimed(.dictionary))
            if replace {
                try store.write { try $0.execute(sql: "UPDATE modules SET name = 'Replacement' WHERE id = 'terms'") }
                try await ModuleRebuild.withDatabase(kind: .dictionary, moduleID: "terms", from: store.fileURL) {
                    _ = try await store.phone.library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try store.deleteModuleAndEntries(id: "terms")
            let reopened = try ModuleDatabase(at: store.fileURL)
            await conversion(reopened, kind: .dictionary).run(nil)
            XCTAssertEqual(reopened.isClaimed(.dictionary), !replace)
            let files = try reopened.phone.installedModules()
            XCTAssertEqual(files.map(\.module.id).sorted(), replace ? ["roots", "terms"] : ["roots"])
            if replace { XCTAssertEqual(files.first { $0.module.id == "terms" }?.module.name, "Replacement") }
        }
    }

    func testCommentaryRollbackAndQuietRetry() async throws {
        let stops: [Step] = [.preflight, .installed("beginnings"), .installed("origins"),
                             .staged("origins"), .beforeFlip, .beforeCommit, .committed]
        for fetch in [true, false] {
            for stop in stops {
                try await interruptCommentary(fetch: fetch, at: stop)
            }
        }
    }

    private func interruptCommentary(fetch: Bool, at stop: Step) async throws {
        let (store, server, evidence) = try await agreed()
        var job = conversion(store, kind: .commentary)
        var reached = false
        let path = "Commentaries/origins.lamp"
        let before = try store.syncFileRecord(source: source, path: path)
        job.hook = { step in
            if step == stop { reached = true; throw Stop() }
        }
        await job.run(fetch ? evidence : nil)
        XCTAssertTrue(reached, "\(stop)")
        if stop == .staged("origins") {
            let files = try await store.phone.conversionLibrary.installedModuleFiles()
            let series = try XCTUnwrap(files.first { $0.module.id == "origins" })
            try FileManager.default.removeItem(at: series.fileURL)
        }
        let reopened = try ModuleDatabase(at: store.fileURL)
        try await reopened.phone.load()
        XCTAssertEqual(reopened.isClaimed(.commentary), stop == .committed)
        if stop != .committed {
            XCTAssertEqual(try reopened.syncFileRecord(source: source, path: path)?.uploadedDigest, before?.uploadedDigest)
        }
        XCTAssertEqual(try reopened.commentaries.getAllCommentaryBooks().count, 3)
        try await quiet(reopened, server)
        await conversion(reopened, kind: .commentary).run(fetch ? evidence : nil)
        XCTAssertEqual(reopened.claimedKinds, [.commentary])
        XCTAssertEqual(try reopened.commentaries.media(moduleID: "origins").map(\.filename), ["map.png"])
        try await quiet(reopened, server)
    }

    func testClaimedCommentaryImportsReplacesAndRemovesInLibrary() async throws {
        let (store, server, evidence) = try await agreed()
        await conversion(store, kind: .commentary).run(evidence)
        XCTAssertTrue(store.isClaimed(.commentary))
        func volume(id: String, title: String) throws -> URL {
            let json = """
                {"meta":{"schemaVersion":"2.3","id":"\(id)","type":"commentary","title":"\(title)",
                         "seriesFull":"Studies","seriesAbbrev":"ST"},"book":"Gen","bookNumber":1,
                 "chapters":[{"chapter":1,"sections":[{"id":"start","title":"Beginning","sv":1001001,
                    "blocks":[{"type":"paragraph","content":{"text":"Read Genesis."}}]}]}]}
                """
            let folder = store.documentsURL.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return try LampModuleCompiler().compile(
                data: Data(json.utf8), sourceFilename: "\(id).json",
                destinationURL: folder.appendingPathComponent("\(id).lamp")
            ).outputURL
        }
        let id = "studies"
        let path = "Commentaries/studies.lamp"
        let manager = ModuleSyncManager.forPass(in: store)
        try await manager.importModuleFromFile(url: volume(id: id, title: "First"), moduleType: .commentary)
        XCTAssertNil(try store.registry.oldModule(id: id, excluding: []))
        XCTAssertEqual(try store.commentaries.getModule(id: id)?.name, "First")
        let sent = try await runPass(store, server)
        XCTAssertEqual(sent.sent, [path])
        try await quiet(store, server)
        let revision = await server.seed(path, try Data(contentsOf: volume(id: id, title: "Revised")))
        _ = try await recordReplacement(revision, at: path, in: evidence.storage)
        let changed = try await runPass(store, server)
        XCTAssertEqual(changed.broughtDown, [path])
        XCTAssertEqual(try store.commentaries.getModule(id: id)?.name, "Revised")
        try await tombstone(path, on: server)
        let removed = try await runPass(store, server)
        XCTAssertEqual(removed.deletedHere, [path])
        XCTAssertNil(try store.commentaries.getModule(id: id))

        let target = ModuleDeletion(type: .commentary, moduleID: "origins", name: "Origins")
        try await target.perform(in: store) {
            ModuleSyncManager.recordModuleRemoval(type: .commentary, moduleId: "origins", source: self.source, database: store)
        }
        let local = try await runPass(store, server)
        XCTAssertTrue(local.deletionsSent.contains("Commentaries/origins.lamp"))
        XCTAssertNil(try store.commentaries.getCommentarySeries(id: "origins"))
        XCTAssertEqual(try store.registry.oldModule(id: "origins", excluding: [])?.type, .commentary)
        try await quiet(store, server)
    }

    func testCommentaryPrunesOnlyItsUnchangedStage() async throws {
        for replace in [false, true] {
            let store = try UserModulesFixture.settled(in: self)
            var job = conversion(store, kind: .commentary)
            job.hook = { if $0 == .staged("beginnings") { throw Stop() } }
            await job.run(nil)
            XCTAssertFalse(store.isClaimed(.commentary))
            if replace {
                try store.write { try $0.execute(sql: "UPDATE commentary_books SET title = 'New' WHERE module_id = 'beginnings'") }
                try await ModuleRebuild.withDatabase(kind: .commentary, moduleID: "beginnings", from: store.fileURL) {
                    _ = try await store.phone.library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try store.deleteModuleAndEntries(id: "beginnings")
            let reopened = try ModuleDatabase(at: store.fileURL)
            await conversion(reopened, kind: .commentary).run(nil)
            XCTAssertEqual(reopened.isClaimed(.commentary), !replace)
            XCTAssertEqual(try reopened.phone.installedModules().map(\.module.id), replace ? ["beginnings"] : ["origins"])
        }
    }

    func testBookRollbackAndQuietRetry() async throws {
        for fetch in [true, false] {
            let (store, server, evidence) = try await agreed()
            var job = conversion(store, kind: .book)
            var reached = false
            job.hook = { step in
                if step == .beforeCommit { reached = true; throw Stop() }
            }
            await job.run(fetch ? evidence : nil)
            XCTAssertTrue(reached)
            let reopened = try ModuleDatabase(at: store.fileURL)
            try await reopened.phone.load()
            XCTAssertFalse(reopened.isClaimed(.book))
            XCTAssertEqual(try reopened.books.getAllModules().map(\.id), ["guide"])
            await conversion(reopened, kind: .book).run(fetch ? evidence : nil)
            XCTAssertEqual(reopened.claimedKinds, [.book])
            XCTAssertEqual(try reopened.books.getBookModule(id: "guide")?.mediaReferences.map(\.filename), ["map.png"])
            try await quiet(reopened, server)
        }
    }

    func testBookPrunesOnlyItsUnchangedStage() async throws {
        for replace in [false, true] {
            let store = try UserModulesFixture.settled(in: self, editableBook: false)
            var job = conversion(store, kind: .book)
            job.hook = { if $0 == .staged("guide") { throw Stop() } }
            await job.run(nil)
            XCTAssertFalse(store.isClaimed(.book))
            if replace {
                try store.write { try $0.execute(sql: "UPDATE book_modules SET title = 'Replacement' WHERE id = 'guide'") }
                try await ModuleRebuild.withDatabase(kind: .book, moduleID: "guide", from: store.fileURL) {
                    _ = try await store.phone.library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try store.deleteModuleAndEntries(id: "guide")
            let reopened = try ModuleDatabase(at: store.fileURL)
            await conversion(reopened, kind: .book).run(nil)
            XCTAssertEqual(reopened.isClaimed(.book), !replace)
            let files = try reopened.phone.installedModules()
            XCTAssertEqual(files.map(\.module.id).sorted(), replace ? ["guide"] : [])
            if replace { XCTAssertEqual(files.first { $0.module.id == "guide" }?.module.name, "Replacement") }
        }
    }

    func testPlanRollbackAndQuietRetry() async throws {
        for fetch in [true, false] {
            let (store, server, evidence) = try await agreed()
            var job = conversion(store, kind: .plan)
            var reached = false
            job.hook = { step in
                if step == .beforeCommit { reached = true; throw Stop() }
            }
            await job.run(fetch ? evidence : nil)
            XCTAssertTrue(reached)
            let reopened = try ModuleDatabase(at: store.fileURL)
            try await reopened.phone.load()
            XCTAssertFalse(reopened.isClaimed(.plan))
            XCTAssertEqual(try reopened.plans.getPlan(id: "start")?.name, "Beginnings")
            let next = conversion(reopened, kind: .plan)
            await next.run(fetch ? evidence : nil)
            XCTAssertEqual(reopened.claimedKinds, [.plan])
            XCTAssertEqual(try reopened.plans.getPlanDay(planId: "start", day: 1)?.readings.first?.sv, 1_001_001)
            try await quiet(reopened, server)
        }
    }

    func testFetchAndRebuild() async throws {
        for fetch in [true, false] {
            let (store, server, evidence) = try await agreed()
            let job = conversion(store)
            let before = try answers(job)
            await job.run(fetch ? evidence : nil)
            let gets = await server.fetches.sorted()
            XCTAssertEqual(gets, fetch ? [practice, review] : [])
            try await verify(job, server: fetch ? server : nil, expected: before)
            let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                        deviceName: "Phone", database: store)
            _ = try await side.seeded(store.libraryRecords(source: source), comparingWith: .init())
            let gathered = try await side.gather()
            await side.cleanUp()
            let quizzes = gathered.local.filter { $0.kind == .module(.quizzes) }
            XCTAssertEqual(quizzes.map(\.path).sorted(), [practice, review])
            for quiz in quizzes {
                XCTAssertFalse(gathered.heldWithoutAFile.contains(quiz.path))
                XCTAssertEqual(quiz.digest, try LampSyncContentRevision.digest(forFileAt: quiz.url))
                XCTAssertNil(gathered.savedAt[quiz.path])
            }
            try await quiet(store, server)

            // Give the other endpoint the same agreements for everything
            // except its own review revision, retained across conversion.
            var second = try store.libraryRecords(source: other)
            let first = try store.libraryRecords(source: source)
            for (path, record) in first.sources[source]?.files ?? [:] where path != review {
                second.sources[other, default: .init()].files[path] = record
            }
            try store.saveLibraryRecords(second, source: other)
            let original = await server.file(review)
            await server.restore(review, .init(data: try XCTUnwrap(original).data, revision: "other-q"))
            try await quiet(store, server, endpoint: other)
        }
    }

    private func claimedICloudQuiz() async throws -> (ModuleDatabase, ICloudLibraryStorage) {
        let store = try UserModulesFixture.empty(in: self)
        await conversion(store).run(nil)
        let url = try quizFile(in: store, id: "review", name: "Local")
        try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: url, moduleType: .quiz)
        let root = store.documentsURL.appendingPathComponent("Cloud")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (store, ICloudLibraryStorage(store: LampSyncDirectoryStore(root: root)))
    }

    func testClaimedICloudSeedRequiresMatchingManifestMember() async throws {
        let (store, storage) = try await claimedICloudQuiz()
        let digest = try LampSyncContentRevision.digest(forFileAt: installed("review", in: store).fileURL)
        let revision = LampSyncDirectoryStore.revision(forDigest: digest)
        let removed = try LampSyncLibraryManifest().recordingWrite(
            review, revision: revision, replacing: nil, at: 1
        ).removing(review, at: 2, revision: revision)
        let different = try LampSyncLibraryManifest().recordingWrite(
            review, revision: LampSyncDirectoryStore.revision(forDigest: String(repeating: "0", count: 64)),
            replacing: nil, at: 1
        )
        for manifest in [LampSyncLibraryManifest(), different, removed] {
            let side = PhonePassLibrary(storage: storage, source: storage.librarySource, deviceName: "Phone", database: store)
            let records = await side.seeded(.init(), comparingWith: manifest)
            await side.cleanUp()
            XCTAssertNil(records.record(review, in: storage.librarySource)?.uploadedDigest, "\(manifest)")
        }
    }

    func testClaimedICloudSeedDoesNotAuthorizeDeletion() async throws {
        let (store, storage) = try await claimedICloudQuiz()
        let side = PhonePassLibrary(storage: storage, source: storage.librarySource, deviceName: "Phone", database: store)
        let digest = try LampSyncContentRevision.digest(forFileAt: installed("review", in: store).fileURL)
        let initial = try LampSyncLibraryManifest().recordingWrite(
            review, revision: LampSyncDirectoryStore.revision(forDigest: digest), replacing: nil, at: 1
        )
        let records = await side.seeded(.init(), comparingWith: initial)
        let seed = try XCTUnwrap(records.record(review, in: storage.librarySource))
        XCTAssertEqual(seed.uploadedDigest, digest)
        XCTAssertEqual(seed.installedRevision, LampSyncDirectoryStore.revision(forDigest: digest))
        let saved = try XCTUnwrap(LampFileModification.date(of: installed("review", in: store).fileURL))
        let manifest = try LampSyncLibraryManifest().removing(
            review, at: LampSyncSavedAt.milliseconds(saved) + 1, revision: "old"
        )
        await side.open(.init(manifest: manifest))
        let gathered = try await side.gather()
        await side.cleanUp()
        let blocked = await side.blocked
        XCTAssertEqual(blocked.paths, [review])
        XCTAssertFalse(gathered.local.contains { $0.kind == .module(.quizzes) })

        // Persisting the synthetic seed would let the very next pass delete it.
        _ = try await LampSyncSettingsStore.update(in: storage) { $0.manifest = manifest }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = await LibrarySyncPass(storage: storage, source: storage.librarySource,
                                         database: store, defaults: defaults, finalMode: false)
        for _ in 0..<2 {
            guard case .synced(_, let report) = try await pass.run() else { throw Stop() }
            XCTAssertEqual(report.missing, [review: .unrecordedTombstone])
            XCTAssertNil(try store.syncFileRecord(source: storage.librarySource, path: review))
            XCTAssertEqual(try installed("review", in: store).module.name, "Local")
        }
    }

    func testClaimedICloudSeedNeedsAListedMemberAtItsRevision() async throws {
        let store = try UserModulesFixture.empty(in: self)
        await conversion(store).run(nil)
        let url = try quizFile(in: store, id: "review", name: "Local")
        try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: url, moduleType: .quiz)
        let root = store.documentsURL.appendingPathComponent("Cloud")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Quizzes"), withIntermediateDirectories: true)
        let storage = ICloudLibraryStorage(store: LampSyncDirectoryStore(root: root))
        let digest = try LampSyncContentRevision.digest(forFileAt: url)
        let revision = LampSyncDirectoryStore.revision(forDigest: digest)
        let manifest = try LampSyncLibraryManifest().recordingWrite(review, revision: revision, replacing: nil, at: 1)
        _ = try await LampSyncSettingsStore.update(in: storage) { $0.manifest = manifest }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = await LibrarySyncPass(storage: storage, source: storage.librarySource,
                                         database: store, defaults: defaults, finalMode: false)

        // A matching revision in the bundle alone proves nothing.
        guard case .synced(_, let absent) = try await pass.run() else { throw Stop() }
        XCTAssertEqual(absent.missing, [review: .notOnServer])
        XCTAssertNil(try store.syncFileRecord(source: storage.librarySource, path: review))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(review).path))

        try FileManager.default.copyItem(at: url, to: root.appendingPathComponent(review))
        guard case .synced(_, let present) = try await pass.run() else { throw Stop() }
        XCTAssertEqual(present.line, "nothing to do")
        let record = try XCTUnwrap(store.syncFileRecord(source: storage.librarySource, path: review))
        XCTAssertEqual(record.lastRevision, revision)
        XCTAssertEqual(record.uploadedDigest, digest)
    }

    @MainActor
    func testQuizLibraryRefreshesAfterImport() async throws {
        let store = try UserModulesFixture.empty(in: self)
        await conversion(store).run(nil)
        let library = QuizLibrary(database: store, includeBundle: false)
        await library.reload()
        XCTAssertEqual(library.rows?.count, 0)
        let url = try compileQuiz(in: store, id: "creation", name: "Creation").outputURL
        let document = try await ModuleSyncManager.readDocument(at: url)
        try await library.install(document)
        XCTAssertEqual(library.rows?.map { $0.module.name }, ["Creation"])
    }

    private func quizFile(in store: ModuleDatabase, id: String, name: String) throws -> URL {
        let compiled = try compileQuiz(in: store, id: id, name: name)
        // An empty, non-final DEFLATE block gives the same database a
        // different encoding. Repacking it loses the server's exact bytes.
        let original = try Data(contentsOf: compiled.outputURL)
        try (Data([0, 0, 0, 255, 255]) + original).write(to: compiled.outputURL)
        return compiled.outputURL
    }

    private func compileQuiz(in store: ModuleDatabase, id: String, name: String) throws -> ModuleCompilationResult {
        let json = #"""
            {"meta":{"schemaVersion":"1.0","id":"\#(id)","type":"quiz","planId":"start","name":"\#(name)",
              "questionsPerReading":1,"ageGroups":[{"id":"adult","label":"Adult","ageRange":"18+"}]},
             "days":[{"day":1,"readings":[{"sv":1001001,"ev":1001001,"quizzes":{"adult":[
              {"question":"Who created the heavens?","answer":"God.","theme":"narrative",
               "christFocused":false,"references":[1001001]}]}}]}]}
            """#
        // Local and server copies can share an ID. Give each its own
        // folder so the compiler can name both files after the module.
        let folder = store.documentsURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("\(id).lamp")
        return try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: url
        )
    }

    private func installed(_ id: String, in store: ModuleDatabase) throws -> LampInstalledModuleFile {
        try XCTUnwrap(store.phone.installedModules().first { $0.module.kind == .quiz && $0.module.id == id })
    }

    private func tombstone(_ path: String, on server: LibraryServer) async throws {
        let file = await server.file(path)
        let revision = try XCTUnwrap(file?.revision)
        _ = try await LampSyncSettingsStore.update(in: LibraryServerStorage(server: server)) { bundle in
            let written = try XCTUnwrap(bundle.manifest.entry(at: path)?.presentSince)
            bundle.manifest = try bundle.manifest.removing(path, at: written + 1, revision: revision)
        }
        try await server.delete(path, condition: .ifRevision(revision))
    }

    func testHeldEditableBookSurvivesAbsenceButNotATombstone() async throws {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self)
        let path = "Books/guide.lamp"
        XCTAssertEqual(try store.registry.getModule(id: "guide")?.isEditable, true)
        let original = await server.file(path)
        try await server.delete(path, condition: .unconditional)
        let absent = try await runPass(store, server)
        XCTAssertEqual(absent.missing[path], .notOnServer)
        XCTAssertEqual(absent.deletedHere, [])
        XCTAssertEqual(try store.books.getBookSections(moduleId: "guide").count, 2)

        await server.restore(path, try XCTUnwrap(original))
        try await tombstone(path, on: server)
        let removed = try await runPass(store, server)
        XCTAssertEqual(removed.deletedHere, [path])
        XCTAssertNil(try store.registry.getModule(id: "guide"))
        XCTAssertNil(try store.books.getBookModule(id: "guide"))
        XCTAssertTrue(try store.books.getBookSections(moduleId: "guide").isEmpty)
        XCTAssertNil(try store.syncFileRecord(source: source, path: path))
    }

    func testHeldEditableBookDownloadsReplacementOnceAndReplacesSections() async throws {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self)
        let path = "Books/guide.lamp"
        XCTAssertEqual(try store.registry.getModule(id: "guide")?.isEditable, true)
        try await quiet(store, server)
        let json = #"""
            {"meta":{"schemaVersion":"1.0","id":"guide","type":"book","title":"Revised guide",
                     "language":"en","isEditable":true,"coverMediaId":"map"},
             "media":[{"id":"map","type":"image","filename":"map.png","mimeType":"image/png"}],
             "sections":[{"id":"new","type":"chapter","title":"New chapter","content":[{"type":"paragraph","content":{"text":"New."}}]}]}
            """#
        let compiled = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "guide.json",
            destinationURL: store.documentsURL.appendingPathComponent("guide.lamp")
        )
        let revision = await server.seed(path, try Data(contentsOf: compiled.outputURL))
        _ = try await recordReplacement(revision, at: path, in: LibraryServerStorage(server: server))

        let changed = try await runPass(store, server)
        let downloads = await server.fetches.filter { $0 == path }
        XCTAssertEqual(downloads, [path])
        XCTAssertEqual(changed.broughtDown, [path])
        XCTAssertEqual(try store.syncFileRecord(source: source, path: path)?.lastRevision, revision)
        XCTAssertEqual(try store.books.getBookModule(id: "guide")?.title, "Revised guide")
        XCTAssertEqual(try store.books.getBookSections(moduleId: "guide").map(\.id), ["guide:new"])
        XCTAssertEqual(try store.registry.getModule(id: "guide")?.isEditable, true)
        try await quiet(store, server)
    }

    func testClaimedQuizTakesServerReplacementAndOnlyAnExplicitDeletion() async throws {
        let (store, server, evidence) = try await agreed()
        await conversion(store).run(evidence)
        let oldName = try oldQuiz(in: store, id: "review")?.name
        let update = try Data(contentsOf: quizFile(in: store, id: "review", name: "Updated"))
        let revision = await server.seed(review, update)
        let written = try await recordReplacement(revision, at: review, in: evidence.storage)
        // A later filesystem touch is neither a choice of the old version
        // over the replacement nor a choice to undo a removal.
        func touch(after time: Int64) throws {
            let date = Date(timeIntervalSince1970: Double(time) / 1000 + 2)
            let url = try installed("review", in: store).fileURL
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try touch(after: written)
        let first = try await runPass(store, server)
        XCTAssertEqual(first.broughtDown, [review])
        XCTAssertEqual(first.sent, [])
        let file = try installed("review", in: store)
        XCTAssertEqual(file.module.name, "Updated")
        XCTAssertEqual(try Data(contentsOf: file.fileURL), update)
        XCTAssertEqual(try oldQuiz(in: store, id: "review")?.name, oldName)
        XCTAssertEqual(try store.syncFileRecord(source: source, path: review)?.lastRevision, revision)
        try await quiet(store, server)

        try await server.delete(review, condition: .unconditional)
        let absent = try await runPass(store, server)
        XCTAssertEqual(absent.missing, [review: .notOnServer])
        XCTAssertEqual(absent.deletedHere, [])
        XCTAssertEqual(absent.sent, [])
        XCTAssertEqual(try Data(contentsOf: file.fileURL), update)
        await server.restore(review, .init(data: update, revision: revision))
        try await tombstone(review, on: server)
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        try touch(after: XCTUnwrap(manifest.entry(at: review)?.deletedAt))
        let deleted = try await runPass(store, server)
        XCTAssertEqual(deleted.deletedHere, [review])
        XCTAssertEqual(deleted.sent, [])
        let resurrected = await server.file(review)
        XCTAssertNil(resurrected)
        XCTAssertEqual(deleted.missing, [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.fileURL.path))
        XCTAssertNil(store.phone.library.installedDatabaseURL(moduleID: "review"))
        XCTAssertEqual(try store.phone.installedModules().map { $0.module.id }, ["practice"])
        XCTAssertNil(try store.syncFileRecord(source: source, path: review))
        XCTAssertEqual(try oldQuiz(in: store, id: "review")?.name, oldName)
        try await quiet(store, server)
    }

    private let translationPath = "Translations/HEB1.lamp"

    private func claimedTranslation() async throws -> (ModuleDatabase, LibraryServer, LibraryConversion.Server) {
        let (store, server, evidence) = try await agreed()
        await conversion(store, kind: .translation).run(evidence)
        XCTAssertTrue(store.isClaimed(.translation))
        return (store, server, evidence)
    }

    private func replacementTranslation(in store: ModuleDatabase) throws -> URL {
        let json = """
            {"meta":{"schemaVersion":"1.0","type":"translation","id":"HEB1","name":"Revised Genesis",
             "abbreviation":"HEB1","language":"en"},
             "books":[{"number":1,"id":"Gen","name":"Genesis","testament":"OT","chapters":[
             {"chapter":1,"verses":[{"v":1,"content":"One word"},{"v":2,"content":"Another"}]}]}]}
            """
        return try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "HEB1.json",
            destinationURL: store.documentsURL.appendingPathComponent("HEB1.lamp")
        ).outputURL
    }

    // Count the ID-specific notice separately from catalog membership
    // announcements. Drain the main queue only after the operation returns.
    private func translationNotices(during work: () async throws -> Void) async throws -> Int {
        await MainActor.run {}
        let count = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(forName: .translationsDidChange, object: nil, queue: nil) { notice in
            guard let id = notice.object as? String, LampExactID.same(id, "HEB1") else { return }
            XCTAssertTrue(Thread.isMainThread)
            count.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await work()
        return await MainActor.run { count.withLock { $0 } }
    }

    func testClaimedTranslationReplacementRefreshesReaderAndPlan() async throws {
        let (store, server, evidence) = try await claimedTranslation()
        let reader = TranslationDatabase(userDb: store)
        let plan = try XCTUnwrap(store.plans.getPlan(id: "start"))
        let date = try XCTUnwrap(Calendar.iso8601.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        var settings = UserSettings()
        settings.readerTranslationId = "HEB1"
        settings.planWpm = 1
        func metadata() -> PlanMetaData {
            store.phone.planMetadata.metaData(for: plan, date: date, userSettings: settings,
                                              translations: reader, readDay: store.plans.getPlanDay)
        }
        // A build crossing an invalidation must not refill the cache.
        let interrupted = store.phone.planMetadata.metaData(
            for: plan, date: date, userSettings: settings, translations: reader
        ) { id, day in
            store.phone.planMetadata.invalidate(translationID: "HEB1")
            return try store.plans.getPlanDay(planId: id, day: day)
        }
        let before = metadata()
        XCTAssertTrue(interrupted.isFullyResolved)
        XCTAssertFalse(interrupted === before)
        XCTAssertTrue(before.isFullyResolved)
        XCTAssertEqual(before.readingTime, 3)
        XCTAssertTrue(before === metadata())
        XCTAssertEqual(try reader.getVerseNumbers(translationId: "HEB1", book: 1, chapter: 1), [1])
        let bytes = try Data(contentsOf: replacementTranslation(in: store))
        let revision = await server.seed(translationPath, bytes)
        _ = try await recordReplacement(revision, at: translationPath, in: evidence.storage)
        let notices = try await translationNotices {
            let report = try await runPass(store, server)
            XCTAssertEqual(report.broughtDown, [translationPath])
            XCTAssertEqual(report.sent, [])
        }
        XCTAssertEqual(notices, 1)
        XCTAssertEqual(try reader.getTranslation(id: "HEB1")?.name, "Revised Genesis")
        XCTAssertEqual(try reader.getVerseNumbers(translationId: "HEB1", book: 1, chapter: 1), [1, 2])
        XCTAssertEqual(try reader.getVerse(translationId: "HEB1", ref: 1_001_001)?.text, "One word")
        XCTAssertEqual(metadata().readingTime, 2)
        XCTAssertEqual(try store.syncFileRecord(source: source, path: translationPath)?.lastRevision, revision)
        try await quiet(store, server)
    }

    func testClaimedTranslationOnlyTombstoneRemovesAndNotifies() async throws {
        let (store, server, _) = try await claimedTranslation()
        let reader = TranslationDatabase(userDb: store)
        let original = await server.file(translationPath)
        try await server.delete(translationPath, condition: .unconditional)
        let missing = try await translationNotices {
            let report = try await runPass(store, server)
            XCTAssertEqual(report.missing, [translationPath: .notOnServer])
            XCTAssertEqual(report.deletedHere, [])
        }
        XCTAssertEqual(missing, 0)
        XCTAssertNotNil(try reader.getTranslation(id: "HEB1"))
        await server.restore(translationPath, try XCTUnwrap(original))
        try await tombstone(translationPath, on: server)
        let removed = try await translationNotices {
            let report = try await runPass(store, server)
            XCTAssertEqual(report.deletedHere, [translationPath])
        }
        XCTAssertEqual(removed, 1)
        XCTAssertNil(try reader.getTranslation(id: "HEB1"))
        XCTAssertFalse(try store.phone.library.installedDatabaseExists(moduleID: "HEB1"))
        XCTAssertNotNil(try store.getTranslation(id: "HEB1"))
        XCTAssertNil(try store.syncFileRecord(source: source, path: translationPath))
        try await quiet(store, server)
    }

    func testClaimedTranslationHandReplacementUploadsOnce() async throws {
        let (store, server, _) = try await claimedTranslation()
        let old = try XCTUnwrap(store.getTranslation(id: "HEB1"))
        let picked = try replacementTranslation(in: store)
        let bytes = try Data(contentsOf: picked)
        let manager = ModuleSyncManager.forPass(in: store)
        let notices = try await translationNotices {
            try await manager.importModuleFromFile(url: picked, moduleType: .translation)
        }
        XCTAssertEqual(notices, 1)
        XCTAssertEqual(try manager.translationImportLibrary().namesByTranslationID["HEB1"], "Revised Genesis")
        // Fixtures keep automatic sync off. Exercise the publication step
        // against just this server, without scheduling a background pass.
        try await manager.publishImportedFile(type: .translation, moduleId: "HEB1", fileName: "HEB1.lamp",
                                              to: LibraryServerStorage(server: server)) {
            XCTFail("A claimed import must leave publication to the pass")
            return bytes
        }
        let before = await server.file(translationPath)
        XCTAssertNotEqual(before?.data, bytes)
        let report = try await runPass(store, server)
        XCTAssertEqual(report.sent, [translationPath])
        let attempts = await server.attempts.filter { $0 == translationPath }
        XCTAssertEqual(attempts, [translationPath])
        let uploaded = await server.file(translationPath)
        XCTAssertEqual(uploaded?.data, bytes)
        XCTAssertEqual(try store.getTranslation(id: "HEB1")?.fileHash, old.fileHash)
        XCTAssertEqual(try store.getTranslation(id: "HEB1")?.name, old.name)
        let repeated = try await translationNotices { try await quiet(store, server) }
        XCTAssertEqual(repeated, 0)
        let removed = try await translationNotices {
            try await store.phone.remove(moduleID: "HEB1", kind: .translation)
        }
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(try manager.translationImportLibrary().replaceableTranslationIDs.contains("HEB1"))
    }

    private func makeTranslationUnreadable(in store: ModuleDatabase) async throws {
        let files = try store.phone.installedModules()
        let database = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "HEB1"))
        try Data("broken database".utf8).write(to: database, options: .atomic)
        try await store.phone.load { files }
        guard case .unreadable = store.phone.translationCatalog().entry(LampExactID("HEB1")) else {
            return XCTFail("Expected a listed translation with an unreadable summary")
        }
    }

    func testTranslationImportOffersUnreadableReplacement() async throws {
        let (store, _, _) = try await claimedTranslation()
        try await makeTranslationUnreadable(in: store)
        let review = try ModuleSyncManager.forPass(in: store).translationImportLibrary()
        XCTAssertTrue(review.replaceableTranslationIDs.contains("HEB1"))
        XCTAssertEqual(review.namesByTranslationID["HEB1"], "HEB1")
        XCTAssertEqual(review.abbreviationsByTranslationID["HEB1"], "HEB1")
    }

    func testHandImportRepairsUnreadableTranslation() async throws {
        let (store, _, _) = try await claimedTranslation()
        try await makeTranslationUnreadable(in: store)
        let file = try replacementTranslation(in: store)
        try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: file, moduleType: .translation)
        XCTAssertEqual(try store.translations.getTranslation(id: "HEB1")?.name, "Revised Genesis")
    }

    func testTranslationImportRefusesMissingListingAndUnknownID() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager.forPass(in: store)
        let file = try replacementTranslation(in: store)
        _ = try await store.phone.library.install(from: file)
        try store.write { try store.recordClaim(.translation, in: $0) }
        XCTAssertThrowsError(try manager.translationImportLibrary()) {
            XCTAssertEqual($0 as? PhoneLibrary.ReadError, .unresolved)
        }
        try await store.phone.load()
        let review = try manager.translationImportLibrary()
        XCTAssertEqual(review.replaceableTranslationIDs, ["HEB1"])
        XCTAssertTrue(review.otherModuleIDs.contains("BSB"))
        XCTAssertEqual(review.namesByTranslationID["HEB1"], "Revised Genesis")

        // Even a published list can omit an existing database. Recheck
        // that exact ID before letting a hand import write over it.
        try await store.phone.load { [] }
        do {
            try await manager.importModuleFromFile(url: file, moduleType: .translation)
            XCTFail("Replaced an unlisted translation")
        } catch ModuleSyncError.importFailed(let message) {
            XCTAssertTrue(message.contains("could not be read"), message)
        }
    }

    func testTranslationSharingUsesTheClaimedFileName() async throws {
        let (store, server, _) = try await claimedTranslation()
        var retired = try XCTUnwrap(store.getTranslation(id: "HEB1"))
        retired.filePath = "old.lamp"
        try store.saveTranslation(retired)
        let library = ModuleSharing.Library(store: LibraryServerStorage(server: server),
                                            recorded: ["Translations/old.lamp", translationPath],
                                            installed: store.registry, folder: store.documentsURL)
        XCTAssertEqual(try library.path(moduleID: "HEB1", type: .translation, name: retired.name), translationPath)
        try await makeTranslationUnreadable(in: store)
        XCTAssertEqual(try library.path(moduleID: "HEB1", type: .translation, name: retired.name), translationPath)
    }

    func testClaimedHandImportPublishesOnPassAndHandRemovalTombstonesIt() async throws {
        let (store, server, evidence) = try await agreed()
        await conversion(store).run(evidence)
        let path = "Quizzes/local.lamp"
        let url = try quizFile(in: store, id: "local", name: "Local")
        let bytes = try Data(contentsOf: url)
        try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: url, moduleType: .quiz)
        let file = try installed("local", in: store)
        XCTAssertEqual(try Data(contentsOf: file.fileURL), bytes)
        XCTAssertNil(try oldQuiz(in: store, id: "local"))
        XCTAssertNil(try store.syncFileRecord(source: source, path: path))
        let before = await server.file(path)
        XCTAssertNil(before)
        let imported = try await runPass(store, server)
        XCTAssertEqual(imported.sent, [path])
        let uploaded = await server.file(path)
        XCTAssertEqual(uploaded?.data, bytes)
        try await quiet(store, server)

        let target = ModuleDeletion(type: .quiz, moduleID: "local", name: "Local")
        try await target.perform(in: store) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.fileURL.path))
            ModuleSyncManager.recordModuleRemoval(type: .quiz, moduleId: "local", source: self.source, database: store)
        }
        XCTAssertEqual(try store.pendingManifestChanges(source: source).map(\.path), [path])
        let removed = try await runPass(store, server)
        XCTAssertEqual(removed.deletionsSent, [path])
        let gone = await server.file(path)
        XCTAssertNil(gone)
        let bundle = await server.file(LampSyncSettingsStore.path)
        let entry = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest.entry(at: path)
        XCTAssertNotNil(entry?.deletedAt)
        XCTAssertEqual(entry?.isMember, false)
        try await quiet(store, server)

        // With no record left, picking even the same old archive is a
        // choice. Pin the import clock just after the removal.
        let epoch = Date(timeIntervalSince1970: 0)
        try FileManager.default.setAttributes([.modificationDate: epoch], ofItemAtPath: url.path)
        let deleted = try XCTUnwrap(entry?.deletedAt)
        let now = Date(timeIntervalSince1970: Double(deleted / 1000 + 2))
        try await ModuleSyncManager(database: store, now: { now }).importModuleFromFile(url: url, moduleType: .quiz)
        let again = try installed("local", in: store)
        XCTAssertEqual(LampFileModification.date(of: again.fileURL), now)
        XCTAssertEqual(LampFileModification.date(of: url), epoch)
        XCTAssertNil(try store.syncFileRecord(source: source, path: path))
        let restored = try await runPass(store, server)
        XCTAssertEqual(restored.sent, [path])
        XCTAssertEqual(restored.missing, [:])
        let restoredBundle = await server.file(LampSyncSettingsStore.path)
        let member = try LampSyncSettingsBundle.decode(XCTUnwrap(restoredBundle).data).manifest.entry(at: path)
        XCTAssertEqual(member?.isMember, true)
        XCTAssertGreaterThan(try XCTUnwrap(member?.presentSince), deleted)
        try await quiet(store, server)
    }

    func testRebuiltUnrecordedQuizUploadsOnce() async throws {
        try await checkUploadOnce(kind: .quiz, path: review)
    }

    func testRebuiltUnrecordedDictionaryUploadsOnce() async throws {
        try await checkUploadOnce(kind: .dictionary, path: "Dictionaries/roots.lamp")
    }

    func testRebuiltUnrecordedCommentaryUploadsOnce() async throws {
        try await checkUploadOnce(kind: .commentary, path: "Commentaries/origins.lamp")
    }

    func testRebuiltUnrecordedBookUploadsOnce() async throws {
        try await checkUploadOnce(kind: .book, path: "Books/guide.lamp")
    }

    private func checkUploadOnce(kind: ModuleType, path: String) async throws {
        let (store, server, _) = try await agreed()
        try await tombstone(path, on: server)
        // No evidence of this path at this endpoint, even in the manifest.
        let snapshot = try await LampSyncSettingsStore.update(in: LibraryServerStorage(server: server)) { bundle in
            bundle.manifest = bundle.manifest.pruned(now: .max, present: [])
        }
        XCTAssertNil(snapshot.bundle.manifest.entry(at: path))
        try store.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [source, path])
        }
        await conversion(store, kind: kind).synced(
            source: source, storage: LibraryServerStorage(server: server), manifest: snapshot.bundle.manifest
        )
        XCTAssertTrue(store.isClaimed(kind))
        let file = try XCTUnwrap(store.phone.installedModules().first { try $0.syncPath() == path })
        let report = try await runPass(store, server)
        XCTAssertEqual(report.sent, [path])
        let attempts = await server.attempts.filter { $0 != LampSyncSettingsStore.path }
        XCTAssertEqual(attempts, [path])
        let body = await server.file(path)
        XCTAssertEqual(body?.data, try Data(contentsOf: file.fileURL))
        try await quiet(store, server)
    }

    func testUnrecordedTombstoneMarksModuleAndBlocksTheWholeClaimedKind() async throws {
        let (store, server, _) = try await agreed()
        try store.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [source, review])
        }
        let original = await server.file(review)
        try await tombstone(review, on: server)
        await conversion(store).run(nil)
        let before = try answers(conversion(store))
        let file = try installed("review", in: store)
        XCTAssertEqual(LampFileModification.date(of: file.fileURL), Date(timeIntervalSince1970: 0))
        // A different quiz would be fetched if only the disputed path were withheld.
        await server.seed(practice, try Data(contentsOf: quizFile(in: store, id: "practice", name: "Later")))
        for listed in [false, true] {
            // The deleted revision may still be listed awaiting a reap.
            if listed { await server.restore(review, try XCTUnwrap(original)) }
            let report = try await runPass(store, server)
            XCTAssertEqual(report.missing, [review: .unrecordedTombstone])
            XCTAssertTrue(report.line.contains("blocked by a deletion 1: \(review)"))
            XCTAssertEqual(report.deletedHere, [])
            XCTAssertEqual(report.broughtDown, [])
            let attempts = await server.attempts.filter { $0 != LampSyncSettingsStore.path }
            let fetches = await server.fetches.filter { $0 != LampSyncSettingsStore.path }
            let deletes = await server.deleteAttempts
            XCTAssertEqual(attempts + fetches + deletes, [])
            XCTAssertNil(try store.syncFileRecord(source: source, path: review))
            XCTAssertEqual(try answers(conversion(store)), before)
        }
    }

    func testClaimedInstallInterruptedBeforeRecordAgreesWithoutWritingBack() async throws {
        let (store, server, evidence) = try await agreed()
        await conversion(store).run(evidence)
        let original = try XCTUnwrap(store.syncFileRecord(source: source, path: review))
        let url = try quizFile(in: store, id: "review", name: "From server")
        let bytes = try Data(contentsOf: url)
        let revision = await server.seed(review, bytes)
        // Run exactly through the install callback. The engine's next
        // instruction would record the return value or the download digest.
        let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                    deviceName: "Phone", database: store)
        _ = try await side.seeded(store.libraryRecords(source: source), comparingWith: .init())
        let result = try await side.install(review, from: url, agreedDigest: original.uploadedDigest)
        XCTAssertNil(result)
        // The app is killed before the end-of-batch inventory refresh.
        XCTAssertEqual(try Data(contentsOf: installed("review", in: store).fileURL), bytes)
        XCTAssertEqual(try store.syncFileRecord(source: source, path: review)?.lastRevision, original.lastRevision)
        let reopened = try ModuleDatabase(at: store.fileURL)
        let report = try await runPass(reopened, server)
        XCTAssertEqual(report.sent, [])
        let writes = await server.attempts.filter { $0 != LampSyncSettingsStore.path }
        XCTAssertEqual(writes, [])
        let record = try XCTUnwrap(reopened.syncFileRecord(source: source, path: review))
        XCTAssertEqual(record.lastRevision, revision)
        XCTAssertEqual(record.uploadedDigest, LibrarySyncPass.digest(bytes))
        XCTAssertEqual(try Data(contentsOf: installed("review", in: reopened).fileURL), bytes)
        try await quiet(reopened, server)
    }

    private func recordReplacement(_ revision: String, at path: String, in storage: any LampSyncRemoteStore) async throws -> Int64 {
        let snapshot = try await LampSyncSettingsStore.update(in: storage) { bundle in
            let previous = bundle.manifest.entry(at: path)
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: previous?.revision,
                at: try XCTUnwrap(previous?.presentSince) + 1
            )
        }
        return try XCTUnwrap(snapshot.bundle.manifest.entry(at: path)?.presentSince)
    }

    func testClaimedReconciliationPrefersTheLaterChoiceConditionally() async throws {
        for (pickedLater, sameBytes) in [(true, false), (false, false), (true, true)] {
            // Re-picking the agreed bytes looks just like touching the file.
            // Even a later pick of those bytes loses to a newer server copy.
            let localWins = pickedLater && !sameBytes
            let (store, server, evidence) = try await agreed()
            await conversion(store).run(evidence)
            let original = try installed("review", in: store)
            let remote = try Data(contentsOf: quizFile(in: store, id: "review", name: "Remote"))
            let revision = await server.seed(review, remote)
            let written = try await recordReplacement(revision, at: review, in: evidence.storage)
            let local = try quizFile(in: store, id: "review", name: "Local")
            if sameBytes { try Data(contentsOf: original.fileURL).write(to: local) }
            let date = Date(timeIntervalSince1970: Double(written) / 1000 + (pickedLater ? 2 : -2))
            try await ModuleSyncManager(database: store, now: { date }).importModuleFromFile(url: local, moduleType: .quiz)
            let file = try installed("review", in: store)
            let report = try await runPass(store, server)
            XCTAssertEqual(report.sent, localWins ? [review] : [])
            XCTAssertEqual(report.broughtDown, localWins ? [] : [review])
            let condition = await server.writeConditions[review]
            XCTAssertEqual(condition, localWins ? .ifRevision(revision) : nil)
            let expected = localWins ? try Data(contentsOf: local) : remote
            let final = await server.file(review)
            XCTAssertEqual(final?.data, expected)
            XCTAssertEqual(try Data(contentsOf: file.fileURL), expected)
            XCTAssertEqual(try installed("review", in: store).module.name, localWins ? "Local" : "Remote")
            try await quiet(store, server)
        }
    }

    func testRefusedPreferredUploadIsNotReportedAsBroughtDown() async throws {
        let (store, server, evidence) = try await agreed()
        await conversion(store).run(evidence)
        let remote = try quizFile(in: store, id: "review", name: "Remote")
        let revision = await server.seed(review, try Data(contentsOf: remote))
        let written = try await recordReplacement(revision, at: review, in: evidence.storage)
        let date = Date(timeIntervalSince1970: Double(written) / 1000 + 2)
        let local = try quizFile(in: store, id: "review", name: "Local")
        try await ModuleSyncManager(database: store, now: { date }).importModuleFromFile(url: local, moduleType: .quiz)
        let other = try quizFile(in: store, id: "review", name: "Another device")
        await server.replaceBeforeNextWrite(review, with: try Data(contentsOf: other))

        // The outer pass logs the report and throws on a refusal. Inspect
        // that report directly from the engine's failed outcome.
        let storage = LibraryServerStorage(server: server)
        let side = PhonePassLibrary(storage: storage, source: source, deviceName: "Phone", database: store)
        var records = try await side.seeded(store.libraryRecords(source: source), comparingWith: .init())
        let engine = LampSyncBundlePass(store: storage, library: side, source: source)
        let outcome = try await engine.run(
            gathering: { try await side.gather() }, records: &records,
            plannedKinds: { $0 == .module(.quizzes) }, receiving: { await side.open($0.bundle) }
        )
        await side.cleanUp()
        XCTAssertEqual(outcome.reconciled, [review])
        XCTAssertEqual(outcome.failures.count, 1)
        let condition = await server.writeConditions[review]
        XCTAssertEqual(condition, .ifRevision(revision))
        let report = LibrarySyncPass.Report(outcome, preferred: await side.preferredPaths)
        XCTAssertEqual(report.sent, [])
        XCTAssertEqual(report.broughtDown, [])
        XCTAssertEqual(try installed("review", in: store).module.name, "Local")
    }

    func testFailedClaimedListingRefusesEveryClaimButStillSendsNotes() async throws {
        let (store, server, _) = try await agreed()
        try store.write { db in
            try store.recordClaim(.quiz, in: db)
            try store.recordClaim(.dictionary, in: db)
        }
        // No successful launch snapshot. A file in place of Modules makes
        // the real core listing fail, including when iCloud tries to seed.
        let root = store.phone.library.rootURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("Modules"))
        let url = try quizFile(in: store, id: "local", name: "Local")
        do {
            try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: url, moduleType: .quiz)
            XCTFail("Imported without reading the library")
        } catch ModuleSyncError.importFailed(let reason) {
            XCTAssertTrue(reason.contains("library could not be read"), reason)
        }
        let cloud = ICloudLibraryStorage(store: LampSyncDirectoryStore(root: root))
        let side = PhonePassLibrary(storage: cloud, source: cloud.librarySource, deviceName: "Phone", database: store)
        let seeded = await side.seeded(.init(), comparingWith: .init())
        XCTAssertNil(seeded.record(review, in: cloud.librarySource))
        let gathered = try await side.gather()
        await side.cleanUp()
        let blocked = await side.blocked
        XCTAssertTrue(blocked.contains(review))
        XCTAssertTrue(blocked.contains("Dictionaries/terms.lamp"))
        XCTAssertTrue(blocked.contains("DictionaryMedia/terms/map.png"))
        XCTAssertNotNil(gathered.refused["Quizzes"])
        XCTAssertNotNil(gathered.refused["Dictionaries"])

        let id = LampSyncLocalDeletion.notesCollectionID
        // A different verse arrived from the other device. Both changes
        // must survive the merge, including the one sent back to the server.
        let incomingID = NoteEntry.panelID(moduleId: id, verseId: 1_001_005)
        let incoming = NoteEntry(id: incomingID, moduleId: id, verseId: 1_001_005, content: "Incoming")
        let remote = try ModuleSyncManager.notesArchive([incoming], moduleID: id)
        await server.seed("Notes/notes.lamp", remote)
        try store.saveNoteEntry(NoteEntry(
            id: NoteEntry.panelID(moduleId: id, verseId: 1_001_004), moduleId: id,
            verseId: 1_001_004, content: "Sent despite a damaged listing"
        ))
        await server.seed(review, Data("not to be fetched".utf8))
        do {
            _ = try await runPass(store, server)
            XCTFail("An unchecked library must be reported")
        } catch LibrarySyncError.incomplete(let failures) {
            XCTAssertTrue(failures.contains { $0.contains("Quizzes: Could not list installed modules") })
            XCTAssertTrue(failures.contains { $0.contains("Dictionaries: Could not list installed modules") })
        }
        let writes = await server.writes
        let fetches = await server.fetches
        XCTAssertTrue(writes.contains("Notes/notes.lamp"))
        XCTAssertFalse(fetches.contains(review))
        XCTAssertEqual(try store.getNoteEntry(id: incomingID)?.content, "Incoming")
        let note = await server.file("Notes/notes.lamp")
        XCTAssertEqual(try store.syncFileRecord(source: source, path: "Notes/notes.lamp")?.lastRevision, note?.revision)
    }

    func testClaimedPlanDeletionRemovesOnlyTheLibraryInstall() async throws {
        let (store, server, _) = try await agreed()
        let path = "Plans/start.lamp"
        try store.write { db in try store.recordClaim(.plan, in: db) }
        let remote = await server.file(path)
        let url = store.documentsURL.appendingPathComponent("start.lamp")
        try XCTUnwrap(remote).data.write(to: url)
        try await store.phone.library.installReporting(from: url)
        try await store.phone.load()
        let file = try XCTUnwrap(store.phone.installedModules().first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                              ofItemAtPath: file.fileURL.path)
        try await tombstone(path, on: server)
        #if DEBUG
        let count = store.phone.loadCount
        #endif
        let report = try await runPass(store, server)
        #if DEBUG
        XCTAssertEqual(store.phone.loadCount, count)
        #endif
        XCTAssertEqual(report.deletedHere, [path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.fileURL.path))
        XCTAssertTrue(try store.phone.installedModules().isEmpty)
        XCTAssertNotNil(try store.read { try Plan.fetchOne($0, key: "start") })
        XCTAssertNil(try store.plans.getPlan(id: "start"))
        XCTAssertNil(try store.syncFileRecord(source: source, path: path))
        try await quiet(store, server)
    }

    func testClaimedInstallsBypassArchiveShortcutAndRefreshOncePerBatch() async throws {
        let (store, server, evidence) = try await agreed()
        let replacement = try quizFile(in: store, id: "review", name: "Replacement")
        let second = try quizFile(in: store, id: "practice", name: "Second")
        let digest = try LampSyncContentRevision.digest(forFileAt: replacement)
        let original = try XCTUnwrap(oldQuiz(in: store, id: "review")?.name)
        func makeSide() -> PhonePassLibrary {
            PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source, deviceName: "Phone",
                             database: store, isAppDatabase: true, archivedDigests: { ["review": digest] })
        }
        // A first pass, no record. The injected archive really does skip the
        // old store, so the same setup would skip a claimed install too.
        let before = makeSide()
        _ = try await before.gather()
        _ = try await before.install(review, from: replacement)
        await before.cleanUp()
        XCTAssertEqual(try oldQuiz(in: store, id: "review")?.name, original)

        await conversion(store).run(evidence)
        let side = makeSide()
        _ = try await side.gather()
        #if DEBUG
        let count = store.phone.loadCount
        #endif
        _ = try await side.install(review, from: replacement)
        _ = try await side.install(practice, from: second)
        XCTAssertEqual(try installed("review", in: store).module.name, original)
        await side.finishInstalling()
        await side.cleanUp()
        #if DEBUG
        XCTAssertEqual(store.phone.loadCount, count + 1)
        #endif
        XCTAssertEqual(try installed("review", in: store).module.name, "Replacement")
        XCTAssertEqual(try installed("practice", in: store).module.name, "Second")
        XCTAssertEqual(try oldQuiz(in: store, id: "review")?.name, original)
    }

    func testBatchKeepsTheFirstClaimedKindAndProtectsItsMediaFolder() async throws {
        let (store, server, _) = try await agreed()
        try store.write { db in
            try store.recordClaim(.quiz, in: db)
            try store.recordClaim(.plan, in: db)
        }
        let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                    deviceName: "Phone", database: store)
        _ = try await side.gather()
        let quiz = try quizFile(in: store, id: "start", name: "First")
        _ = try await side.install("Quizzes/start.lamp", from: quiz)
        XCTAssertTrue(try store.phone.installedModules().isEmpty)

        // Core keys by ID alone. The plan must not replace the quiz
        // between its install and the one refresh at the end of the batch.
        let remote = await server.file("Plans/start.lamp")
        let plan = store.documentsURL.appendingPathComponent("start.lamp")
        try XCTUnwrap(remote).data.write(to: plan)
        _ = try await side.install("Plans/start.lamp", from: plan)
        let picture = store.documentsURL.appendingPathComponent("map.png")
        try Data("image".utf8).write(to: picture)
        _ = try await side.install("BookMedia/START/map.png", from: picture)
        await side.finishInstalling()
        await side.cleanUp()
        XCTAssertEqual(try installed("start", in: store).module.name, "First")
        let cache = store.documentsURL.appendingPathComponent("ModuleMediaCache/START/map.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    func testFailedBatchRefreshKeepsInstallAndRetriesOnNextRead() async throws {
        let (store, server, evidence) = try await agreed()
        await conversion(store).run(evidence)
        let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                    deviceName: "Phone", database: store)
        let replacement = try quizFile(in: store, id: "review", name: "Replacement")
        _ = try await side.install(review, from: replacement)
        let root = store.phone.library.rootURL
        let modules = root.appendingPathComponent("Modules")
        let held = root.appendingPathComponent("Held")
        let manager = FileManager.default
        try manager.moveItem(at: modules, to: held)
        try Data().write(to: modules)
        await side.finishInstalling()
        await side.cleanUp()
        XCTAssertNil(store.phone.installedModuleFiles)
        try manager.removeItem(at: modules)
        try manager.moveItem(at: held, to: modules)
        XCTAssertEqual(try installed("review", in: store).module.name, "Replacement")
    }

    func testClaimedDictionaryReconcileIgnoresStaleRegistryRows() async throws {
        let (store, server, _) = try await agreed()
        try store.write { db in try store.recordClaim(.dictionary, in: db) }
        let path = "Dictionaries/terms.lamp"
        let body = await server.file(path)
        let url = store.documentsURL.appendingPathComponent("terms.lamp")
        try XCTUnwrap(body).data.write(to: url)
        XCTAssertNil(try store.registry.getModule(id: "terms"))
        XCTAssertTrue(try store.registry.oldModules(excluding: []).contains { $0.id == "terms" })
        let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                    deviceName: "Phone", database: store)
        XCTAssertTrue(side.reconcilesIndependently(path))
        let gathered = try await side.gather()
        XCTAssertFalse(gathered.heldWithoutAFile.contains(path))
        let result = try await side.reconcile([path: url])
        await side.finishInstalling()
        await side.cleanUp()
        XCTAssertTrue(result.isEmpty)
        let file = try XCTUnwrap(store.phone.installedModules().first)
        XCTAssertEqual(try file.syncPath(), path)
        XCTAssertEqual(try Data(contentsOf: file.fileURL), try Data(contentsOf: url))
    }

    func testClaimSnapshotSurvivesAFlipDuringThePass() async throws {
        let (store, server, _) = try await agreed()
        let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                    deviceName: "Phone", database: store)
        try store.write { db in
            try store.recordClaim(.quiz, in: db)
            try store.recordClaim(.plan, in: db)
            try store.recordClaim(.dictionary, in: db)
            try store.recordClaim(.book, in: db)
            try store.recordClaim(.commentary, in: db)
        }
        XCTAssertFalse(side.reconcilesIndependently(review))
        let gathered = try await side.gather()
        XCTAssertTrue(gathered.heldWithoutAFile.contains(review))
        XCTAssertTrue(gathered.heldWithoutAFile.contains("Plans/start.lamp"))
        XCTAssertTrue(gathered.heldWithoutAFile.contains("Dictionaries/terms.lamp"))
        XCTAssertTrue(gathered.heldWithoutAFile.contains("Books/guide.lamp"))
        let path = "Commentaries/origins.lamp"
        XCTAssertTrue(gathered.heldWithoutAFile.contains(path))
        let archive = await server.file(path)
        let series = store.documentsURL.appendingPathComponent("origins.lamp")
        try XCTUnwrap(archive).data.write(to: series)
        let manager = ModuleSyncManager.forPass(in: store)
        XCTAssertTrue(try manager.commentaryMediaItems(moduleId: "origins").isEmpty)
        XCTAssertEqual(try manager.commentaryMediaItems(moduleId: "origins", claims: side.claims).count, 1)
        _ = try await side.install(path, from: series)
        let book = await server.file("Books/guide.lamp")
        let url = store.documentsURL.appendingPathComponent("guide.lamp")
        try XCTUnwrap(book).data.write(to: url)
        _ = try await side.install("Books/guide.lamp", from: url)
        let replacement = try quizFile(in: store, id: "review", name: "Replacement")
        _ = try await side.install(review, from: replacement)
        await side.finishInstalling()
        await side.cleanUp()
        XCTAssertEqual(try oldQuiz(in: store, id: "review")?.name, "Replacement")
        XCTAssertTrue(try store.phone.installedModules().isEmpty)

        // Even a later preflight of the old inventory must see its actual filename.
        try store.write { try $0.execute(sql: "UPDATE modules SET file_path = 'old.lamp' WHERE id IN ('terms', 'guide', 'origins')") }
        let seriesReport = try LibraryConversionPreflight.read(store, kind: .commentary, source: nil, availableBytes: .max)
        XCTAssertEqual(seriesReport.first?.modules.first { $0.id == "origins" }?.unexpectedPath, "Commentaries/old.lamp")
        let books = try LibraryConversionPreflight.read(store, kind: .book, source: nil, availableBytes: .max)
        XCTAssertEqual(books.first?.modules.first?.unexpectedPath, "Books/old.lamp")
        let reports = try LibraryConversionPreflight.read(store, kind: .dictionary, source: nil, availableBytes: .max)
        XCTAssertEqual(reports.first?.modules.first { $0.id == "terms" }?.unexpectedPath, "Dictionaries/old.lamp")
    }

    @MainActor func testUnloadedClaimedInventoryCannotAuthorizeReplacementOnMain() async throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in try store.recordClaim(.quiz, in: db) }
        XCTAssertNil(store.phone.installedModuleFiles)
        XCTAssertNotNil(ModuleSyncManager.forPass(in: store).existingModuleName(id: "unknown"))
        XCTAssertTrue(store.holdsAnotherKindOfModule(id: "unknown", than: .book))
        try await store.phone.load()
        XCTAssertNil(ModuleSyncManager.forPass(in: store).existingModuleName(id: "unknown"))
        XCTAssertFalse(store.holdsAnotherKindOfModule(id: "unknown", than: .book))
    }

    func testClaimedIDsIncludeLibraryOnlyModulesAndIgnoreRemovedRows() async throws {
        let (store, _, evidence) = try await agreed()
        await conversion(store).run(evidence)
        let url = try quizFile(in: store, id: "local", name: "Local")
        try await ModuleSyncManager.forPass(in: store).importModuleFromFile(url: url, moduleType: .quiz)
        let manager = ModuleSyncManager.forPass(in: store)
        XCTAssertEqual(manager.existingModuleName(id: "local"), "Local")
        XCTAssertTrue(store.holdsAnotherKindOfModule(id: "local", than: .book))
        XCTAssertFalse(store.holdsAnotherKindOfModule(id: "local", than: .quiz))
        XCTAssertTrue(try store.moduleIDs(otherThan: .book).contains("local"))
        XCTAssertFalse(try store.moduleIDs(otherThan: .quiz).contains("local"))
        try await store.phone.remove(moduleID: "review", kind: .quiz)
        XCTAssertNotNil(try oldQuiz(in: store, id: "review"))
        XCTAssertNil(manager.existingModuleName(id: "review"))
        XCTAssertFalse(store.holdsAnotherKindOfModule(id: "review", than: .book))
        XCTAssertFalse(try store.moduleIDs(otherThan: .book).contains("review"))
    }

    func testResetLeavesClaimedFilesAndBlocksAnEmptyFlip() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        await job.run(nil)
        XCTAssertTrue(store.isClaimed(.quiz))
        let files = try store.claimedModules()
        XCTAssertEqual(files.count, 2)
        let before = try files.map { try Data(contentsOf: $0.fileURL) }
        try store.forceResetDatabase()
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertEqual(lines.map(\.publicText), ["Library conversion quiz blocked: libraryOnly"])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0.fileURL) }, before)
    }

    func testMissingOnServerBlocksTheKind() async throws {
        let (store, server, evidence) = try await agreed()
        var job = conversion(store)
        let before = try answers(job)
        let remote = await server.file(review)
        let original = try XCTUnwrap(remote)
        XCTAssertEqual(original.revision, try store.syncFileRecord(source: source, path: review)?.lastRevision)
        try await server.delete(review, condition: .unconditional)

        // Neither a gap in a populated folder nor a completely empty server
        // permits rebuilding a module we have a record for.
        let empty = LibraryServer()
        let blank = LibraryConversion.Server(source: source, storage: LibraryServerStorage(server: empty), manifest: .init())
        for (listing, missing) in [(evidence, "review"), (blank, "practice")] {
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            await job.run(listing)
            XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: missingOnServer", moduleID: missing)])
            XCTAssertFalse(store.isClaimed(.quiz))
            XCTAssertEqual(try answers(job), before)
            let files = try await job.phone.conversionLibrary.installedModuleFiles()
            XCTAssertTrue(files.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: job.noteURL.path))
            XCTAssertNil(try store.syncFileRecord(source: other, path: review)?.uploadedDigest)
        }
        let early = await server.fetches
        XCTAssertEqual(early, [])

        await server.restore(review, original)
        await job.run(evidence)
        let gets = await server.fetches.sorted()
        XCTAssertEqual(gets, [practice, review])
        try await verify(job, server: server, expected: before)
        try await quiet(store, server)
    }

    func testInterruptions() async throws {
        let steps: [Step] = [.preflight, .installed("practice"), .staged("practice"),
                             .installed("review"), .staged("review"), .pruned, .checked,
                             .beforeFlip, .beforeCommit, .committed, .notified]
        for fetch in [true, false] {
            let (base, _, agreedServer) = try await agreed()
            let reference = conversion(base)
            await reference.run(fetch ? agreedServer : nil)
            XCTAssertTrue(base.isClaimed(.quiz))
            let expected = try answers(reference)
            for stop in steps {
                let (store, server, evidence) = try await agreed()
                var job = conversion(store)
                var reached = false
                job.hook = { step in
                    guard step == stop else { return }
                    reached = true
                    throw Stop()
                }
                await job.run(fetch ? evidence : nil)
                XCTAssertTrue(reached, "\(stop)")
                let committed = stop == .committed || stop == .notified
                XCTAssertEqual(store.isClaimed(.quiz), committed)
                let reopened = try ModuleDatabase(at: store.fileURL)
                let next = conversion(reopened)
                try await next.phone.load()
                XCTAssertEqual(reopened.isClaimed(.quiz), committed)
                let claims = try reopened.read { try String.fetchAll($0, sql: "SELECT kind FROM library_claims") }
                XCTAssertEqual(claims, committed ? ["quiz"] : [])
                if !committed {
                    XCTAssertNil(try reopened.syncFileRecord(source: other, path: review)?.uploadedDigest)
                }
                XCTAssertEqual(try answers(next), expected)
                try await quiet(reopened, server)
                await next.run(fetch ? evidence : nil)
                try await verify(next, server: fetch ? server : nil, expected: expected)
            }
        }
    }

    func testMissingArchiveAfterRenameAndStaleNote() async throws {
        for damage in ["archive", "note", "none"] {
            let (store, server, evidence) = try await agreed()
            var job = conversion(store)
            let expected = try answers(job)
            job.hook = { if $0 == .staged("practice") { throw Stop() } }
            await job.run(evidence)
            let files = try await job.phone.conversionLibrary.installedModuleFiles()
            let first = try XCTUnwrap(files.first)
            if damage == "archive" {
                // C1 renames the database first. Leave only that file.
                try FileManager.default.removeItem(at: first.fileURL)
            } else if damage == "note" {
                try Data("stale".utf8).write(to: job.noteURL)
            }
            let reopened = try ModuleDatabase(at: store.fileURL)
            let next = conversion(reopened)
            try await next.phone.load()
            XCTAssertFalse(reopened.isClaimed(.quiz))
            XCTAssertEqual(try answers(next), expected)
            try await quiet(reopened, server)
            await server.resetLog()
            await next.run(evidence)
            let gets = await server.fetches.sorted()
            XCTAssertEqual(gets, damage == "none" ? [review] : [practice, review])
            try await verify(next, server: server, expected: expected)
        }
    }

    func testClaimOnlyChangesAtCommit() throws {
        let store = try UserModulesFixture.empty(in: self)
        XCTAssertThrowsError(try store.write { db -> Void in
            try store.recordClaim(.quiz, in: db)
            XCTAssertFalse(store.isClaimed(.quiz))
            throw Stop()
        })
        XCTAssertFalse(store.isClaimed(.quiz))
        try store.write { db in
            try store.recordClaim(.quiz, in: db)
            XCTAssertFalse(store.isClaimed(.quiz))
        }
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertTrue(try ModuleDatabase(at: store.fileURL).isClaimed(.quiz))
    }

    func testCanonicalAliasBlocksFlipForEverySourceAndListing() async throws {
        let path = "Quizzes/Café.lamp"
        let alias = "Quizzes/Cafe\u{301}.lamp"
        for reason in ["source", "other", "listing", "exact"] {
            let (store, server, online) = try await agreed()
            try store.write { db in
                try db.execute(sql: """
                    PRAGMA defer_foreign_keys = ON;
                    UPDATE quiz_modules SET id = 'Café' WHERE id = 'review';
                    UPDATE quiz_questions SET quiz_module_id = 'Café' WHERE quiz_module_id = 'review';
                    """)
                try db.execute(sql: "UPDATE sync_file_records SET path = ? WHERE path = ?", arguments: [path, review])
            }
            var job = conversion(store)
            var reachedFlip = false
            if reason == "listing" {
                // Without a record, a different spelling must still prevent a rebuild.
                try store.write { db in
                    try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [source, path])
                }
                await server.seed(alias, Data())
            } else {
                let data = try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "Café", from: store.fileURL) {
                    try LampPublishedSQLite.pack(databaseAt: $0)
                }
                let revision = try XCTUnwrap(store.syncFileRecord(source: source, path: path)?.lastRevision)
                await server.restore(path, .init(data: data, revision: revision))
            }
            if reason == "source" || reason == "other" {
                // Introduce a second spelling after preflight. The canonical
                // lookup still selects the newer exact row at the active source.
                job.hook = { step in
                    if step == .beforeFlip {
                        reachedFlip = true
                        try store.write { db in
                            try SyncFileRecord(source: reason == "source" ? self.source : self.other,
                                               path: alias, lastRevision: "old", updatedAt: 1).insert(db)
                        }
                    }
                }
            }
            await job.run(online)
            XCTAssertEqual(reachedFlip, reason == "source" || reason == "other", reason)
            XCTAssertEqual(store.isClaimed(.quiz), reason == "exact", reason)
            XCTAssertEqual(try store.syncFileRecord(source: other, path: path)?.uploadedDigest != nil,
                           reason == "exact", reason)
        }
    }

    @MainActor private func migrated(
        _ job: LibraryConversion, _ server: LibraryServer, fail: Bool = false
    ) async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = LibrarySyncPass(storage: LibraryServerStorage(server: server), source: source,
                                   database: job.database, defaults: defaults, finalMode: false)
        if fail { await server.failNextRevision(of: LampSyncSettingsStore.path) }
        do {
            let outcome = try await pass.runIfMigrated(conversion: job, knownArchiveRevision: fail ? "\"old\"" : nil)
            XCTAssertFalse(fail)
            guard case .synced = outcome else { return XCTFail("Expected a settled pass") }
        } catch let error as URLError where fail && error.code == .timedOut {}
    }

    func testRunIfMigratedConvertsOnlyOnSettlement() async throws {
        let (store, server, _) = try await agreed()
        var job = conversion(store)
        let expected = try answers(job)
        job.clock = { XCTFail("Started conversion on a failed pass"); return .now }
        for _ in 0..<3 {
            try await migrated(job, server, fail: true)
            XCTAssertFalse(store.isClaimed(.quiz))
            XCTAssertFalse(FileManager.default.fileExists(atPath: job.noteURL.path))
        }
        let early = await server.fetches.filter { $0.hasPrefix("Quizzes/") }
        XCTAssertEqual(early, [])
        job.clock = { .now }
        try await migrated(job, server)
        let quizzes = await server.fetches.filter { $0.hasPrefix("Quizzes/") }.sorted()
        XCTAssertEqual(quizzes, [practice, review])
        try await verify(job, server: server, expected: expected)
    }

    @MainActor func testIncompleteAndNotMigratedPassesSkipConversion() async throws {
        let (store, server, _) = try await agreed()
        var job = conversion(store)
        job.clock = { XCTFail("Started conversion without a settled pass"); return .now }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = LibrarySyncPass(storage: LibraryServerStorage(server: server), source: source,
                                   database: store, defaults: defaults, finalMode: false)

        // A failed import leaves the quizzes eligible, but the pass incomplete.
        let path = "Plans/start.lamp"
        await server.seed(path, Data("broken plan".utf8))
        do {
            _ = try await pass.runIfMigrated(conversion: job)
            XCTFail("Expected an incomplete pass")
        } catch LibrarySyncError.incomplete(let failures) {
            XCTAssertTrue(failures.contains { $0.contains(path) }, "\(failures)")
        }
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.noteURL.path))

        let archive = try LampSyncArchive(entries: [])
            .replacingEntry(at: "Modules/Translations/KJV.lamp", with: Data("module".utf8))
            .compressedData()
        // No revision to cache in the app's archive judgements.
        await server.restore(LampSyncSettingsStore.path, .init(data: archive, revision: nil))
        let outcome = try await pass.runIfMigrated(conversion: job)
        XCTAssertEqual(outcome, .notMigrated(archiveRevision: nil))
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.noteURL.path))
    }

    func testLocallyBlockedKindAddsNoListingOrRevisionLookupsOnSettledPasses() async throws {
        let (store, server, _) = try await agreed()
        try store.write { db in
            try db.execute(sql: "UPDATE quiz_modules SET age_groups_json = NULL WHERE id = 'review'")
        }
        await server.restore("Quizzes/readme.txt", .init(data: Data(), revision: nil))
        var job = conversion(store)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }

        // Sync itself lists the folder. Measure the same pass with conversion off.
        var baseline = job
        baseline.kinds = []
        try await migrated(baseline, server)
        let normal = await server.listings.filter { $0.hasPrefix("Quizzes") }
        XCTAssertFalse(normal.isEmpty)
        for _ in 0..<2 {
            await server.resetLog()
            lines.removeAll()
            try await migrated(job, server)
            let listings = await server.listings.filter { $0.hasPrefix("Quizzes") }
            let lookups = await server.revisionLookups.filter { $0.hasPrefix("Quizzes/") }
            XCTAssertEqual(listings, normal)
            XCTAssertEqual(lookups, [])
            XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: missingAgeGroups", moduleID: "review")])
            XCTAssertFalse(store.isClaimed(.quiz))
        }
    }

    func testRecordAppearingDuringListingBlocksRebuild() async throws {
        let (store, server, online) = try await agreed()
        let path = review
        let endpoint = source
        try await server.delete(path, condition: .unconditional)
        try store.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [endpoint, path])
        }
        await server.whileListing("Quizzes") {
            do {
                try store.write { db in
                    try SyncFileRecord(source: endpoint, path: path, lastRevision: "late", updatedAt: 1).insert(db)
                }
            } catch { XCTFail("\(error)") }
        }
        var job = conversion(store)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await job.synced(source: source, storage: online.storage, manifest: .init())
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: recordNotListed", moduleID: "review")])
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    func testAClaimedKindCostsAPassNothing() async throws {
        let (store, server, evidence) = try await agreed()
        var job = conversion(store)
        try await migrated(job, server)
        XCTAssertTrue(store.isClaimed(.quiz))

        job.readNote = { _ in XCTFail("Read the staging note after claim"); throw Stop() }
        job.fileDigest = { _ in XCTFail("Digested a claimed file"); throw Stop() }
        job.hook = { XCTFail("Unexpected step after claim: \($0)") }
        // A normal pass still lists the folder for sync. It must never start conversion.
        job.clock = { XCTFail("Started conversion after claim"); return .now }
        await server.resetLog()
        try await migrated(job, server)

        // Both entry points must also skip a kind that is already claimed.
        job.clock = { .now }
        await server.whileListing("Quizzes") { XCTFail("Listed a claimed folder for conversion") }
        let stale = ModuleRebuild.temporaryRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stale) }
        await job.synced(source: source, storage: evidence.storage, manifest: evidence.manifest)
        await job.run(nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stale.path))
        let quizzes = await server.fetches.filter { $0.hasPrefix("Quizzes/") }
        XCTAssertEqual(quizzes, [])
    }

    func testABlockedOrDamagedConversionStillSyncsPersonalData() async throws {
        let (store, server, _) = try await agreed()
        let job = conversion(store)
        let expected = try answers(job)

        func syncNote(_ verse: Int) async throws {
            let id = LampSyncLocalDeletion.notesCollectionID
            try store.saveNoteEntry(NoteEntry(
                id: NoteEntry.panelID(moduleId: id, verseId: verse), moduleId: id,
                verseId: verse, content: "New note at \(verse)"
            ))
            await server.resetLog()
            try await migrated(job, server)
            let writes = await server.writes
            XCTAssertTrue(writes.contains("Notes/notes.lamp"))
        }

        // A hand import already owns the edit gate when the pass starts.
        try store.conversionGate.beginEdit(.quiz)
        do {
            defer { store.conversionGate.endEdit(.quiz) }
            try await syncNote(1_001_004)
        }
        XCTAssertFalse(store.isClaimed(.quiz))

        // A directory at the note path makes the read fail even before decoding.
        try FileManager.default.createDirectory(at: job.noteURL, withIntermediateDirectories: true)
        try await syncNote(1_001_005)
        XCTAssertFalse(store.isClaimed(.quiz))

        // A corrupt cache is disposable. The pass can sync and convert.
        try FileManager.default.removeItem(at: job.noteURL)
        try Data("bad note".utf8).write(to: job.noteURL)
        try await syncNote(1_001_006)
        try await verify(job, server: server, expected: expected)
    }

    func testRebuildBlockersAreCountedAndKeepQuizzesOnOldStore() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                UPDATE quiz_modules SET age_groups_json = NULL WHERE id = 'practice';
                UPDATE quiz_questions SET question_index = 0 WHERE quiz_module_id = 'review';
                """)
        }
        var lines: [LibraryConversionPreflight.LogLine] = []
        var summaries: [String] = []
        LibraryConversionPreflight.atLaunch(modules: store.fileURL, settings: .default, availableBytes: { _ in .max },
                                            stdout: { summaries.append($0) }, log: { lines.append($0) })
        let summary = try XCTUnwrap(summaries.first { $0.hasPrefix("LIBRARY PREFLIGHT quiz count=") })
        XCTAssertTrue(summary.contains("missingAgeGroups=1"))
        XCTAssertTrue(summary.contains("duplicateQuestions=1"))
        XCTAssertFalse(summaries.contains { $0.contains("practice") || $0.contains("review") })
        XCTAssertTrue(lines.contains(.init(publicText: "LIBRARY PREFLIGHT quiz module missingAgeGroups", moduleID: "practice")))
        XCTAssertTrue(lines.contains(.init(publicText: "LIBRARY PREFLIGHT quiz module duplicateQuestions", moduleID: "review")))

        let stale = ModuleRebuild.temporaryRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data().write(to: stale.appendingPathComponent("module.sqlite-wal"))
        var job = conversion(store)
        job.hook = { XCTFail("Conversion passed a blocker: \($0)") }
        await job.run(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    func testRefusalAfterPreflightBlocksOnceAndLeavesKindUnclaimed() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store, budget: Budget())
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        job.hook = { step in
            if step == .preflight {
                try store.write {
                    try $0.execute(sql: "UPDATE quiz_modules SET age_groups_json = NULL WHERE id = 'review'")
                }
            }
        }
        await job.run(nil)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: notRebuildable age_groups_json retryAfter=0",
                                     moduleID: "review")])
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertNotNil(try oldQuiz(in: store, id: "practice"))
        job.hook = { XCTFail("Retried a blocked rebuild: \($0)") }
        await job.run(nil)
        XCTAssertEqual(lines.last, .init(publicText: "Library conversion quiz blocked: missingAgeGroups", moduleID: "review"))
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    func testPreflightBlockers() async throws {
        for reason in ["transition", "publication", "manifest", "work", "collision", "invalid", "path",
                       "pending", "lowSpace", "listed", "tombstone", "missingOnServer", "revision", "otherSource"] {
            let (store, server, online) = try await agreed()
            var job = conversion(store)
            var manifest = online.manifest
            func execute(_ sql: String, _ arguments: StatementArguments = []) throws {
                try store.write { try $0.execute(sql: sql, arguments: arguments) }
            }
            switch reason {
            case "transition":
                try execute("INSERT INTO sync_backend_transition VALUES (1, '{}')")
            case "publication":
                try store.markPendingModulePublication(moduleId: "notes", type: .notes)
            case "manifest":
                try store.recordSyncLocalDeletion(source: source, path: "Books/gone.lamp")
            case "work":
                let documents = LampWritingDocumentStore(rootURL: store.documentsURL.appendingPathComponent("WritingWorkspaces"))
                XCTAssertTrue(try documents.write(Data("draft".utf8), writingID: "morning", name: "outline.md", replacing: nil))
            case "collision":
                try execute("INSERT INTO plans (id, name, file_path) VALUES ('review', 'Plan', 'review.lamp')")
            case "path":
                // Normal quiz rows synthesize their own path. A stale modules
                // registration can disagree with that spelling.
                try execute("""
                    INSERT INTO modules (id, type, name, file_path, is_editable)
                    VALUES ('review', 'quiz', 'Old', 'Review.lamp', 0)
                    """)
            case "invalid":
                try execute("INSERT INTO quiz_modules (id, plan_id, name, age_groups_json) VALUES ('bad+id', 'start', 'Bad', '[]')")
            case "pending", "otherSource":
                let owner = reason == "pending" ? source : other
                try execute("UPDATE sync_file_records SET pending_revision = 'wait' WHERE path = ? AND source = ?", [review, owner])
                if owner == other { try store.recordSyncLocalDeletion(source: other, path: "Books/gone.lamp") }
            case "lowSpace":
                job.availableBytes = { _ in 0 }
            case "missingOnServer":
                try await server.delete(review, condition: .unconditional)
            case "listed", "tombstone":
                try execute("DELETE FROM sync_file_records WHERE source = ? AND path = ?", [source, review])
                if reason == "tombstone" {
                    try await server.delete(review, condition: .unconditional)
                    manifest = try manifest.removing(review, at: Int64.max - 1, revision: "old")
                }
            default:
                _ = await server.seed(review, Data())
            }
            if reason == "path" || reason == "collision" {
                let reports = try LibraryConversionPreflight.read(store, kind: .quiz, source: source, availableBytes: .max)
                XCTAssertEqual(reports.map(\.kind), [.quiz])
                XCTAssertTrue(reports.first?.blockers.contains(reason == "path" ? .pathMismatch : .idCollision) == true)
            }
            var passed = false
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            job.hook = { if $0 == .preflight { passed = true } }
            await job.synced(source: source, storage: online.storage, manifest: manifest)
            if reason == "pending" {
                let listings = await server.listings
                XCTAssertEqual(listings, [])
            }
            if reason == "revision" {
                XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: waitingForRevision", moduleID: "review")])
            }
            if reason == "tombstone" {
                XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: tombstoned", moduleID: "review")])
            }
            if reason == "missingOnServer" {
                XCTAssertFalse(LibraryConversionPreflight.Blocker.missingOnServer.settlesByPass)
                XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: missingOnServer", moduleID: "review")])
            }
            XCTAssertEqual(passed, reason == "otherSource", reason)
            XCTAssertEqual(store.isClaimed(.quiz), reason == "otherSource", reason)
            XCTAssertNotNil(try oldQuiz(in: store, id: "review"))
            let gets = await server.fetches.sorted()
            XCTAssertEqual(gets, reason == "otherSource" ? [practice, review] : [], reason)
        }
    }

    func testFlipRechecksRegistryAndSettlement() async throws {
        for sql in [
            "UPDATE quiz_modules SET name = 'Changed' WHERE id = 'practice'",
            "INSERT INTO quiz_modules (id, plan_id, name, age_groups_json) VALUES ('new', 'start', 'New', '[]')",
            "INSERT INTO sync_backend_transition VALUES (1, '{}')",
            "UPDATE sync_file_records SET last_revision = 'changed' WHERE path = 'Quizzes/practice.lamp'",
            "UPDATE sync_file_records SET pending_revision = 'new' WHERE path = 'Quizzes/practice.lamp'"
        ] {
            let (store, _, evidence) = try await agreed()
            var job = conversion(store)
            var reached = false
            job.hook = { step in
                if step == .beforeFlip {
                    reached = true
                    try store.write { try $0.execute(sql: sql) }
                }
            }
            await job.run(evidence)
            XCTAssertTrue(reached)
            XCTAssertFalse(store.isClaimed(.quiz), sql)
            XCTAssertNil(try store.syncFileRecord(source: other, path: review)?.uploadedDigest)
        }
    }

    func testIdentityAndCountMismatch() async throws {
        for identity in [true, false] {
            let (store, server, evidence) = try await agreed()
            if identity {
                let wrong = await server.file(practice)
                let revision = await server.seed(review, try XCTUnwrap(wrong).data)
                try store.write { db in
                    try db.execute(sql: "UPDATE sync_file_records SET last_revision = ? WHERE source = ? AND path = ?",
                                   arguments: [revision, source, review])
                }
            } else {
                try store.write { db in
                    try db.execute(sql: "DELETE FROM quiz_questions WHERE quiz_module_id = 'review'")
                }
            }
            var job = conversion(store)
            var steps: [Step] = []
            job.hook = { steps.append($0) }
            await job.run(evidence)
            XCTAssertTrue(steps.contains(.staged("practice")))
            XCTAssertEqual(steps.contains(.installed("review")), !identity)
            XCTAssertEqual(steps.contains(.pruned), !identity)
            XCTAssertFalse(steps.contains(.checked))
            XCTAssertFalse(store.isClaimed(.quiz))
        }
    }

    func testEmptyKindWithoutLibraryFilesClaimsAndEditsAreRefused() async throws {
        let store = try UserModulesFixture.empty(in: self)
        var job = conversion(store)
        try store.conversionGate.beginEdit(.quiz)
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        store.conversionGate.endEdit(.quiz)
        job.hook = { step in
            if step == .preflight {
                XCTAssertThrowsError(try store.deleteQuizModule(id: "review"))
                try store.conversionGate.beginEdit(.plan)
                store.conversionGate.endEdit(.plan)
            }
        }
        await job.run(nil)
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertTrue(try job.phone.installedModules().isEmpty)
        try store.deleteQuizModule(id: "review")
    }

    func testFailedFlipAllowsDeletingSomeOrAllStagedQuizzes() async throws {
        for removeAll in [false, true] {
            let store = try UserModulesFixture.settled(in: self)
            var job = conversion(store)
            var rolledBack = false
            job.hook = { step in
                if step == .beforeCommit { rolledBack = true; throw Stop() }
            }
            await job.run(nil)
            XCTAssertTrue(rolledBack)
            XCTAssertFalse(store.isClaimed(.quiz))
            try store.deleteQuizModule(id: "review")
            if removeAll { try store.deleteQuizModule(id: "practice") }
            var next = conversion(try ModuleDatabase(at: store.fileURL))
            next.logBlocker = { XCTFail("Unexpected blocker \($0)") }
            await next.run(nil)
            XCTAssertTrue(next.database.isClaimed(.quiz))
            XCTAssertEqual(try next.phone.installedModules().map { $0.module.id }, removeAll ? [] : ["practice"])
        }
    }

    func testPlanKillAfterStagingReusesCopyOnRetry() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store, kind: .plan)
        var staged = false
        job.hook = { step in
            if step == .staged("start") { staged = true; throw Stop() }
        }
        await job.run(nil)
        XCTAssertTrue(staged)
        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertFalse(reopened.isClaimed(.plan))
        var retry = conversion(reopened, kind: .plan)
        retry.hook = { if $0 == .installed("start") { XCTFail("Reinstalled the staged plan") } }
        await retry.run(nil)
        XCTAssertTrue(reopened.isClaimed(.plan))
        XCTAssertEqual(try reopened.plans.getPlanDay(planId: "start", day: 1)?.readings.first?.sv, 1_001_001)
    }

    func testPrunesOnlyUnchangedStagedPlans() async throws {
        for state in ["staged", "rolledBack", "unknown", "replaced", "reset"] {
            let store = try UserModulesFixture.settled(in: self)
            var job = conversion(store, kind: .plan)
            let stop: Step = state == "rolledBack" ? .beforeCommit : .staged("start")
            var reached = false
            job.hook = { step in
                if step == stop { reached = true; throw Stop() }
            }
            await job.run(nil)
            XCTAssertTrue(reached, state)
            XCTAssertFalse(store.isClaimed(.plan))
            if state == "unknown" {
                try FileManager.default.removeItem(at: job.noteURL)
            } else if state == "replaced" {
                try store.write { try $0.execute(sql: "UPDATE plans SET name = 'Replacement'") }
                try await ModuleRebuild.withDatabase(kind: .plan, moduleID: "start", from: store.fileURL) {
                    _ = try await job.phone.library.installReporting(compiledDatabaseAt: $0)
                }
            }
            let files = try await job.phone.library.installedModuleFiles()
            let archive = try XCTUnwrap(files.first?.fileURL)
            let before = try Data(contentsOf: archive)
            if state == "reset" {
                try store.forceResetDatabase()
            } else {
                try store.deletePlan(id: "start")
            }
            var retry = conversion(try ModuleDatabase(at: store.fileURL), kind: .plan)
            var lines: [LibraryConversionPreflight.LogLine] = []
            retry.logBlocker = { lines.append($0) }
            await retry.run(nil)
            let prune = state == "staged" || state == "rolledBack"
            XCTAssertEqual(retry.database.isClaimed(.plan), prune, state)
            if prune {
                XCTAssertTrue(lines.isEmpty, state)
                XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path), state)
                XCTAssertNil(retry.phone.library.installedDatabaseURL(moduleID: "start"), state)
            } else {
                XCTAssertEqual(lines, [.init(publicText: "Library conversion plan blocked: libraryOnly", moduleID: "start")], state)
                XCTAssertEqual(try Data(contentsOf: archive), before, state)
            }
        }
    }

    func testPlanSetAsideAndPartialRefillPreserveLibraryCopies() async throws {
        let url: URL
        let archives: [URL]
        let before: [Data]
        do {
            let store = try UserModulesFixture.settled(in: self)
            try store.write { db in
                try db.execute(sql: """
                    INSERT INTO plans (id, name, duration, file_path) VALUES ('alpha', 'Alpha', 1, 'alpha.lamp');
                    INSERT INTO plan_days SELECT 'alpha', day, readings_json FROM plan_days WHERE plan_id = 'start';
                    """)
            }
            var staging = conversion(store, kind: .plan)
            var staged = false
            staging.hook = { step in
                if step == .staged("start") { staged = true; throw Stop() }
            }
            await staging.run(nil)
            XCTAssertTrue(staged)
            XCTAssertFalse(store.isClaimed(.plan))
            let files = try await staging.phone.library.installedModuleFiles()
            XCTAssertEqual(files.map { $0.module.id }.sorted(), ["alpha", "start"])
            archives = files.map(\.fileURL)
            before = try archives.map { try Data(contentsOf: $0) }
            url = store.fileURL
        }
        // Damage the staged store itself, leaving its note and archives intact.
        try Data("not a database".utf8).write(to: url)
        let fresh = try ModuleDatabase(at: url)
        XCTAssertNotNil(fresh.setAsideFolder)
        var job = conversion(fresh, kind: .plan)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        for partial in [false, true] {
            if partial {
                try fresh.write { db in
                    try db.execute(sql: "INSERT INTO plans (id, name, duration) VALUES ('alpha', 'Refilled', 1)")
                }
            }
            lines.removeAll()
            await job.run(nil)
            XCTAssertFalse(fresh.isClaimed(.plan))
            XCTAssertEqual(lines.map(\.publicText), ["Library conversion plan blocked: libraryOnly"])
            if partial { XCTAssertEqual(lines.first?.moduleID, "start") }
            XCTAssertEqual(try archives.map { try Data(contentsOf: $0) }, before)
        }
    }

    func testVerifiedCacheHitRestoresStagingPermission() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        job.hook = { if $0 == .pruned { throw Stop() } }
        await job.run(nil)
        // A previous build cleared stagedIn at pruning, before the flip.
        func quizEntries() throws -> [[String: Any]] {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: job.noteURL))
            let note = try XCTUnwrap(json as? [String: Any])
            let entries = try XCTUnwrap(note["entries"] as? [String: [[String: Any]]])
            return try XCTUnwrap(entries["quiz"])
        }
        var entries = try quizEntries()
        XCTAssertEqual(entries.count, 2)
        for index in entries.indices { entries[index]["stagedIn"] = nil }
        try JSONSerialization.data(withJSONObject: ["entries": ["quiz": entries]]).write(to: job.noteURL)
        var steps: [Step] = []
        job.hook = { step in
            steps.append(step)
            if step == .beforeCommit { throw Stop() }
        }
        await job.run(nil)
        XCTAssertTrue(steps.contains(.beforeCommit))
        XCTAssertFalse(steps.contains(.installed("review")))
        try store.deleteQuizModule(id: "review")
        job.hook = { _ in }
        await job.run(nil)
        XCTAssertTrue(store.isClaimed(.quiz))
        let kept = try quizEntries()
        XCTAssertEqual(kept.count, 1)
        XCTAssertNil(kept.first?["stagedIn"])
    }

    func testResetAtSamePathBlocksPruningUnclaimedStagedFiles() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        job.hook = { if $0 == .staged("review") { throw Stop() } }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        let files = try await job.phone.library.installedModuleFiles()
        XCTAssertEqual(files.count, 2)
        let before = try files.map { try Data(contentsOf: $0.fileURL) }
        try store.forceResetDatabase()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO quiz_modules (id, plan_id, name, age_groups_json)
                VALUES ('practice', 'start', 'Refilled', '[]')
                """)
        }
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.hook = { _ in }
        job.logBlocker = { lines.append($0) }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: libraryOnly", moduleID: "review")])
        let server = LibraryServer()
        lines.removeAll()
        await job.synced(source: source, storage: LibraryServerStorage(server: server), manifest: .init())
        let listings = await server.listings
        XCTAssertEqual(listings, [])
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: libraryOnly", moduleID: "review")])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0.fileURL) }, before)
    }

    func testSetAsideAndPartialRefillPreserveLibraryCopies() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let original = conversion(store)
        await original.run(nil)
        XCTAssertTrue(store.isClaimed(.quiz))
        let files = try original.phone.installedModules()
        let before = try files.map { try Data(contentsOf: $0.fileURL) }
        XCTAssertEqual(files.count, 2)
        // A damaged fixture database beside the same library is set aside
        // by setupDatabase, exactly as on the next launch.
        let url = store.documentsURL.appendingPathComponent("damaged.db")
        try Data("not a database".utf8).write(to: url)
        let fresh = try ModuleDatabase(at: url)
        XCTAssertNotNil(fresh.setAsideFolder)
        var job = conversion(fresh)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        for partial in [false, true] {
            if partial {
                try fresh.write { db in
                    try db.execute(sql: """
                        INSERT INTO quiz_modules (id, plan_id, name, age_groups_json)
                        VALUES ('practice', 'start', 'Practice', '[]')
                        """)
                }
            }
            lines.removeAll()
            await job.run(nil)
            XCTAssertFalse(fresh.isClaimed(.quiz))
            XCTAssertEqual(lines.map(\.publicText), ["Library conversion quiz blocked: libraryOnly"])
            if partial { XCTAssertEqual(lines.first?.moduleID, "review") }
            XCTAssertEqual(try files.map { try Data(contentsOf: $0.fileURL) }, before)
        }
    }

    func testPrunesOnlyUnchangedStagedExtras() async throws {
        for state in ["staged", "unknown", "replaced"] {
            let store = try UserModulesFixture.settled(in: self)
            var job = conversion(store)
            job.hook = { if $0 == .staged("review") { throw Stop() } }
            await job.run(nil)
            XCTAssertFalse(store.isClaimed(.quiz))
            if state == "unknown" {
                try FileManager.default.removeItem(at: job.noteURL)
            } else if state == "replaced" {
                try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'New' WHERE id = 'review'") }
                try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "review", from: store.fileURL) {
                    _ = try await job.phone.library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try store.deleteQuizModule(id: "review")
            job.hook = { _ in }
            await job.run(nil)
            XCTAssertEqual(store.isClaimed(.quiz), state == "staged", state)
            let files = try await job.phone.library.installedModuleFiles()
            XCTAssertEqual(files.map { $0.module.id }.sorted(), state == "staged" ? ["practice"] : ["practice", "review"])
        }
    }

    func testLiveSyncOffResolvesMissingSettingsAndRereadsBackend() {
        var settings: SyncSettings?
        let off = LibraryConversion.liveSyncOff { settings }
        XCTAssertTrue(off())
        settings = SyncSettings(backend: .webdav)
        XCTAssertFalse(off())
        settings = SyncSettings(backend: .icloudDrive)
        XCTAssertFalse(off())
        settings = .default
        XCTAssertTrue(off())
    }

    @MainActor func testLaunchWaitsForMoveGate() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try UserModulesFixture.settled(in: self)
        let manager = ModuleSyncManager.forPass(in: store)
        let job = conversion(store)
        LibrarySyncPass.takeGate(manager)
        let launch = Task.immediate { await job.runAtLaunch(manager: manager) {} }
        XCTAssertFalse(store.isClaimed(.quiz))
        LibrarySyncPass.releaseGate(manager, schedule: {})
        await launch.value
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertFalse(manager.isSyncing)
    }

    @MainActor func testLaunchRechecksSyncAndSchedulesQueuedPass() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let manager = ModuleSyncManager.forPass(in: store)
        var job = conversion(store)
        var off = true
        job.isSyncOff = { off }
        job.hook = { step in
            if step == .beforeCommit { off = false }
        }
        let ended = LibrarySyncPass.passesEnded
        LibrarySyncPass.markPassSettled()
        LibrarySyncPass.passAgainAfterThisOne()
        var scheduled = 0
        await job.runAtLaunch(manager: manager) {
            XCTAssertFalse(manager.isSyncing)
            scheduled += 1
        }
        XCTAssertFalse(off)
        XCTAssertFalse(LibrarySyncPass.runningPassSettled)
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertNil(try store.syncFileRecord(source: other, path: review)?.uploadedDigest)
        XCTAssertEqual(scheduled, 1)
        XCTAssertEqual(LibrarySyncPass.passesEnded, ended + 1)
        off = true
        job.hook = { _ in }
        await job.runAtLaunch(manager: manager) { XCTFail("The queued pass already ran") }
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testLibraryCollision() async throws {
        let plan = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".lamp")
        defer { try? FileManager.default.removeItem(at: plan) }
        let store = try UserModulesFixture.settled(in: self) { result in
            if result.kind == .plan { try FileManager.default.copyItem(at: result.outputURL, to: plan) }
        }
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM plan_days;
                DELETE FROM plans;
                INSERT INTO quiz_modules (id, plan_id, name, age_groups_json) VALUES ('start', 'start', 'Quiz', '[]')
                """)
        }
        let job = conversion(store)
        _ = try await job.phone.library.installReporting(from: plan)
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        let files = try await job.phone.library.installedModuleFiles()
        XCTAssertEqual(files.map { $0.module.kind }, [.plan])
    }

    // Only one remote is active at a time. A timer may register after the
    // store advances time, and must be joined before the next one starts.
    private final class Budget: Sendable {
        let start = ContinuousClock.now
        private struct State {
            var elapsed = Duration.zero
            var timer: (ContinuousClock.Instant, AsyncStream<Void>.Continuation)?
            var deadlines: [ContinuousClock.Instant] = []
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var now: ContinuousClock.Instant { state.withLock { start + $0.elapsed } }
        var deadlines: [ContinuousClock.Instant] { state.withLock { $0.deadlines } }

        func sleep(until instant: ContinuousClock.Instant) async throws {
            let (ticks, timer) = AsyncStream<Void>.makeStream()
            let expired = state.withLock {
                XCTAssertNil($0.timer)
                $0.timer = (instant, timer)
                $0.deadlines.append(instant)
                return start + $0.elapsed >= instant
            }
            defer { state.withLock { $0.timer = nil } }
            if !expired { for await _ in ticks {} }
            try Task.checkCancellation()
        }

        func advance(_ seconds: Int) { advance(by: .seconds(seconds)) }

        func advance(by duration: Duration) {
            let timer = state.withLock { state -> AsyncStream<Void>.Continuation? in
                state.elapsed += duration
                guard let (deadline, timer) = state.timer, start + state.elapsed >= deadline else { return nil }
                return timer
            }
            timer?.finish()
        }
    }

    private func conversion(_ store: ModuleDatabase, budget: Budget, kind: ModuleType = .quiz) -> LibraryConversion {
        var job = conversion(store, kind: kind)
        job.clock = { budget.now }
        job.sleepUntil = { try await budget.sleep(until: $0) }
        return job
    }

    struct SlowStore: LampSyncRemoteStore {
        enum Call { case list, revision, read }
        let server: LibraryServer
        let delay: Call
        var omitRevisions = false
        var delayedFolder: String?
        let wait: @Sendable () async throws -> Void

        func list(directory: String) async throws -> [LampSyncRemoteEntry]? {
            if delay == .list { try await wait() }
            let entries = await server.list(directory)
            guard omitRevisions else { return entries }
            return entries.map {
                .init(path: $0.path, name: $0.name, isDirectory: $0.isDirectory,
                      revision: nil, modifiedAt: $0.modifiedAt, size: $0.size)
            }
        }

        func revision(path: String) async throws -> String? {
            if delay == .revision { try await wait() }
            try await server.answerRevision(path)
            return await server.visible(path)?.revision
        }

        func read(path: String) async throws -> LampSyncRemoteFile? {
            if delay == .read, path.hasPrefix(delayedFolder ?? "") { try await wait() }
            return await server.fetch(path)
        }

        func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
            XCTFail("Conversion wrote to the store")
            throw Stop()
        }
    }

    private func assertNoInstall(_ store: ModuleDatabase) async throws {
        XCTAssertFalse(store.isClaimed(.quiz))
        // The phone's published listing can still be empty after an install.
        let files = try await store.phone.conversionLibrary.installedModuleFiles()
        XCTAssertTrue(files.filter { $0.module.kind == .quiz }.isEmpty)
    }

    private func addThirdQuiz(_ store: ModuleDatabase, _ server: LibraryServer) async throws -> String {
        let third = try compileQuiz(in: store, id: "study", name: "Study")
        try UserModulesFixture.copy(third, into: store)
        let path = "Quizzes/study.lamp"
        let revision = await server.seed(path, try Data(contentsOf: third.outputURL))
        var records = try store.libraryRecords(source: source)
        records.sources[source, default: .init()].files[path] = .init(installedRevision: revision)
        try store.saveLibraryRecords(records, source: source)
        return path
    }

    func testThreeSlowModulesStageOnceAndClaimOnThirdPass() async throws {
        let (store, server, online) = try await agreed()
        let path = try await addThirdQuiz(store, server)
        let budget = Budget()
        let slow = SlowStore(server: server, delay: .read) { budget.advance(45) }
        let paths = [practice, review, path]
        for pass in 1...3 {
            let job = conversion(store, budget: budget)
            await job.synced(source: source, storage: slow, manifest: online.manifest)
            let fetches = await server.fetches
            XCTAssertEqual(fetches, Array(paths.prefix(pass)))
            let files = try await store.phone.conversionLibrary.installedModuleFiles()
            XCTAssertEqual(try files.map { try $0.syncPath() }.sorted(), Array(paths.prefix(pass)))
            XCTAssertEqual(store.isClaimed(.quiz), pass == 3)
        }
    }

    func testSlowDigestsStillStageOnePerRunWithoutRevisionLookups() async throws {
        let (store, server, _) = try await agreed()
        let third = try await addThirdQuiz(store, server)
        let paths = [practice, review, third]
        let budget = Budget()
        let folder = SlowStore(server: server, delay: .read, omitRevisions: true) {}
        for pass in 1...3 {
            var job = conversion(store, budget: budget)
            job.fileDigest = {
                budget.advance(30)
                return try LampSyncContentRevision.digest(forFileAt: $0)
            }
            var lines: [String] = []
            job.logProgress = { lines.append($0.publicText) }
            await job.synced(source: source, storage: folder, manifest: .init())
            let fetches = await server.fetches
            let revisions = await server.revisionLookups
            XCTAssertEqual(revisions, [])
            XCTAssertEqual(fetches, Array(paths.prefix(pass)))
            XCTAssertEqual(lines.filter { $0.contains(" prepared:") }, [
                "Library conversion quiz prepared: modules=3 staged=\(pass - 1) seconds=\(30 * (pass - 1))"
            ])
            XCTAssertEqual(store.isClaimed(.quiz), pass == 3)
        }
    }

    func testOverrunStopsBeforeSecondStartAndReportsProgress() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logProgress = { lines.append($0) }
        job.logDeferred = { XCTFail("Unexpected error: \($0)") }
        await server.whileFetching(practice) { budget.advance(25) }
        await job.run(online)
        XCTAssertFalse(store.isClaimed(.quiz))
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [practice])
        XCTAssertEqual(lines, [
            .init(publicText: "Library conversion quiz prepared: modules=2 staged=0 seconds=0"),
            .init(publicText: "Library conversion quiz ran over: seconds=25", moduleID: "practice"),
            .init(publicText: "Library conversion quiz continues: staged=1 of 2")
        ])
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
        let all = await server.fetches
        XCTAssertEqual(all, [practice, review])
    }

    func testLaterStartCountsReusableFileAfterGap() async throws {
        let (store, server, online) = try await agreed()
        let third = try await addThirdQuiz(store, server)
        let budget = Budget()
        var first = conversion(store, budget: budget)
        first.hook = { if $0 == .beforeFlip { throw Stop() } }
        await first.run(online)
        let files = try await store.phone.conversionLibrary.installedModuleFiles()
        XCTAssertEqual(files.count, 3)
        for file in files where file.module.id != "study" {
            try FileManager.default.removeItem(at: file.fileURL)
        }
        var job = conversion(store, budget: budget)
        var lines: [String] = []
        job.logProgress = { lines.append($0.publicText) }
        await server.whileFetching(practice) { budget.advance(20) }
        await job.run(online)
        XCTAssertEqual(lines.last, "Library conversion quiz continues: staged=2 of 3")
        XCTAssertFalse(store.isClaimed(.quiz))
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
        let all = await server.fetches
        XCTAssertEqual(all, [practice, review, third, practice, review])
    }

    func testEarlierKindBlockedInPlanningOrTailLeavesFirstStartForNextKind() async throws {
        for tail in [false, true] {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            var job = conversion(store, budget: budget)
            if tail {
                job.hook = { if $0 == .beforeFlip { throw Stop() } }
                await job.run(online)
                await server.resetLog()
            } else {
                await server.seed(review, Data())
            }
            var stopped = false
            job.hook = { step in
                if tail && step == .beforeFlip && !stopped {
                    stopped = true
                    budget.advance(30)
                    throw Stop()
                }
            }
            job.logBlocker = { line in
                XCTAssertEqual(line, .init(publicText: "Library conversion quiz blocked: waitingForRevision", moduleID: "review"))
                stopped = true
            }
            if !tail { await server.whileListing("Quizzes") { budget.advance(25) } }
            job.kinds = [.quiz, .plan]
            await job.run(online)
            XCTAssertTrue(stopped)
            XCTAssertFalse(store.isClaimed(.quiz))
            XCTAssertTrue(store.isClaimed(.plan))
            let fetches = await server.fetches
            XCTAssertEqual(fetches, ["Plans/start.lamp"])
        }
    }

    func testLaterKindSharesBudgetButStillPrepares() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.kinds = [.plan, .quiz]
        var lines: [String] = []
        job.logProgress = { lines.append($0.publicText) }
        await server.whileFetching("Plans/start.lamp") { budget.advance(25) }
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.plan))
        XCTAssertEqual(lines.last, "Library conversion quiz continues: staged=0 of 2")
        let fetches = await server.fetches
        XCTAssertEqual(fetches, ["Plans/start.lamp"])
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testLastModuleBlockerPrecedesEveryFingerprint() async throws {
        let (store, server, _) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        var hashes: [String] = []
        job.fingerprint = { kind, id, db in
            hashes.append(id)
            return try ConversionInventory.fingerprint(kind, id: id, in: db)
        }
        var blockers: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { blockers.append($0) }
        let folder = SlowStore(server: server, delay: .list, omitRevisions: true) {}
        let stale = try LampSyncLibraryManifest().adopting(review, revision: "other", at: 1)
        await job.synced(source: source, storage: folder, manifest: stale)
        XCTAssertEqual(hashes, [])
        XCTAssertEqual(blockers, [.init(publicText: "Library conversion quiz blocked: waitingForRevision", moduleID: "review")])
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [])
        await job.synced(source: source, storage: folder, manifest: .init())
        XCTAssertEqual(hashes, ["practice", "review"])
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testMissingOnReadIsBlockedUntilRetry() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        let path = practice
        let original = await server.file(path)
        let vanished = SlowStore(server: server, delay: .read) {
            budget.advance(2)
            try await server.delete(path, condition: .unconditional)
        }
        var blockers: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { blockers.append($0) }
        await job.synced(source: source, storage: vanished, manifest: online.manifest)
        XCTAssertEqual(blockers, [.init(publicText: "Library conversion quiz blocked: missingOnRead retryAfter=20",
                                        moduleID: "practice")])
        try await assertNoInstall(store)
        await server.restore(path, try XCTUnwrap(original))
        budget.advance(20)
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testUnknownListingRestsForTenTimesTheReadAtANewRevision() async throws {
        for seconds in [25, 59, 60] {
            let (store, server, _) = try await agreed()
            let original = await server.file(practice)
            await server.seed(practice, try XCTUnwrap(original).data)
            let budget = Budget()
            var job = conversion(store, budget: budget)
            let folder = SlowStore(server: server, delay: .read, omitRevisions: true) { budget.advance(seconds) }
            var blockers: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { blockers.append($0) }
            await job.synced(source: source, storage: folder, manifest: .init())
            XCTAssertEqual(blockers, [.init(publicText: "Library conversion quiz blocked: waitingForRevision retryAfter=\(seconds * 10)", moduleID: "practice")])
            let revisions = await server.revisionLookups
            let fetches = await server.fetches
            XCTAssertEqual(revisions, [])
            XCTAssertEqual(fetches, [practice])
            try await assertNoInstall(store)
            await server.restore(practice, try XCTUnwrap(original))
            await job.synced(source: source, storage: LibraryServerStorage(server: server), manifest: .init())
            XCTAssertFalse(store.isClaimed(.quiz))
            budget.advance(seconds * 10)
            await job.synced(source: source, storage: LibraryServerStorage(server: server), manifest: .init())
            XCTAssertTrue(store.isClaimed(.quiz))
        }
    }

    func testSlowListingHasItsOwnMinuteAndAllowsFirstStart() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.availableBytes = { _ in budget.advance(40); return .max }
        let folder = SlowStore(server: server, delay: .list) { budget.advance(25) }
        var lines: [String] = []
        job.logProgress = { lines.append($0.publicText) }
        await job.synced(source: source, storage: folder, manifest: online.manifest)
        XCTAssertEqual(budget.deadlines, [budget.start + .seconds(100), budget.start + .seconds(365)])
        XCTAssertEqual(lines, [
            "Library conversion quiz prepared: modules=2 staged=0 seconds=65",
            "Library conversion quiz continues: staged=1 of 2"
        ])
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [practice])
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    private func overrun(_ call: SlowStore.Call, ignoringCancellation: Bool = false) async throws {
        let (store, server, online) = try await agreed()
        let expected = try answers(conversion(store))
        let budget = Budget()
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let gate = store.conversionGate
        let slow = SlowStore(server: server, delay: call) {
            budget.advance(call == .read ? 300 : 60)
            do {
                // Watchdog only. The injected timer must cancel this wait.
                try await Task.sleep(for: .seconds(5))
                XCTFail("Remote call outlived its deadline")
            } catch is CancellationError {
                stopped.withLock { $0 = true }
                if !ignoringCancellation { throw CancellationError() }
                // Finish the real read despite cancellation, while the gate
                // still excludes edits. The group must wait for these bytes.
                XCTAssertThrowsError(try gate.beginEdit(.quiz))
            }
        }
        var job = conversion(store, budget: budget)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        job.logDeferred = { lines.append($0) }
        // Preparation before the call must not shorten either bound.
        job.availableBytes = { _ in budget.advance(7); return .max }
        job.finalMode = true
        let pause = await job.run(.init(source: source, storage: slow, manifest: .init()))
        XCTAssertEqual(pause?.reason, "timeout")
        XCTAssertTrue(stopped.withLock { $0 })
        let fetches = await server.fetches
        XCTAssertEqual(fetches, ignoringCancellation ? [practice] : [])
        try await assertNoInstall(store)
        try gate.beginEdit(.quiz)
        gate.endEdit(.quiz)
        guard call == .read else {
            XCTAssertEqual(budget.deadlines.last, budget.start + .seconds(67))
            XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: listTimedOut seconds=60 retryAfter=60")])
            try await assertResting(store, server, online, budget, seconds: 60)
            return
        }
        XCTAssertEqual(budget.deadlines.last, budget.start + .seconds(307))
        XCTAssertEqual(lines, [.init(
            publicText: "Library conversion quiz blocked: fetchTimedOut seconds=300 retryAfter=300", moduleID: "practice"
        )])
        guard !ignoringCancellation else { return }

        // Reopening the very same store gets a new gate. Stop this retry
        // before installation so the original gate can test its own expiry.
        let reopened = try ModuleDatabase(at: store.fileURL)
        let retried = OSAllocatedUnfairLock(initialState: false)
        let probe = SlowStore(server: server, delay: .read) {
            retried.withLock { $0 = true }
            throw Stop()
        }
        await conversion(reopened, budget: budget).synced(source: source, storage: probe, manifest: online.manifest)
        XCTAssertTrue(retried.withLock { $0 })
        budget.advance(299)
        let next = conversion(store, budget: budget)
        try await migrated(next, server)
        let early = await server.fetches.filter { $0.hasPrefix("Quizzes/") }
        XCTAssertEqual(early, [])
        try await assertNoInstall(store)
        budget.advance(1)
        try await migrated(next, server)
        let all = await server.fetches.filter { $0.hasPrefix("Quizzes/") }
        XCTAssertEqual(all, [practice, review])
        try await verify(next, server: server, expected: expected)
    }

    func testReadBackstopAndCooldown() async throws {
        try await overrun(.read)
    }

    func testFinalConsecutiveFailuresDoubleThroughAnHour() async throws {
        enum FailurePoint: CaseIterable { case listing, quick, timeout, device }
        for point in FailurePoint.allCases {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            var job = conversion(store, budget: budget)
            job.finalMode = true
            let slow = SlowStore(server: server, delay: point == .listing ? .list : .read) {
                switch point {
                case .listing: budget.advance(30); throw URLError(.timedOut)
                case .quick: budget.advance(2); throw URLError(.notConnectedToInternet)
                case .timeout: budget.advance(45); throw URLError(.timedOut)
                case .device: break
                }
            }
            if point == .device {
                job.hook = { if case .beforeInstall = $0 { throw CocoaError(.fileWriteOutOfSpace) } }
            }
            let remote = LibraryConversion.Server(source: source, storage: slow, manifest: online.manifest)
            let rests: [Int]
            switch point {
            case .listing: rests = [60, 120, 240, 480, 960, 1920, 3600, 3600]
            case .quick: rests = [20, 40, 80, 160, 320, 640, 1280, 2560, 3600, 3600]
            case .timeout, .device: rests = [300, 600, 1200, 2400, 3600, 3600]
            }
            for rest in rests {
                var failures: [String] = []
                job.logDeferred = { failures.append($0.publicText) }
                let pause = await job.run(remote)
                XCTAssertNotNil(pause)
                XCTAssertTrue(failures.last?.hasSuffix(" retryAfter=\(rest)") == true, "\(point) \(failures)")
                budget.advance(rest - 1)
                let resting = await job.run(remote)
                XCTAssertEqual(resting, pause)
                XCTAssertEqual(failures.count, 1)
                budget.advance(1)
            }
        }
    }

    func testInterruptedConnectionsRestOnlyFromTheSecondLoss() async throws {
        for call in [SlowStore.Call.list, .revision, .read] {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            var job = conversion(store, budget: budget)
            job.finalMode = true
            let gate = store.conversionGate
            let interrupted = SlowStore(server: server, delay: call, omitRevisions: call == .revision) {
                gate.setBackground(true)
                budget.advance(2)
                gate.setBackground(false)
                throw URLError(.networkConnectionLost)
            }
            let remote = LibraryConversion.Server(source: source, storage: interrupted, manifest: .init())
            var errors: [String] = []
            job.logDeferred = { errors.append($0.publicText) }
            let first = await job.run(remote)
            XCTAssertNil(first)
            let second = await job.run(remote)
            XCTAssertEqual(second, .failed)
            XCTAssertEqual(errors.count, 2)
            XCTAssertTrue(errors.last?.hasSuffix(" retryAfter=60") == true)
            budget.advance(59)
            await job.run(remote)
            XCTAssertEqual(errors.count, 2)
            budget.advance(1)
            let failed = SlowStore(server: server, delay: call, omitRevisions: call == .revision) {
                budget.advance(2)
                throw URLError(.networkConnectionLost)
            }
            await job.run(.init(source: source, storage: failed, manifest: .init()))
            let rest = call == .revision ? 60 : 20
            XCTAssertTrue(errors.last?.hasSuffix(" retryAfter=\(rest)") == true)
            budget.advance(rest)
            await job.run(remote)
            await job.run(online)
            XCTAssertTrue(store.isClaimed(.quiz))
        }
    }

    func testConsecutiveEditCollisionsAllowTheFlipAfterSixtySecondsEach() async throws {
        for kind in [ModuleType.quiz, .highlights] {
            let store = try UserModulesFixture.settled(in: self)
            let budget = Budget()
            var job = conversion(store, budget: budget, kind: kind)
            job.finalMode = true
            var flips = 0
            job.hook = { step in
                guard step == .beforeFlip else { return }
                flips += 1
                guard flips <= 2 else { return }
                budget.advance(7)
                if kind == .quiz { throw LibraryConversion.Failure.changed }
                throw LibraryConversion.ClaimChange.userData
            }
            for attempt in 1...2 {
                await job.run(nil)
                budget.advance(59)
                await job.run(nil)
                XCTAssertEqual(flips, attempt)
                XCTAssertFalse(store.isClaimed(kind))
                budget.advance(1)
            }
            await job.run(nil)
            XCTAssertTrue(store.isClaimed(kind))
        }
    }

    func testRepeatedRawExportPreservesTimeoutCountForNextDownload() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.finalMode = true
        job.hook = { step in
            if step == .beforeInstall("practice") {
                throw ModuleRebuild.Failure.notRebuildable(.quiz, "practice", "age_groups_json")
            }
        }
        let slow = SlowStore(server: server, delay: .read, delayedFolder: review) {
            budget.advance(45)
            throw URLError(.timedOut)
        }
        for seconds in [300, 600] {
            var errors: [String] = []
            job.logDeferred = { errors.append($0.publicText) }
            let pause = await job.run(.init(source: source, storage: slow, manifest: online.manifest))
            XCTAssertEqual(pause, .timeout)
            XCTAssertEqual(try savedItems(store, .quiz).count, 1)
            XCTAssertTrue(errors.last?.hasSuffix(" retryAfter=\(seconds)") == true)
            budget.advance(seconds)
        }
    }

    func testBackgroundSkipsDownloadAndInterruptedTimeoutDoesNotGrowRest() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.finalMode = true
        let gate = store.conversionGate
        gate.setBackground(true)
        await job.run(online)
        let reads = await server.fetches
        XCTAssertTrue(reads.isEmpty)
        gate.setBackground(false)
        let cancelled = SlowStore(server: server, delay: .read) {
            budget.advance(2)
            throw URLError(.cancelled)
        }
        await job.run(.init(source: source, storage: cancelled, manifest: online.manifest))
        let interrupted = SlowStore(server: server, delay: .read) {
            gate.setBackground(true)
            budget.advance(301)
            gate.setBackground(false)
        }
        await job.run(.init(source: source, storage: interrupted, manifest: online.manifest))
        let timeout = SlowStore(server: server, delay: .read) {
            budget.advance(45)
            throw URLError(.timedOut)
        }
        // An interruption before the next fetch doesn't excuse its timeout.
        job.hook = { step in
            if step == .preflight {
                gate.setBackground(true)
                gate.setBackground(false)
            }
        }
        var errors: [String] = []
        job.logDeferred = { errors.append($0.publicText) }
        await job.run(.init(source: source, storage: timeout, manifest: online.manifest))
        XCTAssertTrue(errors.last?.hasSuffix(" retryAfter=300") == true, "\(errors)")
    }

    func testListDeadline() async throws {
        try await overrun(.list)
    }

    func testGateWaitsForReadIgnoringCancellation() async throws {
        try await overrun(.read, ignoringCancellation: true)
    }

    private func assertResting(
        _ store: ModuleDatabase, _ server: LibraryServer, _ online: LibraryConversion.Server, _ budget: Budget,
        seconds: Int = 3600
    ) async throws {
        await server.resetLog()
        var next = conversion(store, budget: budget)
        var lines: [LibraryConversionPreflight.LogLine] = []
        next.logProgress = { lines.append($0) }
        next.logDeferred = { XCTFail("Unexpected error: \($0)") }
        budget.advance(17)
        await next.run(online)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz resting: seconds=\(seconds - 17)")])
        let listings = await server.listings
        let revisions = await server.revisionLookups
        let fetches = await server.fetches
        XCTAssertEqual(listings, [])
        XCTAssertEqual(revisions, [])
        XCTAssertEqual(fetches, [])
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    func testReadFailureMeasuresAttemptAndRoutesDeferredToError() async throws {
        for (duration, error, rest) in [
            (Duration.milliseconds(200), URLError(.notConnectedToInternet), 2),
            (.seconds(59), URLError(.timedOut), 590),
            (.seconds(300), URLError(.timedOut), 3000)
        ] {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            var job = conversion(store, budget: budget)
            job.hook = { if $0 == .preflight { budget.advance(65) } }
            // Let the store's own timeout win at the read ceiling.
            job.sleepUntil = { try await budget.sleep(until: $0 + .seconds(1)) }
            var errors: [LibraryConversionPreflight.LogLine] = []
            var logs: [String] = []
            job.logDeferred = { errors.append($0) }
            job.logProgress = { logs.append($0.publicText) }
            let failed = SlowStore(server: server, delay: .read) {
                budget.advance(by: duration)
                throw error
            }
            await job.synced(source: source, storage: failed, manifest: online.manifest)
            try await assertNoInstall(store)
            XCTAssertEqual(errors, [
                .init(publicText: "Library conversion quiz deferred: \(PhoneLibrary.errorCase(error)) retryAfter=\(rest)",
                      moduleID: "practice")
            ])
            XCTAssertEqual(logs, ["Library conversion quiz prepared: modules=2 staged=0 seconds=65 retryAfter=\(rest)"])
            let next = conversion(store, budget: budget)
            budget.advance(rest - 1)
            await next.run(online)
            XCTAssertFalse(store.isClaimed(.quiz))
            budget.advance(1)
            await next.run(online)
            XCTAssertTrue(store.isClaimed(.quiz))
        }
    }

    func testFailedStartLeavesFirstStartForPlanInTheSameRun() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.kinds = [.quiz, .plan]
        let failed = SlowStore(server: server, delay: .read, delayedFolder: "Quizzes/") {
            budget.advance(30)
            throw LampSyncDirectoryStore.StoreError.unreadable("quiz")
        }
        for rest in [300, 600, 1200, 2400, 3600] {
            var errors: [LibraryConversionPreflight.LogLine] = []
            job.logDeferred = { errors.append($0) }
            await job.synced(source: source, storage: failed, manifest: online.manifest)
            XCTAssertTrue(store.isClaimed(.plan))
            XCTAssertFalse(store.isClaimed(.quiz))
            XCTAssertEqual(errors.map(\.moduleID), ["practice"])
            XCTAssertTrue(errors.first?.publicText.hasSuffix(" retryAfter=\(rest)") == true)
            try await assertResting(store, server, online, budget, seconds: rest)
            budget.advance(rest - 17)
        }
    }

    func testStagingQuizUsesTheFreeStartAndPlanStartsNextRun() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.kinds = [.quiz, .plan]
        await server.whileFetching(review) { budget.advance(25) }
        var lines: [String] = []
        job.logProgress = { lines.append($0.publicText) }
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertFalse(store.isClaimed(.plan))
        XCTAssertEqual(lines.last, "Library conversion plan continues: staged=0 of 1")
        let files = try await store.phone.conversionLibrary.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.kind == .plan })
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.plan))
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [practice, review, "Plans/start.lamp"])
    }

    func testOnlyThreeSlowQuizSuccessesCanMakePlanWait() async throws {
        let (store, server, online) = try await agreed()
        let third = try await addThirdQuiz(store, server)
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.kinds = [.quiz, .plan]
        for path in [practice, review, third] {
            await server.whileFetching(path) { budget.advance(25) }
        }
        for pass in 1...4 {
            var lines: [String] = []
            job.logProgress = { lines.append($0.publicText) }
            await job.run(online)
            let fetches = await server.fetches
            XCTAssertEqual(fetches, Array([practice, review, third, "Plans/start.lamp"].prefix(pass)))
            let files = try await store.phone.conversionLibrary.installedModuleFiles()
            XCTAssertEqual(files.filter { $0.module.kind == .plan }.count, pass == 4 ? 1 : 0)
            XCTAssertEqual(lines.contains("Library conversion plan continues: staged=0 of 1"), pass < 4)
            XCTAssertEqual(store.isClaimed(.quiz), pass >= 3)
            XCTAssertEqual(store.isClaimed(.plan), pass == 4)
        }
    }

    func testSixKindsFailingAt59SecondsAllTryAndBackOffIndependently() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.kinds = LibraryConversionPreflight.kinds
        XCTAssertEqual(job.kinds.count, 6)
        // Translation's real fingerprint lands separately. Every read fails
        // here, before any kind can use its fingerprint to install or flip.
        job.fingerprint = { _, id, _ in id }
        let failed = SlowStore(server: server, delay: .read) {
            budget.advance(59)
            throw URLError(.timedOut)
        }
        var lines: [String] = []
        job.logProgress = { lines.append($0.publicText) }
        job.logDeferred = { lines.append($0.publicText) }
        for rest in [590, 1180, 2360, 3600, 3600] {
            lines.removeAll()
            let start = budget.now
            await job.synced(source: source, storage: failed, manifest: online.manifest)
            XCTAssertEqual(start.duration(to: budget.now), .seconds(6 * 59))
            XCTAssertFalse(lines.contains { $0.contains("continues") })
            XCTAssertEqual(lines.filter { $0.contains(" deferred:") }, job.kinds.map {
                "Library conversion \($0.rawValue) deferred: \(PhoneLibrary.errorCase(URLError(.timedOut))) retryAfter=\(rest)"
            })
            // Retry each kind exactly 'rest' seconds after its own failure.
            // One second earlier even the first kind must still be resting.
            budget.advance(rest - 5 * 59 - 1)
            lines.removeAll()
            await job.run(online)
            XCTAssertEqual(lines.filter { $0.contains(" resting:") }.count, 6)
            budget.advance(1)
        }
    }

    func testStageResetsFailureCountAndEndpointHasItsOwnCount() async throws {
        let (store, server, online) = try await agreed()
        var records = try store.libraryRecords(source: source)
        records.sources[other] = records.sources[source]
        try store.saveLibraryRecords(records, source: other)
        let budget = Budget()
        var job = conversion(store, budget: budget)
        var errors: [String] = []
        job.logDeferred = { errors.append($0.publicText) }
        let failed = SlowStore(server: server, delay: .read) {
            budget.advance(1)
            throw Stop()
        }
        for endpoint in [source, other] {
            await job.synced(source: endpoint, storage: failed, manifest: online.manifest)
        }
        XCTAssertEqual(errors.count, 2)
        XCTAssertTrue(errors.allSatisfy { $0.hasSuffix(" retryAfter=10") })
        budget.advance(10)
        await job.synced(source: source, storage: failed, manifest: online.manifest)
        XCTAssertTrue(errors.last?.hasSuffix(" retryAfter=20") == true)
        budget.advance(20)
        await server.whileFetching(practice) { budget.advance(25) }
        await job.run(online)
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [practice])
        await job.synced(source: source, storage: failed, manifest: online.manifest)
        XCTAssertEqual(errors.count, 4)
        XCTAssertTrue(errors.last?.hasSuffix(" retryAfter=10") == true)
    }

    func testListingAndStartFailuresDoubleIndependently() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        var errors: [String] = []
        job.logDeferred = { errors.append($0.publicText) }
        let calls: [(SlowStore.Call, Int)] = [(.list, 10), (.read, 10), (.list, 10), (.read, 20)]
        for (call, rest) in calls {
            let failed = SlowStore(server: server, delay: call) {
                budget.advance(1)
                throw Stop()
            }
            errors.removeAll()
            await job.synced(source: source, storage: failed, manifest: online.manifest)
            XCTAssertEqual(errors, ["Library conversion quiz deferred: \(PhoneLibrary.errorCase(Stop())) retryAfter=\(rest)"])
            budget.advance(rest)
        }
    }

    func testFailedListingOmitsUnverifiedStageCount() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        await server.whileFetching(practice) { budget.advance(25) }
        await job.run(online)
        var lines: [String] = []
        job.logProgress = { lines.append($0.publicText) }
        let failed = SlowStore(server: server, delay: .list) { throw Stop() }
        await job.synced(source: source, storage: failed, manifest: online.manifest)
        XCTAssertEqual(lines, ["Library conversion quiz prepared: modules=2 seconds=0 retryAfter=0"])
        await job.run(online)
        XCTAssertTrue(lines.contains("Library conversion quiz prepared: modules=2 staged=1 seconds=0"))
        let reads = await server.fetches
        XCTAssertEqual(reads, [practice, review])
    }

    func testLateListingErrorAndCancellationKeepTheirOwnMeaning() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.availableBytes = { _ in budget.advance(20); return .max }
        // The store finishes late before the timer child gets to run.
        job.sleepUntil = { try await budget.sleep(until: $0 + .seconds(2)) }
        var errors: [String] = []
        job.logDeferred = { errors.append($0.publicText) }
        job.logBlocker = { XCTFail("Unexpected timeout: \($0)") }
        let cancelled = SlowStore(server: server, delay: .list) {
            budget.advance(61)
            throw URLError(.cancelled)
        }
        await job.synced(source: source, storage: cancelled, manifest: online.manifest)
        XCTAssertEqual(errors, ["Library conversion quiz deferred: \(PhoneLibrary.errorCase(CancellationError()))"])
        let failed = SlowStore(server: server, delay: .list) {
            budget.advance(61)
            throw SyncError.authenticationFailed
        }
        for rest in [610, 1220] {
            errors.removeAll()
            await job.synced(source: source, storage: failed, manifest: online.manifest)
            let reason = PhoneLibrary.errorCase(SyncError.authenticationFailed)
            XCTAssertEqual(errors, ["Library conversion quiz deferred: \(reason) retryAfter=\(rest)"])
            try await assertResting(store, server, online, budget, seconds: rest)
            budget.advance(rest - 17)
        }
    }

    func testCancellationDuringLateListingNeitherRestsNorCounts() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.sleepUntil = { try await budget.sleep(until: $0 + .seconds(2)) }
        var errors: [String] = []
        job.logDeferred = { errors.append($0.publicText) }
        let listing = expectation(description: "listing after a minute")
        let slow = SlowStore(server: server, delay: .list) {
            budget.advance(61)
            listing.fulfill()
            try await Task.sleep(for: .seconds(5))
            XCTFail("Listing ignored cancellation")
        }
        let task = Task { await job.synced(source: online.source, storage: slow, manifest: online.manifest) }
        await fulfillment(of: [listing], timeout: 5)
        task.cancel()
        await task.value
        XCTAssertEqual(errors, ["Library conversion quiz deferred: \(PhoneLibrary.errorCase(CancellationError()))"])
        let failed = SlowStore(server: server, delay: .read) {
            budget.advance(1)
            throw Stop()
        }
        await job.synced(source: source, storage: failed, manifest: online.manifest)
        XCTAssertEqual(errors.last, "Library conversion quiz deferred: \(PhoneLibrary.errorCase(Stop())) retryAfter=10")
    }

    func testDamagedArchiveUsesReadDurationWithoutADevicePenalty() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        let original = await server.file(practice)
        await server.restore(practice, .init(data: Data([0xff]), revision: original?.revision))
        await server.whileFetching(practice) { budget.advance(2) }
        var errors: [String] = []
        job.logDeferred = { errors.append($0.publicText) }
        await job.run(online)
        XCTAssertTrue(errors.first?.hasSuffix(" retryAfter=20") == true)
        await server.restore(practice, try XCTUnwrap(original))
        budget.advance(20)
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testBadDatabaseAndMediaAreRefusedAtTheDownloadedRevision() async throws {
        let cases = [
            ("not SQLite", "invalidDatabase"),
            ("DROP TABLE book_modules", "invalidDatabase"),
            ("CREATE TABLE module_media (path TEXT)", "invalidMedia")
        ]
        for (damage, reason) in cases {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            let path = "Books/guide.lamp"
            let remote = await server.file(path)
            let original = try XCTUnwrap(remote)
            let db = store.documentsURL.appendingPathComponent("bad.sqlite")
            if damage == "not SQLite" {
                try Data(repeating: 0xff, count: 4096).write(to: db)
            } else {
                try LampZlib.decompress(original.data, to: db)
                let queue = try DatabaseQueue(path: db.path)
                try await queue.write { try $0.execute(sql: damage) }
                try queue.close()
            }
            let archive = store.documentsURL.appendingPathComponent("bad.lamp")
            try LampZlib.compress(fileAt: db, to: archive)
            let bytes = try Data(contentsOf: archive)
            await server.restore(path, .init(data: bytes, revision: original.revision))
            await server.whileFetching(path) { budget.advance(2) }
            var job = conversion(store, budget: budget, kind: .book)
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            await job.run(online)
            budget.advance(20)
            await job.run(online)
            let message = "Library conversion book blocked: \(reason)"
            XCTAssertEqual(lines, [
                .init(publicText: message + " retryAfter=20", moduleID: "guide"),
                .init(publicText: message, moduleID: "guide")
            ], damage)
            let reads = await server.fetches
            XCTAssertEqual(reads, [path], damage)
            XCTAssertFalse(store.isClaimed(.book), damage)
        }
    }

    func testOldRefusalChecksRereadOnlyTheRefusedModuleOnce() async throws {
        let (store, server, online) = try await agreed()
        let job = conversion(store, budget: Budget())
        let original = await server.file(review)
        let wrong = await server.file(practice)
        await server.restore(review, .init(data: try XCTUnwrap(wrong).data, revision: original?.revision))
        await job.run(online)
        var expected = [practice, review]
        for version in [nil, -1] as [Int?] {
            let data = try Data(contentsOf: job.noteURL)
            var note = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var refused = try XCTUnwrap(note["refused"] as? [String: [[String: Any]]])
            var entry = try XCTUnwrap(refused["quiz"]?.first)
            XCTAssertNotNil(entry["checkVersion"] as? Int)
            entry["checkVersion"] = version
            refused["quiz"] = [entry]
            note["refused"] = refused
            try JSONSerialization.data(withJSONObject: note).write(to: job.noteURL)
            await job.run(online)
            await job.run(online)
            expected.append(review)
            let reads = await server.fetches
            XCTAssertEqual(reads, expected)
            XCTAssertFalse(store.isClaimed(.quiz))
        }
    }

    func testRefusalRestoredDuringListingPrecedesRevisionMismatch() async throws {
        let (store, server, online) = try await agreed()
        let path = review, endpoint = source
        let original = await server.file(path)
        let wrong = await server.file(practice)
        let revision = try XCTUnwrap(original?.revision)
        await server.restore(path, .init(data: try XCTUnwrap(wrong).data, revision: revision))
        let budget = Budget()
        var job = conversion(store, budget: budget)
        await job.run(online)
        budget.advance(3601)
        let replacement = await server.seed(path, try XCTUnwrap(original).data)
        @Sendable func setRevision(_ value: String) throws {
            try store.write { db in
                try db.execute(sql: "UPDATE sync_file_records SET last_revision = ? WHERE source = ? AND path = ?",
                               arguments: [value, endpoint, path])
            }
        }
        try setRevision(replacement)
        await server.whileListing("Quizzes") {
            do { try setRevision(revision) } catch { XCTFail("\(error)") }
        }
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await job.run(online)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: identity", moduleID: "review")])
    }

    func testRefusedAtThisRevisionNamesTheModuleUntilTheRecordChanges() async throws {
        for reason in ["editableBook", "identity", "ownership"] {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            let path = "Books/guide.lamp"
            let remote = await server.file(path)
            let original = try XCTUnwrap(remote)
            let refused: Data
            if reason == "identity" {
                let wrong = await server.file(practice)
                refused = try XCTUnwrap(wrong).data
            } else {
                let db = store.documentsURL.appendingPathComponent("refused.sqlite")
                try LampZlib.decompress(original.data, to: db)
                let queue = try DatabaseQueue(path: db.path)
                try await queue.write {
                    try $0.execute(sql: reason == "editableBook"
                        ? "UPDATE book_modules SET is_editable = 1"
                        : "UPDATE module_format SET module_id = 'foreign'")
                }
                try queue.close()
                let archive = store.documentsURL.appendingPathComponent("refused.lamp")
                try LampZlib.compress(fileAt: db, to: archive)
                refused = try Data(contentsOf: archive)
            }
            await server.restore(path, .init(data: refused, revision: original.revision))
            await server.whileFetching(path) { budget.advance(1) }
            var job = conversion(store, budget: budget, kind: .book)
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            let message = "Library conversion book blocked: \(reason)"
            for pass in 0...2 {
                lines.removeAll()
                if pass == 2 { budget.advance(3601) }
                await job.run(online)
                let fetches = await server.fetches
                XCTAssertEqual(fetches, [path])
                XCTAssertFalse(store.isClaimed(.book))
                XCTAssertEqual(lines, [.init(publicText: message + (pass == 0 ? " retryAfter=10" : ""), moduleID: "guide")])
            }

            // Losing the note costs one read. No refusal is a claim.
            try FileManager.default.removeItem(at: job.noteURL)
            await server.whileFetching(path) { budget.advance(1) }
            await job.run(online)
            await job.run(online)
            let afterLoss = await server.fetches
            XCTAssertEqual(afterLoss, [path, path])
            XCTAssertFalse(store.isClaimed(.book))

            let revision = await server.seed(path, original.data)
            var records = try store.libraryRecords(source: source)
            records.sources[source, default: .init()].files[path] = .init(installedRevision: revision)
            try store.saveLibraryRecords(records, source: source)
            // The second failure doubled the rest. A newer record stops
            // matching the refusal but cannot bypass the endpoint's rest.
            budget.advance(19)
            lines.removeAll()
            var progress: [String] = []
            job.logProgress = { progress.append($0.publicText) }
            await job.run(online)
            XCTAssertTrue(progress.contains("Library conversion book resting: seconds=1"))
            XCTAssertTrue(lines.isEmpty)
            let duringRest = await server.fetches
            XCTAssertEqual(duringRest, [path, path])
            XCTAssertFalse(store.isClaimed(.book))
            budget.advance(1)
            await job.run(online)
            let all = await server.fetches
            XCTAssertEqual(all, [path, path, path])
            XCTAssertTrue(store.isClaimed(.book))
        }
    }

    func testRefusalIsSpecificToTheEndpoint() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        let original = await server.file(practice)
        let wrong = await server.file(review)
        await server.restore(practice, .init(data: try XCTUnwrap(wrong).data, revision: original?.revision))
        let job = conversion(store, budget: budget)
        await job.run(online)
        try await assertNoInstall(store)
        await server.restore(practice, try XCTUnwrap(original))
        var records = try store.libraryRecords(source: source)
        records.sources[other] = records.sources[source]
        try store.saveLibraryRecords(records, source: other)
        await job.synced(source: other, storage: online.storage, manifest: online.manifest)
        XCTAssertTrue(store.isClaimed(.quiz))
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [practice, practice, review])
    }

    func testUnreadableStageIsTheOnlyModuleRestagedFromAnOldNote() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.hook = { if $0 == .beforeFlip { throw Stop() } }
        await job.run(online)
        let files = try await store.phone.conversionLibrary.installedModuleFiles()
        let damaged = try XCTUnwrap(files.first { $0.module.id == "practice" })
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: job.noteURL))
        let note = try XCTUnwrap(json as? [String: Any])
        let entries = try XCTUnwrap(note["entries"])
        try JSONSerialization.data(withJSONObject: ["entries": entries]).write(to: job.noteURL)
        await server.resetLog()
        var installed: [String] = []
        job.hook = { if case .installed(let id) = $0 { installed.append(id) } }
        var reads = 0
        job.fileDigest = { url in
            if url == damaged.fileURL {
                reads += 1
                if reads == 1 { throw CocoaError(.fileReadNoPermission) }
            }
            return try LampSyncContentRevision.digest(forFileAt: url)
        }
        await job.run(online)
        let fetches = await server.fetches
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(fetches, [practice])
        XCTAssertEqual(installed, ["practice"])
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testCancelledStageDigestDoesNotRestageOrRest() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.hook = { if $0 == .beforeFlip { throw Stop() } }
        await job.run(online)
        await server.resetLog()
        job.hook = { _ in }
        job.fileDigest = { _ in
            budget.advance(30)
            throw CancellationError()
        }
        await job.run(online)
        XCTAssertFalse(store.isClaimed(.quiz))
        await conversion(store, budget: budget).run(online)
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [])
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testDeviceFailuresAfterAcceptanceRestAnHour() async throws {
        for point in ["space", "pictures", "install", "note", "refusalNote"] {
            let (store, server, online) = try await agreed()
            let budget = Budget()
            let path = "Books/guide.lamp"
            _ = try await seedCarriedTable(store, server, path: path)
            var job = conversion(store, budget: budget, kind: .book)
            let note = job.noteURL
            let original = await server.file(path)
            if point == "refusalNote" {
                let wrong = await server.file(practice)
                await server.restore(path, .init(data: try XCTUnwrap(wrong).data, revision: original?.revision))
            }
            if point == "space" {
                job.requireFreeSpace = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
            }
            job.hook = { step in
                switch (point, step) {
                case ("pictures", .placingMedia), ("install", .beforeInstall("guide")): throw Stop()
                case ("note", .installed("guide")), ("refusalNote", .preflight):
                    try FileManager.default.createDirectory(at: note, withIntermediateDirectories: true)
                default: break
                }
            }
            var errors: [LibraryConversionPreflight.LogLine] = []
            job.logDeferred = { errors.append($0) }
            await job.run(online)
            XCTAssertEqual(errors.map(\.moduleID), ["guide"], point)
            XCTAssertTrue(errors.first?.publicText.hasSuffix(" retryAfter=3600") == true, point)
            if point == "note" || point == "refusalNote" { try FileManager.default.removeItem(at: note) }
            if point == "refusalNote" { await server.restore(path, try XCTUnwrap(original)) }
            let retry = conversion(store, budget: budget, kind: .book)
            budget.advance(3599)
            await retry.run(online)
            XCTAssertFalse(store.isClaimed(.book))
            budget.advance(1)
            await retry.run(online)
            XCTAssertTrue(store.isClaimed(.book))
            let fetches = await server.fetches
            XCTAssertEqual(fetches, [path, path])
        }
    }

    func testAcceptedDownloadRestsThroughStagingFailure() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        await server.whileFetching(practice) { budget.advance(25) }
        job.kinds = [.quiz, .plan]
        var first = true
        job.fileDigest = { file in
            if first {
                first = false
                throw Stop()
            }
            return try LampSyncContentRevision.digest(forFileAt: file)
        }
        var errors: [LibraryConversionPreflight.LogLine] = []
        job.logDeferred = { errors.append($0) }
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.plan))
        XCTAssertEqual(errors, [.init(publicText: "Library conversion quiz deferred: \(PhoneLibrary.errorCase(Stop())) retryAfter=3600",
                                      moduleID: "practice")])
        try await assertResting(store, server, online, budget)
    }

    func testRebuildFailureRestsForItsOwnDurationAndDoubles() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.deleteQuizModule(id: "review")
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.hook = { step in
            if step == .preflight { budget.advance(65) }
            if step == .beforeInstall("practice") {
                budget.advance(1)
                throw Stop()
            }
        }
        for rest in [10, 20] {
            var errors: [LibraryConversionPreflight.LogLine] = []
            job.logDeferred = { errors.append($0) }
            await job.run(nil)
            XCTAssertEqual(errors, [.init(
                publicText: "Library conversion quiz deferred: \(PhoneLibrary.errorCase(Stop())) retryAfter=\(rest)",
                moduleID: "practice"
            )])
            budget.advance(rest - 1)
            await conversion(store, budget: budget).run(nil)
            try await assertNoInstall(store)
            budget.advance(1)
        }
        await conversion(store, budget: budget).run(nil)
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testLateReadBeatingBackstopDoesNotInstall() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        // Let the read return late while the timer still sees the old clock.
        let returned = OSAllocatedUnfairLock(initialState: false)
        await server.whileFetching(practice) { returned.withLock { $0 = true } }
        job.clock = { returned.withLock { $0 } ? budget.start + .seconds(301) : budget.start }
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await job.run(online)
        XCTAssertEqual(lines, [.init(
            publicText: "Library conversion quiz blocked: fetchTimedOut seconds=301 retryAfter=3010", moduleID: "practice"
        )])
        try await assertNoInstall(store)
    }

    func testLocalFinishAndClaimPastReadCeiling() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        let expected = try answers(job)
        job.hook = { if $0 == .beforeInstall("review") { budget.advance(301) } }
        await job.run(online)
        XCTAssertEqual(budget.now, budget.start + .seconds(301))
        try await verify(job, server: server, expected: expected)
    }

    func testPlacedPictureRollsBackOnCancellationAndRetryVerifies() async throws {
        let (original, server, online) = try await agreed()
        // The fixture's old pass may have installed pictures. Start a new launch.
        let store = try ModuleDatabase(at: original.fileURL)
        try await store.phone.load()
        let path = "Books/guide.lamp"
        let cache = store.documentsURL.appendingPathComponent("ModuleMediaCache/guide/map.png")
        try FileManager.default.removeItem(at: cache)
        _ = try await seedCarriedTable(store, server, path: path)
        let budget = Budget()
        var job = conversion(store, budget: budget, kind: .book)
        var placed = false
        job.hook = { step in
            if case .placingMedia = step { budget.advance(301) }
            if step == .beforeInstall("guide") {
                XCTAssertEqual(try Data(contentsOf: cache), Data("image".utf8))
                placed = true
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await Task { await job.run(online) }.value
        XCTAssertTrue(placed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertFalse(store.isClaimed(.book))
        let files = try await store.phone.conversionLibrary.installedModuleFiles()
        XCTAssertTrue(files.isEmpty)

        var retry = conversion(store, budget: budget, kind: .book)
        retry.hook = { if case .placingMedia = $0 { budget.advance(301) } }
        await retry.run(online)
        XCTAssertTrue(store.isClaimed(.book))
        XCTAssertFalse(store.rootsResolved, "Placing carried pictures must leave the sync claim free")
        XCTAssertEqual(try Data(contentsOf: cache), Data("image".utf8))
        let installed = try XCTUnwrap(store.phone.installedModules().first { $0.module.id == "guide" })
        XCTAssertEqual(try store.syncFileRecord(source: source, path: path)?.uploadedDigest,
                       try LampSyncContentRevision.digest(forFileAt: installed.fileURL))
        XCTAssertFalse(try store.phone.read(moduleID: "guide", kind: .book) { try $0.tableExists("module_media") })
    }

    func testSlowRebuildFinishesAndClaims() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.deleteQuizModule(id: "review")
        let budget = Budget()
        var job = conversion(store, budget: budget)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        job.onRebuildCheck = {
            if checks.withLock({ $0 += 1; return $0 }) == 2 { budget.advance(301) }
        }
        await job.run(nil)
        XCTAssertEqual(budget.now, budget.start + .seconds(301))
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertEqual(try installed("practice", in: store).module.id, "practice")
    }

    func testCancellationStopsOverrunningRebuildBetweenTables() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let budget = Budget()
        var job = conversion(store, budget: budget)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let copying = expectation(description: "between tables")
        let resume = DispatchSemaphore(value: 0)
        job.onRebuildCheck = {
            if checks.withLock({ $0 += 1; return $0 }) == 2 {
                budget.advance(45)
                copying.fulfill()
                // Only ModuleRebuild's dispatch worker waits here.
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
        }
        let task = Task { await job.run(nil) }
        await fulfillment(of: [copying], timeout: 5)
        task.cancel()
        resume.signal()
        await task.value
        XCTAssertEqual(checks.withLock { $0 }, 2)
        try await assertNoInstall(store)
    }

    func testRebuildChecksCancellationImmediatelyBeforeInstall() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.hook = { step in
            if step == .beforeInstall("practice") {
                budget.advance(45)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await Task { await job.run(nil) }.value
        XCTAssertEqual(budget.now, budget.start + .seconds(45))
        try await assertNoInstall(store)
    }

    func testCancellingConversionStopsRead() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        let started = expectation(description: "reading")
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let slow = SlowStore(server: server, delay: .read) {
            budget.advance(65)
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
                XCTFail("Read ignored conversion cancellation")
            } catch is CancellationError {
                stopped.withLock { $0 = true }
                throw CancellationError()
            }
        }
        var job = conversion(store, budget: budget)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logDeferred = { lines.append($0) }
        job.logBlocker = { lines.append($0) }
        let task = Task { await job.synced(source: online.source, storage: slow, manifest: online.manifest) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        await task.value
        XCTAssertTrue(stopped.withLock { $0 })
        XCTAssertEqual(lines, [.init(
            publicText: "Library conversion quiz deferred: \(PhoneLibrary.errorCase(CancellationError()))", moduleID: "practice"
        )])
        try await assertNoInstall(store)
        await conversion(store, budget: budget).run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testStoreCancellationDoesNotRestAfterAMinute() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        var errors: [LibraryConversionPreflight.LogLine] = []
        job.logDeferred = { errors.append($0) }
        let cancelled = SlowStore(server: server, delay: .read) {
            budget.advance(65)
            throw URLError(.cancelled)
        }
        await job.synced(source: source, storage: cancelled, manifest: online.manifest)
        try await assertNoInstall(store)
        XCTAssertEqual(errors, [.init(
            publicText: "Library conversion quiz deferred: \(PhoneLibrary.errorCase(CancellationError()))", moduleID: "practice"
        )])
        await job.run(online)
        XCTAssertTrue(store.isClaimed(.quiz))
    }

    func testReadWinnerCancelsAndJoinsBackstop() async throws {
        let (store, server, online) = try await agreed()
        let budget = Budget()
        var job = conversion(store, budget: budget)
        let sleeping = expectation(description: "backstop registered")
        let stopped = OSAllocatedUnfairLock(initialState: false)
        job.sleepUntil = { instant in
            guard instant == budget.start + .seconds(300) else { return try await budget.sleep(until: instant) }
            sleeping.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
                XCTFail("Read did not cancel its backstop")
            } catch is CancellationError {
                stopped.withLock { $0 = true }
                throw CancellationError()
            }
        }
        job.hook = { if $0 == .beforeInstall("practice") { XCTAssertTrue(stopped.withLock { $0 }) } }
        let (resume, signal) = AsyncStream<Void>.makeStream()
        let slow = SlowStore(server: server, delay: .read) {
            for await _ in resume {}
            budget.advance(25)
        }
        let task = Task { await job.synced(source: online.source, storage: slow, manifest: online.manifest) }
        await fulfillment(of: [sleeping], timeout: 5)
        signal.finish()
        await task.value
        XCTAssertTrue(stopped.withLock { $0 })
        let files = try await store.phone.conversionLibrary.installedModuleFiles()
        XCTAssertEqual(files.map { $0.module.id }, ["practice"])
    }

    @MainActor func testRefreshDuringOverrunQueuesExactlyOnePass() async throws {
        LibrarySyncPass.resetPassAgainForTesting()
        defer { LibrarySyncPass.resetPassAgainForTesting() }
        let (store, server, online) = try await agreed()
        let manager = ModuleSyncManager.forPass(in: store)
        let budget = Budget()
        let job = conversion(store, budget: budget)
        let reading = expectation(description: "overrunning read")
        let (resume, signal) = AsyncStream<Void>.makeStream()
        let slow = SlowStore(server: server, delay: .read) {
            budget.advance(25)
            reading.fulfill()
            for await _ in resume {}
        }
        var scheduled = 0
        let first = Task {
            try await LibrarySyncPass.withPassGate(manager, schedule: {
                XCTAssertFalse(manager.isSyncing)
                scheduled += 1
            }) {
                await job.synced(source: online.source, storage: slow, manifest: online.manifest)
            }
        }
        await fulfillment(of: [reading], timeout: 5)
        XCTAssertTrue(manager.isSyncing)
        XCTAssertThrowsError(try store.conversionGate.beginEdit(.quiz))
        for _ in 0..<2 {
            do {
                try await LibrarySyncPass.withPassGate(manager, schedule: { XCTFail("Scheduled early") }) {
                    XCTFail("Entered during the read")
                }
                XCTFail("Expected alreadyRunning")
            } catch SyncError.alreadyRunning {
                continue
            } catch {
                XCTFail("Unexpected refresh error: \(error)")
            }
        }
        XCTAssertEqual(scheduled, 0)
        signal.finish()
        try await first.value
        XCTAssertEqual(scheduled, 1)
        for _ in 0..<scheduled {
            try await LibrarySyncPass.withPassGate(manager, schedule: { XCTFail("Extra pass") }) {
                try await migrated(job, server)
            }
        }
        XCTAssertFalse(manager.isSyncing)
        XCTAssertTrue(store.isClaimed(.quiz))
        let fetches = await server.fetches.filter { $0.hasPrefix("Quizzes/") }
        XCTAssertEqual(fetches, [practice, review])
    }

    func testExpiredDeadlineDoesNotStartCall() async throws {
        let budget = Budget()
        var job = conversion(try UserModulesFixture.empty(in: self))
        job.clock = { budget.now }
        job.sleepUntil = { _ in try await Task.sleep(for: .seconds(5)) }
        let deadline = job.makeDeadline(from: budget.now, after: .seconds(60))
        budget.advance(60)
        do {
            try await deadline.remote { XCTFail("Started an expired call") }
            XCTFail("Accepted an expired call")
        } catch LibraryConversion.Failure.expired {}
    }

    func testRemotePreservesStoreError() async throws {
        let job = conversion(try UserModulesFixture.empty(in: self))
        let store = SlowStore(server: LibraryServer(), delay: .read) { throw Stop() }
        do {
            _ = try await job.makeDeadline(from: job.clock(), after: .seconds(300)).remote { [practice] in try await store.read(path: practice) }
            XCTFail("Lost the store error")
        } catch is Stop {}
    }

    func testFinalBudgetResumesAfterRevisionlessReplacement() async throws {
        let (store, server, evidence) = try await agreed()
        let old = await server.file(practice)
        await server.seed(practice, try XCTUnwrap(old).data)
        await server.omitRevision(practice)
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.finalMode = true
        job.hook = { if $0 == .staged("practice") { budget.advance(20) } }
        await job.run(evidence)
        XCTAssertFalse(store.isClaimed(.quiz))
        await job.run(evidence)
        XCTAssertTrue(store.isClaimed(.quiz))
        let all = await server.fetches
        XCTAssertEqual(all, [practice, review])
    }

    func testBudgetResumesFromNote() async throws {
        let (store, server, evidence) = try await agreed()
        let expected = try answers(conversion(store))
        let budget = Budget()
        var job = conversion(store, budget: budget)
        job.hook = { if $0 == .staged("practice") { budget.advance(20) } }
        await job.run(evidence)
        XCTAssertFalse(store.isClaimed(.quiz))
        let first = await server.fetches
        XCTAssertEqual(first, [practice])
        var next = conversion(store)
        var digested: [URL] = []
        next.fileDigest = { url in
            digested.append(url)
            return try LampSyncContentRevision.digest(forFileAt: url)
        }
        await next.run(evidence)
        XCTAssertEqual(digested.count, 2)
        XCTAssertEqual(Set(digested).count, 2)
        let all = await server.fetches
        XCTAssertEqual(all, [practice, review])
        try await verify(next, server: server, expected: expected)
    }

    func testUnrecordedLocalQuizDoesNotInventAgreement() async throws {
        let (store, server, evidence) = try await agreed()
        try await server.delete(review, condition: .unconditional)
        try store.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [source, review])
        }
        let job = conversion(store)
        let expected = try answers(job)
        // The server must lack both the listing and manifest membership.
        let member = try evidence.manifest.recordingWrite(review, revision: "held", replacing: nil, at: Int64.max)
        await job.synced(source: source, storage: evidence.storage, manifest: member)
        XCTAssertFalse(store.isClaimed(.quiz))
        await job.synced(source: source, storage: evidence.storage, manifest: .init())
        XCTAssertTrue(store.isClaimed(.quiz))
        XCTAssertEqual(try answers(job), expected)
        XCTAssertNil(try store.syncFileRecord(source: source, path: review))
        XCTAssertNotNil(try store.syncFileRecord(source: other, path: review)?.uploadedDigest)
    }

    func testImportRefusedDuringConversion() async throws {
        let (store, server, _) = try await agreed()
        let remote = await server.file(review)
        let snapshot = try XCTUnwrap(remote)
        let info = ModuleFileInfo(id: "review", type: .quiz, filePath: "review.lamp", fileHash: nil, modificationDate: nil)
        let manager = ModuleSyncManager.forPass(in: store)
        try store.conversionGate.begin(.quiz)
        defer { store.conversionGate.end() }
        do {
            _ = try await manager.importRemoteModuleSnapshot(
                fileInfo: info, type: .quiz, snapshot: snapshot, storage: LibraryServerStorage(server: server)
            )
            XCTFail("Import ran during staging")
        } catch SyncError.alreadyRunning {}
    }

    private func archiveCarryingMap(_ store: ModuleDatabase, _ server: LibraryServer, path: String) async throws -> URL {
        let remote = await server.file(path)
        let url = store.documentsURL.appendingPathComponent("carrying.sqlite")
        try LampZlib.decompress(XCTUnwrap(remote).data, to: url)
        let queue = try DatabaseQueue(path: url.path)
        let bytes = Data("image".utf8)
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TABLE module_media (path TEXT NOT NULL PRIMARY KEY, size INTEGER NOT NULL,
                    sha256 TEXT NOT NULL, bytes BLOB NOT NULL);
                INSERT INTO module_media VALUES ('map.png', ?, ?, ?)
                """, arguments: [bytes.count, LibrarySyncPass.digest(bytes), bytes])
        }
        try queue.close()
        let archive = store.documentsURL.appendingPathComponent("carrying.lamp")
        try LampZlib.compress(fileAt: url, to: archive)
        return archive
    }

    private func seedCarriedTable(_ store: ModuleDatabase, _ server: LibraryServer, path: String = "Quizzes/review.lamp") async throws -> Data {
        let archive = try await archiveCarryingMap(store, server, path: path)
        let body = try Data(contentsOf: archive)
        let revision = await server.seed(path, body)
        try store.write { db in
            try db.execute(sql: "UPDATE sync_file_records SET last_revision = ? WHERE source = ? AND path = ?",
                           arguments: [revision, source, path])
        }
        return body
    }

    func testRepackUsesModuleIDForCoreFallbackWithoutReplacingTheSnapshot() throws {
        let store = try UserModulesFixture.empty(in: self)
        let snapshot = try quizFile(in: store, id: "picked", name: "Local")
        let original = try Data(contentsOf: snapshot)
        let folder = snapshot.deletingLastPathComponent()
        let database = folder.appendingPathComponent("module.sqlite")
        try LampZlib.decompress(original, to: database)
        let archive = try ModuleSyncManager.repackForInstall(database, id: "picked", in: folder)
        XCTAssertEqual(archive.lastPathComponent, "picked.lamp")
        XCTAssertNotEqual(archive, snapshot)
        XCTAssertEqual(try Data(contentsOf: snapshot), original)
    }

    func testClaimedPassRepackKeepsEpochAndRespectsBatchMediaFolders() async throws {
        let (store, server, _) = try await agreed()
        try store.write { db in
            try store.recordClaim(.quiz, in: db)
            try store.recordClaim(.book, in: db)
        }
        let path = "Books/guide.lamp"
        let archive = try await archiveCarryingMap(store, server, path: path)
        let cache = store.documentsURL.appendingPathComponent("ModuleMediaCache/guide/map.png")
        try FileManager.default.removeItem(at: cache)
        let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: source,
                                    deviceName: "Phone", database: store)
        _ = try await side.gather()
        // Distinct IDs share a folder on the phone. Neither the carried
        // picture nor a fetch by name may write to the quiz's folder.
        let quiz = try quizFile(in: store, id: "GUIDE", name: "First")
        _ = try await side.install("Quizzes/GUIDE.lamp", from: quiz)
        _ = try await side.install(path, from: archive)
        await side.finishInstalling()
        await side.cleanUp()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        let file = try XCTUnwrap(store.phone.installedModules().first { $0.module.kind == .book })
        XCTAssertEqual(try file.syncPath(), path)
        XCTAssertEqual(LampFileModification.date(of: file.fileURL), Date(timeIntervalSince1970: 0))
        XCTAssertNotEqual(try Data(contentsOf: file.fileURL), try Data(contentsOf: archive))
        let hasMedia = try store.phone.read(moduleID: "guide", kind: .book) { try $0.tableExists("module_media") }
        XCTAssertFalse(hasMedia)
    }

    func testCarriedTableIsStrippedBeforeRebasing() async throws {
        let (store, server, evidence) = try await agreed()
        let body = try await seedCarriedTable(store, server)
        var job = conversion(store)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logMedia = { lines.append($0) }
        var paths: [String] = []
        job.hook = { if case .placingMedia(let all) = $0 { paths = all } }
        let expected = try answers(job)
        await job.run(evidence)
        XCTAssertEqual(paths, evidence.manifest.paths.sorted())
        XCTAssertTrue(paths.contains("BookMedia/guide/map.png"))
        XCTAssertEqual(lines, [.init(publicText: "Library conversion pictures skipped: 1", moduleID: "review")])
        try await verify(job, server: nil, expected: expected)
        XCTAssertNotEqual(try store.syncFileRecord(source: source, path: review)?.uploadedDigest, LibrarySyncPass.digest(body))
        let hasMedia = try job.phone.read(moduleID: "review", kind: .quiz) { try $0.tableExists("module_media") }
        XCTAssertFalse(hasMedia)
    }
}

extension LibraryConversionTests {
    private func savedItems(_ store: ModuleDatabase, _ kind: ModuleType) throws -> [URL] {
        let parent = try store.setAsideParent().appendingPathComponent("Not moved/\(kind.rawValue)")
        return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
    }

    private func checkCopy(_ store: ModuleDatabase, kind: ModuleType, id: String,
                           stamp: ConversionInventory.Selection.Stamp) throws -> URL {
        let selection = ConversionInventory.Selection(kind: kind, id: id)
        let folder = try XCTUnwrap(savedItems(store, kind).first)
        let move = PersonalConversion(database: store, library: store.phone.conversionLibrary)
        let actual = try move.readOnly(folder.appendingPathComponent("Rows.sqlite")) {
            try selection.stamp(in: $0, exported: true)
        }
        XCTAssertEqual(stamp, actual)
        XCTAssertEqual(stamp, try store.read { try selection.stamp(in: $0) })
        return folder
    }

    func testFinalRawCopiesAndRemainingModules() async throws {
        let cases: [(ModuleType, String, String, String?)] = [
            (.quiz, "review", "UPDATE quiz_modules SET age_groups_json = NULL WHERE id = 'review'", "practice"),
            (.quiz, "review", "UPDATE quiz_questions SET question_index = 0 WHERE quiz_module_id = 'review'", "practice"),
            (.plan, "start", "UPDATE plans SET duration = NULL", nil),
            (.plan, "start", "UPDATE plan_days SET readings_json = NULL", nil),
            (.plan, "bad+id", "INSERT INTO plans (id, name, duration) VALUES ('bad+id', 'Bad', 1)", "start"),
            (.dictionary, "roots", "UPDATE modules SET file_path = 'old.lamp' WHERE id = 'roots'", "terms"),
            (.translation, "HEB1", "UPDATE translation_headings SET book = 2 WHERE translation_id = 'HEB1'", nil),
            (.translation, "HEB1", "", nil),
            (.book, "guide", "", nil)
        ]
        for (kind, id, sql, survivor) in cases {
            let store = try UserModulesFixture.settled(in: self)
            if !sql.isEmpty { try store.write { try $0.execute(sql: sql) } }
            let stamp = try store.read { try ConversionInventory.Selection(kind: kind, id: id).stamp(in: $0) }
            var job = conversion(store, kind: kind)
            job.finalMode = true
            job.hook = { step in
                if step == .pruned, kind == .translation, sql.isEmpty {
                    let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: id))
                    let queue = try DatabaseQueue(path: url.path)
                    try queue.write { try $0.execute(sql: "UPDATE verses SET ref = ?", arguments: [Int64(Int32.max) + 1]) }
                }
                if step == .beforeFlip {
                    XCTAssertFalse(store.isClaimed(kind))
                    XCTAssertEqual(try self.savedItems(store, kind).count, 1)
                }
            }
            let pause = await job.run(nil)
            XCTAssertNil(pause, sql)
            XCTAssertTrue(store.isClaimed(kind), sql)
            let folder = try checkCopy(store, kind: kind, id: id, stamp: stamp)
            if kind == .book {
                let original = store.documentsURL.appendingPathComponent("ModuleMediaCache/guide/map.png")
                XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: folder.appendingPathComponent("Pictures/map.png")))
            }
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertFalse(files.contains { $0.module.id == id })
            if let survivor { XCTAssertTrue(files.contains { $0.module.id == survivor }) }
        }
    }

    func testFinalBundledRowStillReads() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: """
            INSERT INTO translations (id, name, abbreviation, language, is_bundled) VALUES ('BSB','Bundled','BSB','en',1)
            """) }
        var job = conversion(store, kind: .translation)
        job.finalMode = true
        let pause = await job.run(nil)
        XCTAssertNil(pause)
        XCTAssertTrue(store.isClaimed(.translation))
        XCTAssertEqual(try store.phone.installedModules().map(\.module.id), ["HEB1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.documentsURL.appendingPathComponent("Set Aside/Not moved").path))
        let reader = TranslationDatabase(userDb: store)
        XCTAssertTrue(try reader.isTranslationBundled(id: "BSB"))
        XCTAssertNotNil(try reader.getVerse(translationId: "BSB", ref: UserModulesFixture.verse))
    }

    func testFinalCollisionKeepsFirstHolder() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: "INSERT INTO plans (id,name,duration) VALUES ('review','Second',1)") }
        var job = conversion(store)
        job.kinds = [.quiz, .plan]
        job.finalMode = true
        let pause = await job.run(nil)
        XCTAssertNil(pause)
        XCTAssertTrue(store.isClaimed(.quiz) && store.isClaimed(.plan))
        let files = try await store.phone.library.installedModuleFiles()
        XCTAssertEqual(files.filter { $0.module.id == "review" }.map(\.module.kind), [.quiz])
        XCTAssertEqual(try savedItems(store, .plan).count, 1)
        XCTAssertTrue(files.contains { $0.module.id == "start" })
    }

    func testFinalExportRetryAndCorruption() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store, kind: .book)
        job.finalMode = true
        job.hook = { if $0 == .beforeFlip { throw Stop() } }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.book))
        let folder = try XCTUnwrap(savedItems(store, .book).first)
        let copy = folder.appendingPathComponent("Rows.sqlite")
        let identity = try LampFileIdentity(regularFileAt: copy)
        store.conversionGate.clearRests()
        job.hook = { step in
            guard step == .beforeFlip else { return }
            XCTAssertEqual(try LampFileIdentity(regularFileAt: copy), identity)
            try Data("changed".utf8).write(to: copy)
        }
        await job.run(nil)
        XCTAssertFalse(store.isClaimed(.book))
        XCTAssertEqual(try savedItems(store, .book), [folder])
        store.conversionGate.clearRests()
        job.hook = { _ in }
        let pause = await job.run(nil)
        XCTAssertNil(pause)
        XCTAssertTrue(store.isClaimed(.book))
        XCTAssertEqual(try savedItems(store, .book).count, 2)
    }

    func testFinalExportRequiresDefaults() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store, kind: .book)
        job.finalMode = true
        job.exceptionDefaults = nil
        let pause = await job.run(nil)
        XCTAssertEqual(pause, .failed)
        XCTAssertFalse(store.isClaimed(.book))
        XCTAssertEqual(try savedItems(store, .book).count, 1)
    }

    func testExportDoesNotCreateMissingSource() throws {
        let store = try UserModulesFixture.settled(in: self)
        let selection = ConversionInventory.Selection(kind: .quiz, id: "review")
        let stamp = try store.read { try selection.stamp(in: $0) }
        let missing = store.documentsURL.appendingPathComponent("missing #1?.sqlite")
        let copy = store.documentsURL.appendingPathComponent("copy.sqlite")
        XCTAssertThrowsError(try selection.copy(from: missing, to: copy, expected: stamp))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testReadOnlyDownloadOutOfSpacePauses() async throws {
        let (store, server, _) = try await UserModulesFixture.agreed(in: self, notes: .withReadOnlyClass)
        let storage = SlowStore(server: server, delay: .read, delayedFolder: "Notes/class.lamp") {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        var job = conversion(store, kind: .notes)
        job.finalMode = true
        let pause = await job.run(.init(source: source, storage: storage, manifest: .init()))
        XCTAssertEqual(pause?.reason, "lowSpace")
        XCTAssertFalse(store.isClaimed(.notes))
    }

    func testFinalExportFailurePauses() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let json = UserModulesFixture.book.replacingOccurrences(of: "guide", with: "reader")
            .replacingOccurrences(of: #""isEditable":true"#, with: #""isEditable":false"#)
        let compiled = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "reader.json",
            destinationURL: store.documentsURL.appendingPathComponent("reader.lamp"))
        try UserModulesFixture.copy(compiled, into: store)
        let parent = try store.setAsideParent().standardizedFileURL.path + "/"
        var job = conversion(store, kind: .book)
        job.finalMode = true
        var staged = [String]()
        job.hook = { if case .staged(let id) = $0 { staged.append(id) } }
        job.fileDigest = { url in
            if url.standardizedFileURL.path.hasPrefix(parent) { throw CocoaError(.fileWriteOutOfSpace) }
            return try LampSyncContentRevision.digest(forFileAt: url)
        }
        let pause = await job.run(nil)
        XCTAssertEqual(staged, ["reader"])
        XCTAssertEqual(pause?.reason, "lowSpace")
        XCTAssertFalse(store.isClaimed(.book))
        XCTAssertTrue(try savedItems(store, .book).isEmpty)
    }

    func testFinalRefusedFetchWithImpossibleRebuild() async throws {
        let (store, server, evidence) = try await agreed()
        var job = conversion(store, kind: .translation)
        job.finalMode = true
        job.hook = { if $0 == .staged("HEB1") { throw Stop() } }
        await job.run(nil)
        let staged = try await store.phone.conversionLibrary.installedModuleFiles()
        XCTAssertEqual(staged.map(\.module.id), ["HEB1"])
        XCTAssertFalse(store.isClaimed(.translation))
        job.hook = { _ in }
        let remote = await server.file(translationPath)
        let original = try XCTUnwrap(remote)
        await server.restore(translationPath, .init(data: Data("damaged".utf8), revision: original.revision))
        try store.write { try $0.execute(sql: "UPDATE translation_headings SET book = 2 WHERE translation_id = 'HEB1'") }
        let selection = ConversionInventory.Selection(kind: .translation, id: "HEB1")
        let stamp = try store.read { try selection.stamp(in: $0) }
        await server.resetLog()
        let pause = await job.run(evidence)
        XCTAssertNil(pause)
        let fetches = await server.fetches
        XCTAssertTrue(fetches.contains(translationPath))
        XCTAssertTrue(store.isClaimed(.translation))
        XCTAssertTrue(try store.phone.installedModules().isEmpty)
        _ = try checkCopy(store, kind: .translation, id: "HEB1", stamp: stamp)
        XCTAssertEqual(try store.libraryRecords(source: source).record(translationPath, in: source)?.effectiveRevision,
                       original.revision)
    }

    func testFinalRefusedFetchKeepsAgreementWithoutOfferingRebuild() async throws {
        for problem in ["identity", "ownership", "invalidDatabase", "invalidMedia", "editableBook"] {
            let (store, server, evidence) = try await agreed()
            let path = "Books/guide.lamp"
            let remote = await server.file(path)
            let file = try XCTUnwrap(remote)
            let dbURL = store.documentsURL.appendingPathComponent("damaged.sqlite")
            try LampZlib.decompress(file.data, to: dbURL)
            var config = Configuration()
            config.foreignKeysEnabled = false
            let queue = try DatabaseQueue(path: dbURL.path, configuration: config)
            try await queue.write { db in
                switch problem {
                case "identity":
                    try db.execute(sql: "UPDATE module_format SET module_id = 'other'")
                    try db.execute(sql: "UPDATE book_modules SET id = 'other'")
                    try db.execute(sql: "UPDATE book_sections SET module_id = 'other'")
                case "ownership": try db.execute(sql: "UPDATE book_sections SET module_id = 'other'")
                case "invalidDatabase": try db.execute(sql: "DROP TABLE book_modules")
                case "invalidMedia": try db.execute(sql: "CREATE TABLE module_media (path TEXT)")
                default: try db.execute(sql: "UPDATE book_modules SET is_editable = 1")
                }
            }
            try queue.close()
            let damaged = try LampZlib.compress(Data(contentsOf: dbURL))
            await server.restore(path, .init(data: damaged, revision: file.revision))
            var job = conversion(store, kind: .book)
            job.finalMode = true
            let pause = await job.run(evidence)
            XCTAssertNil(pause, problem)
            XCTAssertTrue(store.isClaimed(.book), problem)
            let record = try XCTUnwrap(store.libraryRecords(source: source).record(path, in: source))
            XCTAssertEqual(record.effectiveRevision, file.revision)
            let installed = try await store.phone.library.installedModuleFiles()
            if problem == "editableBook" {
                let saved = try LibraryExceptions.load(exceptionSuite.defaults)
                XCTAssertTrue(saved.withheld.contains(.init(source: source, path: path)))
                XCTAssertTrue(installed.isEmpty)
                XCTAssertEqual(try savedItems(store, .book).count, 1)
                continue
            }
            let archive = try XCTUnwrap(installed.first).fileURL
            XCTAssertNotEqual(try Data(contentsOf: archive), damaged)
            let digest = try LampSyncContentRevision.digest(forFileAt: archive)
            XCTAssertEqual(digest, record.uploadedDigest)
            let local = LampSyncFilePlan.Local(path: path, changedSinceUpload: record.uploadedDigest != digest,
                                               lastRevision: record.effectiveRevision, savedAt: nil)
            let plan = LampSyncFilePlan.plan(manifest: evidence.manifest, local: [local], deletedLocally: [:],
                                             listing: [path: try XCTUnwrap(file.revision)])
            XCTAssertNil(plan.uploads[path], problem)
        }
    }
}

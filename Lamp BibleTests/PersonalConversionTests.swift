import Foundation
import GRDB
@testable import LampCore
import LampModuleKit
import XCTest
import os
@testable import Lamp_Bible

final class PersonalConversionTests: XCTestCase {
    private typealias Step = LibraryConversion.Step
    private let fm = FileManager.default
    private struct Killed: Error {}

    private func personal() throws -> ModuleDatabase {
        let (store, _) = try UserModulesFixture.personal(in: self)
        // The fixture has a footnote array without matching body definitions.
        try store.write { try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = NULL") }
        return store
    }

    private func job(_ store: ModuleDatabase, _ kind: ModuleType) -> LibraryConversion {
        LibraryConversion(database: store, phone: store.phone, support: store.documentsURL.appendingPathComponent("Support"),
                          kinds: [kind], exceptionDefaults: conversionDefaults())
    }

    private func backups(_ store: ModuleDatabase, _ kind: ModuleType) throws -> [URL] {
        let folder = store.documentsURL.appendingPathComponent("Set Aside")
        return try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Before moving \(kind.rawValue) ") }
    }

    private func writeLibrary(_ library: LampLibrary, _ body: (Database) throws -> Void) throws {
        let queue = try DatabaseQueue(path: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        try queue.write(body)
        try queue.close()
    }

    private func assertEmpty(_ store: ModuleDatabase, _ kind: ModuleType) async throws {
        let library = store.phone.library
        let files = try await library.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.kind == kind })
        let ledger = try await library.personalDeletionLedger()
        for item in PersonalConversionPreflight.ledgerKinds(kind) {
            XCTAssertTrue(ledger.entries(of: item).isEmpty)
        }
        XCTAssertFalse(try PersonalConversion(database: store, library: library).hasPersonalRows(kind))
    }

    private func verify(_ store: ModuleDatabase, kind: ModuleType) async throws {
        let library = store.phone.library
        XCTAssertEqual(store.claimedKinds, [kind])
        let modules = try await library.editableModules()
        switch kind {
        case .highlights:
            let sets = try await library.highlightSets()
            XCTAssertEqual(sets.count, 4)
            XCTAssertEqual(sets.first { $0.id == "blank" }?.moduleID, "empty")
            let marks = try await library.verseHighlights(translationID: "HEB1", reference: UserModulesFixture.verse)
            XCTAssertEqual(marks.count, 6)
            for set in sets where set.id != "blank" {
                let themes = try await library.highlightThemes(setID: set.id)
                XCTAssertEqual(themes.count, 2)
            }
        case .notes:
            XCTAssertEqual(modules.map(\.id), ["group"])
            let verse = UserModulesFixture.verse
            let local = try await library.verseNotes(reference: verse)
            let group = try await library.verseNotes(reference: verse, moduleID: "group")
            let last = try await library.verseNotes(reference: verse + 2)
            XCTAssertEqual(local.map(\.content), ["In the beginning.[^1]\n![Map](media/map)"])
            XCTAssertEqual(group.map(\.content), ["Read together."])
            XCTAssertEqual(last.map(\.content), ["Pictures removed."])
        case .devotional:
            XCTAssertEqual(modules.map(\.id), ["journal"])
            let ids = try await library.heldWritingIDs()
            XCTAssertEqual(ids.map(LampExactID.init).sorted(), ["Café", "Cafe\u{301}", "evening"].map(LampExactID.init).sorted())
        default: XCTFail()
        }
    }

    func testRecoveryRequiresAnEmptyOldStoreAndRechecksInsideClaim() async throws {
        for obstruction in ["ledger", "record", "queue", "race", "none"] {
            let store = try UserModulesFixture.empty(in: self)
            let library = store.phone.library
            try await library.saveHighlightSet(.init(id: "only", name: "Only copy", translationID: "HEB1"))
            var conversion = job(store, .highlights)
            func leaveLedger() throws {
                var ledger = LampPersonalDeletionLedger()
                ledger.recordDeletion(.highlightTheme, "only", at: 1)
                try store.mergePersonalDeletionLedger(ledger)
            }
            switch obstruction {
            case "ledger": try leaveLedger()
            case "race": conversion.hook = { if $0 == .beforeFlip { try leaveLedger() } }
            case "record":
                try store.write { db in
                    try db.execute(sql: """
                        INSERT INTO sync_file_records(source,path,updated_at) VALUES ('other','Highlights/only.lamp',1)
                        """)
                }
            case "queue": try store.recordSyncLocalDeletion(source: "other", path: "Highlights/only.lamp")
            default: break
            }
            do {
                try await conversion.recoverClaims(source: nil)
                XCTAssertNotEqual(obstruction, "race")
            } catch LibraryConversion.Failure.changed {
                XCTAssertEqual(obstruction, "race")
            }
            XCTAssertEqual(store.isClaimed(.highlights), obstruction == "none", obstruction)
        }
    }

    @MainActor func testLaunchRecoveryRespectsEnabledKindsAndStaging() async throws {
        let store = try UserModulesFixture.empty(in: self)
        // With nothing at all it would be claimed, and nothing staged.
        var ledger = LampPersonalDeletionLedger()
        ledger.recordDeletion(.highlightTheme, "gone", at: 1)
        try store.mergePersonalDeletionLedger(ledger)
        var interrupted = job(store, .highlights)
        interrupted.hook = { if $0 == .personalStaged { throw Killed() } }
        await interrupted.run(nil)
        XCTAssertTrue(fm.fileExists(atPath: interrupted.noteURL.path))
        try store.write { try $0.execute(sql: "DELETE FROM personal_sync_ledger") }
        try await store.phone.library.saveHighlightSet(.init(id: "only", name: "Only copy", translationID: "HEB1"))
        var launch = job(store, .highlights)
        launch.isSyncOff = { false }
        let manager = ModuleSyncManager.forPass(in: store)
        try await launch.recoverClaims(source: nil)
        XCTAssertFalse(store.isClaimed(.highlights))
        try fm.removeItem(at: launch.noteURL)
        launch.kinds = []
        await launch.launch(manager: manager)
        XCTAssertFalse(store.isClaimed(.highlights))
        // With sync on as well: the library has the only copy.
        launch.kinds = [.highlights]
        await launch.launch(manager: manager)
        XCTAssertTrue(store.isClaimed(.highlights))
        let sets = try await store.phone.library.highlightSets()
        XCTAssertEqual(sets.map(\.id), ["only"])
    }

    func testInterruptionAndRelaunchAtEveryBoundary() async throws {
        for kind in PersonalConversionPreflight.kinds {
            let first = kind == .highlights ? "empty" : kind == .notes ? "group" : "journal"
            for stop in [Step.exported, .backedUp, .joined, .staged(first), .personalStaged,
                         .checked, .beforeFlip, .beforeCommit, .committed] {
                let store = try personal()
                var conversion = job(store, kind)
                var reached = false
                conversion.hook = { step in
                    XCTAssertFalse(Thread.isMainThread)
                    if step == stop { reached = true; throw Killed() }
                }
                await conversion.run(nil)
                let label = "\(kind) \(stop)"
                XCTAssertTrue(reached, label)
                XCTAssertEqual(store.isClaimed(kind), stop == .committed, label)
                let reopened = try ModuleDatabase(at: store.fileURL)
                XCTAssertEqual(reopened.isClaimed(kind), stop == .committed, label)
                await job(reopened, kind).run(nil)
                try await verify(reopened, kind: kind)
                let again = try ModuleDatabase(at: store.fileURL)
                await job(again, kind).run(nil)
                try await verify(again, kind: kind)
                XCTAssertEqual(try backups(again, kind).count, 1, label)
            }
        }
    }

    func testCancellationAfterStagingAndInsideClaimRetriesWithoutRest() async throws {
        for stop in [Step.personalStaged, .beforeCommit] {
            let store = try personal()
            var conversion = job(store, .notes)
            let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
            conversion.clock = { time.withLock { $0 } }
            var steps: [Step] = []
            var deferred: [String] = []
            conversion.logDeferred = { deferred.append($0.publicText) }
            conversion.hook = { step in
                steps.append(step)
                if step == stop {
                    time.withLock { $0 += .seconds(1) }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            await Task { await conversion.run(nil) }.value
            XCTAssertEqual(steps.last, stop)
            XCTAssertFalse(store.isClaimed(.notes))
            XCTAssertFalse(try ModuleDatabase(at: store.fileURL).isClaimed(.notes))
            XCTAssertEqual(deferred.count, 1)
            XCTAssertFalse(deferred.contains { $0.contains("retryAfter=") })
            let move = PersonalConversion(database: store, library: store.phone.library)
            XCTAssertTrue(try move.hasPersonalRows(.notes))
            conversion.hook = { step in
                if step == .preflight { XCTAssertFalse(try move.hasPersonalRows(.notes)) }
            }
            var progress: [String] = []
            conversion.logProgress = { progress.append($0.publicText) }
            await conversion.run(nil)
            XCTAssertEqual(progress, [
                "Library conversion notes prepared: modules=2 staged=2 seconds=0",
                "Library conversion notes flip: modules=2 ms=0"
            ])
            try await verify(store, kind: .notes)
        }
    }

    func testAgreedHighlightsKeepEmptySetAndUploadHistory() async throws {
        let (store, server, _) = try await UserModulesFixture.agreedPersonal(in: self)
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        let source = UserModulesFixture.source
        let records = try store.libraryRecords(source: source)
        await job(store, .highlights).synced(source: source, storage: LibraryServerStorage(server: server), manifest: manifest)
        try await verify(store, kind: .highlights)
        XCTAssertEqual(try store.libraryRecords(source: source).sources[source]?.files, records.sources[source]?.files)
        let fetches = await server.fetches
        XCTAssertTrue(fetches.isEmpty)
    }

    func testOwnNotesDeletedAtTheFlipNeedNoRescue() async throws {
        try await ownNotesDeletedAtFlip(edit: false)
    }

    func testOwnNotesEditedAfterTheLastUploadRescueBothNotesAtTheFlip() async throws {
        try await ownNotesDeletedAtFlip(edit: true)
    }

    private func ownNotesDeletedAtFlip(edit: Bool) async throws {
        let (store, server, pass) = try await UserModulesFixture.agreedPersonal(in: self, myNotesOnly: true)
        let source = UserModulesFixture.source
        let path = "Notes/study.lamp"
        try store.saveModule(Module(id: "study", type: .notes, name: "Study", filePath: "study.lamp", isEditable: true))
        for note in UserModulesFixture.studyNotes() { try store.saveImportedNoteEntry(note) }
        let studyModule = try XCTUnwrap(store.registry.oldModule(id: "study", excluding: []))
        let bytes = try ModuleSyncManager.forPass(in: store).exportNoteModuleToSQLite(studyModule)
        let revision = await server.seed(path, bytes)
        _ = try await LampSyncSettingsStore.update(in: pass.storage) {
            $0.manifest = try $0.manifest.recordingWrite(path, revision: revision, replacing: nil, at: 1_730_000_010_000)
        }
        var records = try store.libraryRecords(source: source)
        records.recordInstall(path, in: source, revision: revision, digest: LibrarySyncPass.digest(bytes))
        try store.saveLibraryRecords(records, source: source)
        let file = await server.file(path)
        let uploaded = try XCTUnwrap(file)
        let recorded = try XCTUnwrap(store.syncFileRecord(source: source, path: path)?.uploadedDigest)
        XCTAssertEqual(recorded, LibrarySyncPass.digest(uploaded.data))
        if edit {
            try store.saveNoteEntry(NoteEntry(
                id: NoteEntry.panelID(moduleId: "study", verseId: 1_001_012),
                moduleId: "study", verseId: 1_001_012, content: "Edited"
            ))
        }

        // Conversion still sees the last settled manifest. Only the first
        // claimed pass sees the deletion made on the other device.
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        _ = try await LampSyncSettingsStore.update(in: pass.storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(path, at: 4_000_000_000_000, revision: uploaded.revision)
        }
        var conversion = job(store, .notes)
        if !edit {
            conversion.hook = { step in
                guard step == .backedUp else { return }
                // The backup holds the actual conversion exports in module ID order (notes, study).
                let folder = try XCTUnwrap(self.backups(store, .notes).first)
                let study = folder.appendingPathComponent("1.lamp")
                XCTAssertEqual(try LampSyncContentRevision.digest(forFileAt: study), recorded)
            }
        }
        await conversion.synced(source: source, storage: pass.storage, manifest: manifest)
        XCTAssertTrue(store.isClaimed(.notes))
        let library = store.phone.library
        let study = try await library.verseNotes(moduleID: "study")
        XCTAssertEqual(study.map(\.content), ["Untouched", edit ? "Edited" : "Draft"])
        let original = try await library.verseNotes()

        try claimCollections(store)
        try await store.phone.load()
        let suite = TemporaryDefaults()
        try await attemptRecordsMove(store, source: source, suite: suite)
        XCTAssertTrue(store.isSyncClaimed)
        guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected a synced pass") }
        XCTAssertEqual(report.deletedHere, [path])
        let module = try await library.editableModule(id: "study")
        XCTAssertNil(module)
        let notices = try await library.pendingRescueNotices()
        let saved = try await library.verseNotes()
        if edit {
            // The old store never kept its last uploaded bytes. After an edit
            // it can't prove which note was unchanged, so rescue both even
            // though that can duplicate the untouched one.
            XCTAssertEqual(notices.map(\.moduleName), ["Study"])
            XCTAssertEqual(saved.filter { $0.reference == 1_001_011 }.map(\.content), ["Untouched"])
            XCTAssertEqual(saved.filter { $0.reference == 1_001_012 }.map(\.content), ["Edited"])
            XCTAssertEqual(saved.filter { $0.reference != 1_001_011 && $0.reference != 1_001_012 }, original)
        } else {
            XCTAssertEqual(notices, [])
            XCTAssertEqual(saved, original)
        }
    }

    func testWritingFlipMatchesExactPathsAcrossSourcesAndHonoursQueuedRemovals() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let exporter = ModuleSyncManager.forPass(in: store)
        let files = [("current", "Writing/current.lamp"), ("old", "Devotionals/old.lamp"),
                     ("superseded", "Devotionals/superseded.lamp"), ("queued", "Writing/queued.lamp"),
                     ("Café", "Devotionals/Cafe\u{301}.lamp")]
        for (id, path) in files {
            let module = Module(id: id, type: .devotional, name: id, filePath: id + ".lamp", isEditable: true)
            try store.saveModule(module)
            var entry = DevotionalEntry(
                id: "entry-" + id, moduleId: id, title: "Evening", content: "Read.[^a]\n[^a]: First"
            )
            entry.footnotesJson = #"[{"id":"1","content":"First"}]"#
            _ = try store.saveNewDevotionalEntry(entry)
            let digest = try LibrarySyncPass.digest(exporter.exportDevotionalModuleToSQLite(module))
            try store.write { db in
                try SyncFileRecord(source: UserModulesFixture.otherSource, path: path, uploadedDigest: digest,
                                   updatedAt: 1).save(db)
            }
        }
        // Writing wins over Devotionals at the same source, in either insertion
        // order. A different source's mismatch can't undo an agreement.
        try store.write { db in
            for (source, path) in [(UserModulesFixture.otherSource, "Devotionals/current.lamp"),
                                   (UserModulesFixture.otherSource, "Writing/superseded.lamp"),
                                   (UserModulesFixture.source, "Writing/old.lamp")] {
                try SyncFileRecord(source: source, path: path, uploadedDigest: "different", updatedAt: 2).save(db)
            }
        }
        try store.recordSyncLocalDeletion(source: UserModulesFixture.source, path: "Devotionals/queued.lamp")
        await job(store, .devotional).run(nil)
        XCTAssertTrue(store.isClaimed(.devotional))
        let library = store.phone.library
        let held = try await library.heldWritingIDs()
        XCTAssertEqual(held.sorted(), files.map { "entry-" + $0.0 }.sorted())
        let move = PersonalConversion(database: store, library: library)
        let agreed = try move.readOnly(library.rootURL.appendingPathComponent("UserData.sqlite")) {
            try String.fetchAll($0, sql: "SELECT module_id FROM agreed_module_items ORDER BY module_id")
        }
        XCTAssertEqual(agreed, ["current", "old"])
    }

    func testLastWriteBeforeClaimRestagesAndLaterWriteSeesClaim() async throws {
        let store = try personal()
        let writer = try ModuleDatabase(at: store.fileURL)
        var conversion = job(store, .highlights)
        conversion.hook = { step in
            if step == .beforeFlip {
                try writer.renameHighlightSets(forModule: "verbs", name: "Last edit", description: nil)
            }
        }
        await conversion.run(nil)
        XCTAssertFalse(store.isClaimed(.highlights))
        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .highlights).run(nil)
        let sets = try await reopened.phone.library.highlightSets()
        XCTAssertEqual(sets.first { $0.id == "verbs" }?.name, "Last edit")
        XCTAssertEqual(sets.count, 4)
        XCTAssertThrowsError(try writer.renameHighlightSets(forModule: "verbs", name: "Too late", description: nil)) {
            XCTAssertEqual($0 as? ModuleDatabase.PersonalWriteError, .claimed(.highlights))
        }
    }

    func testFlipRechecksLibraryAndRestagesNotes() async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        var deferred: [String] = []
        conversion.logDeferred = { deferred.append($0.publicText) }
        conversion.hook = { step in
            guard step == .beforeFlip else { return }
            try self.writeLibrary(store.phone.library) {
                try $0.execute(sql: "UPDATE personal_notes SET content = 'Late edit' WHERE id = 'personal-notes:1001001'")
                XCTAssertEqual($0.changesCount, 1)
            }
        }
        await conversion.run(nil)
        XCTAssertTrue(deferred.first?.contains("deferred: changed library ") == true, "\(deferred)")
        XCTAssertFalse(store.isClaimed(.notes))
        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertFalse(reopened.isClaimed(.notes))
        await job(reopened, .notes).run(nil)
        try await verify(reopened, kind: .notes)
    }

    func testReadsWaitForAnotherConnectionsCommit() async throws {
        for kind in PersonalConversionPreflight.kinds {
            // Each step comes just before one of the reads of the library's file.
            for moment in [Step.preflight, .personalStaged, .beforeFlip] {
                let store = try personal()
                let file = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
                var conversion = job(store, kind)
                var deferred: [String] = []
                conversion.logDeferred = { deferred.append($0.publicText) }
                conversion.hook = { step in
                    guard step == moment else { return }
                    // Even a sweep that deletes nothing locks out readers as it commits.
                    let writer = try DatabaseQueue(path: file.path)
                    let locked = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            try writer.writeWithoutTransaction { db in
                                try db.inTransaction(.exclusive) {
                                    locked.signal()
                                    Thread.sleep(forTimeInterval: 0.5)
                                    return .commit
                                }
                            }
                        } catch {
                            XCTFail("\(kind) \(moment): \(error)")
                            locked.signal()
                        }
                    }
                    locked.wait()
                }
                let pause = await conversion.run(nil)
                XCTAssertNil(pause, "\(kind) \(moment)")
                XCTAssertEqual(deferred, [], "\(kind) \(moment)")
                try await verify(store, kind: kind)
            }
        }
    }

    private func repeatedFootnotes(_ store: ModuleDatabase) throws {
        try store.write {
            try $0.execute(sql: """
                UPDATE devotional_entries SET content_json = 'Read.[^a][^b]' || char(10) ||
                    '[^a]: First' || char(10) || '[^b]: Second',
                    footnotes_json = '[{"id":"1","content":"First"},{"id":"2","content":"Second"}]'
                WHERE id = 'evening'
                """)
        }
    }

    func testEditableWritingWithRepeatedFootnotesKeepsUploadedAgreement() async throws {
        for matches in [true, false] {
            let store = try UserModulesFixture.empty(in: self)
            let module = Module(id: "journal", type: .devotional, name: "Journal", filePath: "journal.lamp", isEditable: true)
            try store.saveModule(module)
            let ids = ["wrapped", "plain", "Café", "Cafe\u{301}"]
            for id in ids {
                var entry = DevotionalEntry(id: id, moduleId: module.id, title: id, content: "Read John.")
                if id == "wrapped" || id == "plain" {
                    let body = "Read.[^a]\n[^a]: First"
                    entry.contentJson = id == "plain" ? body : #"[{"type":"paragraph","content":{"text":"Read.[^a]\n[^a]: First"}}]"#
                    entry.footnotesJson = #"[{"id":"a","content":"First"}]"#
                }
                _ = try store.saveNewDevotionalEntry(entry)
            }
            let bytes = try ModuleSyncManager.forPass(in: store).exportDevotionalModuleToSQLite(module)
            let digest = LibrarySyncPass.digest(bytes)
            try store.write {
                try SyncFileRecord(source: UserModulesFixture.source, path: "Writing/journal.lamp",
                                   uploadedDigest: matches ? digest : "different", updatedAt: 1).save($0)
            }
            await job(store, .devotional).run(nil)
            XCTAssertTrue(store.isClaimed(.devotional))
            let library = store.phone.library
            let agreed = try await library.agreedItems(moduleID: module.id)
            if matches {
                XCTAssertEqual(agreed?.digest, digest)
                for id in ids { XCTAssertNotNil(agreed?.seconds[LampExactID(id)], id) }
            } else {
                XCTAssertNil(agreed)
            }
            for id in ["wrapped", "plain"] {
                let writing = try await library.heldWriting(id: id)
                XCTAssertNil(try XCTUnwrap(writing).footnotes)
            }
        }
    }

    func testBodyFootnotesStageOnceForWritingAndConflictAndStayInBackup() async throws {
        let store = try personal()
        try repeatedFootnotes(store)
        try store.write {
            try $0.execute(sql: """
                UPDATE devotional_entries SET content_json = json_array(json_object(
                    'type', 'paragraph', 'content', json_object('text', content_json))) WHERE id = 'evening'
                """)
        }
        try writingConflict(store) { $0.markdownContent = "Other.[^a][^b]\n[^a]: First\n[^b]: Second" }
        let library = store.phone.library
        let move = PersonalConversion(database: store, library: library)
        var conversion = job(store, .devotional)
        var scratch: URL?
        conversion.copyBackup = { source, target in
            scratch = source.deletingLastPathComponent()
            try self.fm.copyItem(at: source, to: target)
        }
        func fields(_ directory: URL) throws -> [Bool] {
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return try files.filter { $0.pathExtension == "lamp" }.compactMap { file in
                let db = store.documentsURL.appendingPathComponent(UUID().uuidString)
                try LampZlib.decompress(fileAt: file, to: db, maximumBytes: LampZlib.largestModule)
                defer { try? fm.removeItem(at: db) }
                return try move.readOnly(db) {
                    try Bool.fetchOne($0, sql: "SELECT footnotes_json IS NULL FROM devotional_entries WHERE id = 'evening'")
                }
            }
        }
        conversion.hook = { step in
            if step == .personalStaged {
                // Only the conflict copy bypasses core's writer.
                XCTAssertEqual(try fields(XCTUnwrap(scratch)), [true])
            }
        }
        await conversion.run(nil)
        XCTAssertTrue(store.isClaimed(.devotional))
        XCTAssertEqual(try fields(XCTUnwrap(backups(store, .devotional).first)), [false, false])
        let pairs = try await library.pendingSyncConflictPairs(kind: .devotional)
        guard case let .devotional(here, other) = pairs.first?.copies else { return XCTFail("Missing conflict") }
        for writing in [here, other] {
            XCTAssertNil(writing.footnotes)
            let read = try XCTUnwrap(WritingStore.entry(writing).toDevotional())
            XCTAssertEqual(read.footnotes?.map(\.plainText), ["First", "Second"])
            XCTAssertEqual(read.footnotes?.map(\.id), ["a", "b"])
        }
    }

    func testCompareProjectsOnlyMatchingBodyFootnotes() async throws {
        let store = try personal()
        try repeatedFootnotes(store)
        let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
        let reports = try PersonalConversionPreflight.read(reader, source: nil).filter { $0.kind == .devotional }
        var dry = PersonalConversionDryRun(database: reader, reports: reports, temporaryDirectory: store.documentsURL)
        let equal = await dry.run { _ in }
        XCTAssertEqual(equal.first?.total.differences, [:])
        XCTAssertEqual(equal.first?.total.markdownFootnotes, 1)
        dry.afterStage = { _, root in
            let db = try DatabaseQueue(path: root.appendingPathComponent("UserData.sqlite").path)
            try await db.write {
                try $0.execute(sql: "UPDATE personal_devotionals SET footnotes = 'Changed' WHERE id = 'evening'")
            }
            try db.close()
        }
        let changed = await dry.run { _ in }
        XCTAssertTrue(changed.first?.total.differingColumns.contains("footnotes_json") == true)
    }

    func testUnmatchedFootnoteWordsAreAllKept() async throws {
        for field in ["First|Changed", "Second|First", "First"] {
            let store = try personal()
            try repeatedFootnotes(store)
            let notes = field.split(separator: "|").enumerated().map { ["id": String($0.offset), "content": String($0.element)] }
            let json = try XCTUnwrap(StoredJSON.string(notes))
            try store.write {
                try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = ? WHERE id = 'evening'", arguments: [json])
            }
            // The body's words and the list's differ, and the library has both.
            let conversion = job(store, .devotional)
            await conversion.run(nil)
            try await verify(store, kind: .devotional)
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).form?.names, ["Evening"], field)
            let flat = try PersonalConversion(database: store, library: store.phone.library)
                .readOnly(store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")) {
                    let row = try XCTUnwrap(Row.fetchOne($0, sql: "SELECT content, footnotes FROM personal_devotionals WHERE id = 'evening'"))
                    return [row["content"], row["footnotes"]] as [String]
                }
            XCTAssertEqual(flat[0], "Read.[^a][^b]\n[^a]: First\n[^b]: Second", field)
            XCTAssertEqual(flat[1], field.replacingOccurrences(of: "|", with: "\n\n"), field)
        }
    }

    func testWritingLossOfFormConvertsWithABackup() async throws {
        let annotated = #"{"text":"Read.","annotations":[{"type":"italic","start":0,"end":4}]}"#
        let cases = [
            ("flattenedFootnotes", "footnotes_json = '[{\"id\":\"1\",\"content\":\(annotated)}]'"),
            ("flattenedFootnotes", "content_json = '[^1]: Read.', footnotes_json = '[{\"id\":\"1\",\"content\":\(annotated)}]'"),
            ("richSummary", "summary_json = '\(annotated)'")
        ]
        for (field, assignment) in cases {
            let store = try personal()
            try store.write { try $0.execute(sql: "UPDATE devotional_entries SET \(assignment) WHERE id = 'evening'") }
            let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
            let reports = try PersonalConversionPreflight.read(reader, source: nil).filter { $0.kind == .devotional }
            let dry = PersonalConversionDryRun(database: reader, reports: reports, temporaryDirectory: store.documentsURL)
            let results = await dry.run { _ in }
            let total = try XCTUnwrap(results.first?.total)
            XCTAssertEqual(total.differences, [:], field)
            XCTAssertTrue(total.fields(for: .devotional).contains(" \(field)=1 "), field)

            var conversion = job(store, .devotional)
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            await conversion.run(nil)
            XCTAssertEqual(blocked, [], field)
            try await verify(store, kind: .devotional)
            let saved = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults))
            XCTAssertEqual(saved.form?.names, ["Evening"], field)
            XCTAssertEqual(saved.changed, [], field)
            XCTAssertEqual(saved.items.map(\.name), [], field)
            XCTAssertEqual(try backups(store, .devotional).count, 1, field)
        }
    }

    func testSharedFixtureLosesOnlyAFootnotesNumber() async throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        try await convertedWithForm(store, naming: ["Café"])
    }

    /// Everything of the writing's moves, and Settings says there is a backup.
    private func convertedWithForm(_ store: ModuleDatabase, naming names: [String], _ label: String = "") async throws {
        let conversion = job(store, .devotional)
        await conversion.run(nil)
        XCTAssertTrue(store.isClaimed(.devotional), label)
        try await verify(store, kind: .devotional)
        let saved = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults))
        XCTAssertEqual(saved.form?.names ?? [], names, label)
        XCTAssertEqual(saved.changed, names.isEmpty ? [.devotional] : [], label)
        XCTAssertEqual(saved.items.map(\.name), [], label)
        XCTAssertEqual(try backups(store, .devotional).count, 1, label)
    }

    private func conflictMoved(_ store: ModuleDatabase, _ label: String) async throws {
        try await convertedWithForm(store, naming: ["Evening"], label)
        let pending = try await store.phone.library.pendingSyncConflicts(kind: .devotional)
        XCTAssertEqual(pending.map(\.itemKey), ["evening"], label)
    }

    private func writingConflict(_ store: ModuleDatabase, change: (inout Devotional) -> Void = { _ in }) throws {
        let local = try XCTUnwrap(store.getDevotionalEntry(id: "evening")?.toDevotional())
        var cloud = local
        cloud.markdownContent = "Other words."
        change(&cloud)
        try store.replacePendingModuleConflicts(
            moduleId: "journal", type: .devotional,
            conflicts: [DevotionalConflict(id: local.id, localEntry: local, cloudEntry: cloud)], key: { $0.id }
        )
    }

    func testPlainConflictCopiesClaim() async throws {
        let store = try personal()
        try addConflict(store)
        try writingConflict(store)
        for kind in [ModuleType.notes, .devotional] {
            await job(store, kind).run(nil)
            XCTAssertTrue(store.isClaimed(kind))
        }
        let pending = try await store.phone.library.pendingSyncConflicts(kind: .note)
            + store.phone.library.pendingSyncConflicts(kind: .devotional)
        XCTAssertEqual(Set(pending.map(\.itemKey)), ["personal-notes:1001001", "evening"])
    }

    func testEveryChangedCopyCountsOnce() async throws {
        let store = try personal()
        let copies = try [1_001_001, 1_001_003].map { verse in
            let local = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:\(verse)"))
            var cloud = local
            cloud.content = "Other words."
            return NoteConflict(id: String(verse), verseId: verse, localEntry: local, cloudEntry: cloud)
        }
        try store.replacePendingModuleConflicts(moduleId: "notes", type: .notes, conflicts: copies, key: { $0.id })
        try await refusal(store, .notes, fields: ["conflictCopy=2", "columns=content,search_text"]) {
            $0.hook = { step in
                guard step == .personalStaged else { return }
                try self.writeLibrary(store.phone.library) {
                    try $0.execute(sql: "UPDATE sync_conflicts SET payload_json = json_set(payload_json, '$.content', 'Edited')")
                }
            }
        }
    }

    @discardableResult
    private func refusal(
        _ store: ModuleDatabase, _ kind: ModuleType, fields: [String] = ["conflictCopy=1"],
        ends: Bool = true, configure: (inout LibraryConversion) throws -> Void = { _ in },
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> String {
        var conversion = job(store, kind)
        try configure(&conversion)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        // What a comparison finds and undoes, before the next attempt.
        let hook = conversion.hook
        conversion.hook = {
            try hook($0)
            if $0 == .differed { throw Killed() }
        }
        await conversion.run(nil)
        XCTAssertFalse(store.isClaimed(kind), "\(fields)", file: file, line: line)
        let message = try XCTUnwrap(blocked.first, "\(fields)", file: file, line: line)
        for field in fields {
            XCTAssertTrue(message.split(separator: " ").contains(Substring(field)), "\(field) in \(message)", file: file, line: line)
        }
        try await assertEmpty(store, kind)
        guard ends else { return message }
        // However it goes on, the kind is claimed with what differed saved.
        let old = try store.read { try ConversionInventory.Selection.everything(of: kind).stamp(in: $0) }
        conversion.hook = hook
        store.conversionGate.clearRests()
        await conversion.run(nil)
        XCTAssertTrue(store.isClaimed(kind), "\(fields) \(blocked)", file: file, line: line)
        let saved = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults))
        XCTAssertFalse(saved.items.isEmpty, "\(fields)", file: file, line: line)
        for item in saved.items {
            let folder = try notMoved(store, kind).appendingPathComponent(item.folder)
            XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("Rows.sqlite").path), item.name, file: file, line: line)
        }
        XCTAssertEqual(try store.read { try ConversionInventory.Selection.everything(of: kind).stamp(in: $0) }, old, file: file, line: line)
        return message
    }

    private func notMoved(_ store: ModuleDatabase, _ kind: ModuleType) throws -> URL {
        try store.setAsideParent().appendingPathComponent("Not moved/\(kind.rawValue)", isDirectory: true)
    }

    // MARK: Endings

    private struct Kept {
        let store: ModuleDatabase
        let conversion: LibraryConversion
        let items: [LibraryExceptions.Item]
        let folders: [URL]
    }

    /// What Settings lists of the kind, and every folder there is for it.
    private func kept(_ conversion: LibraryConversion, _ kind: ModuleType) throws -> Kept {
        let store = conversion.database
        let items = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.filter { $0.kind == kind }
        let folders = try fm.contentsOfDirectory(at: notMoved(store, kind), includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(folders.map(\.lastPathComponent)), Set(items.map(\.folder)))
        return Kept(store: store, conversion: conversion, items: items, folders: folders)
    }

    /// Every table of a database, but what a search index is built of.
    private func contents(_ file: URL) throws -> [String: [String]] {
        var config = Configuration()
        config.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: file.path, configuration: config)
        defer { try? queue.close() }
        return try queue.read { db in
            let names = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '%fts%'
                """)
            return try Dictionary(uniqueKeysWithValues: names.map { name in
                (name, try Row.fetchAll(db, sql: "SELECT * FROM \(name.quotedDatabaseIdentifier)").map(\.description).sorted())
            })
        }
    }

    /// A library with several modules, footnotes, tombstones, a conflict and
    /// pictures of each kind, whose old store was then replaced and used.
    private func usedLibraryWithNewStore(
        _ held: [ModuleType] = PersonalConversionPreflight.kinds
    ) async throws -> ModuleDatabase {
        let store = try personal()
        try store.saveModule(Module(id: "second", type: .notes, name: "Second", filePath: "second.lamp", isEditable: true))
        var note = NoteEntry(id: "second:1001001", moduleId: "second", verseId: UserModulesFixture.verse, content: "Again.[^1]\n[^1]: Words")
        note.footnotesJson = #"[{"id":"1","content":"Words"}]"#
        try store.saveImportedNoteEntry(note)
        try addConflict(store)
        try writingConflict(store)
        for kind in held {
            await job(store, kind).run(nil)
            XCTAssertTrue(store.isClaimed(kind))
        }
        let library = store.phone.library
        try writeLibrary(library) {
            for kind in held {
                for item in PersonalConversionPreflight.ledgerKinds(kind) {
                    try LampPersonalLedgerStore.recordDeletion($0, item, "gone", at: 42)
                }
            }
        }
        try store.forceResetDatabase()
        for (kind, id) in [(ModuleType.notes, "late"), (.devotional, "later"), (.highlights, "latest")] {
            try store.saveModule(Module(id: id, type: kind, name: id, filePath: "\(id).lamp", isEditable: true))
        }
        try store.saveImportedNoteEntry(NoteEntry(id: "late:1001001", moduleId: "late", verseId: UserModulesFixture.verse, content: "Late."))
        _ = try store.saveNewDevotionalEntry(DevotionalEntry(id: "late", moduleId: "later", title: "Late", content: "Late."))
        try store.saveHighlightSet(HighlightSet(id: "late", moduleId: "latest", name: "Late", translationId: "HEB1"))
        return store
    }

    private func media(_ kind: ModuleType) -> String? {
        switch kind {
        case .notes: "Media/Notes"
        case .devotional: "Media/Devotionals"
        default: nil
        }
    }

    // The library had the kind already. Decided by the coordinator, reported
    // to the owner: `keepLibraryKind` and these tests change alone.

    func testTheLibrarysOwnKindStaysAndTheOldStoresIsSetAside() async throws {
        for kind in PersonalConversionPreflight.kinds {
            for stop in [nil, Step.keptKind, .beforeFlip, .beforeCommit, .committed] {
                let label = "\(kind) \(String(describing: stop))"
                let store = try await usedLibraryWithNewStore()
                let path = kind == .notes ? "Notes/late.lamp" : kind == .devotional ? "Writing/later.lamp" : "Highlights/latest.lamp"
                try store.write { try SyncFileRecord(source: "server", path: path, lastRevision: "1", updatedAt: 1).insert($0) }
                let root = store.phone.library.rootURL, userData = root.appendingPathComponent("UserData.sqlite")
                let before = try contents(userData), pictures = try media(kind).map { try tree(root.appendingPathComponent($0)) }
                let everything = ConversionInventory.Selection.everything(of: kind)
                let old = try store.read { try everything.stamp(in: $0) }
                var conversion = job(store, kind)
                if let stop {
                    var reached = false
                    conversion.hook = { if $0 == stop { reached = true; throw Killed() } }
                    await conversion.run(nil)
                    XCTAssertTrue(reached, label)
                    XCTAssertEqual(store.isClaimed(kind), stop == .committed, label)
                    XCTAssertEqual(try contents(userData), before, label)
                    conversion = LibraryConversion(database: try ModuleDatabase(at: store.fileURL), phone: store.phone, support: conversion.support,
                                                   kinds: [kind], exceptionDefaults: conversion.exceptionDefaults)
                }
                await conversion.run(nil)
                XCTAssertTrue(conversion.database.isClaimed(kind), label)
                XCTAssertEqual(try contents(userData), before, label)
                XCTAssertEqual(try media(kind).map { try tree(root.appendingPathComponent($0)) }, pictures, label)
                let kept = try kept(conversion, kind)
                XCTAssertEqual(kept.items.count, 1, label)
                let item = try XCTUnwrap(kept.items.first)
                XCTAssertEqual([item.whole, item.libraryHeld, item.personal], [true, true, true], label)
                let copy = try XCTUnwrap(kept.folders.first).appendingPathComponent("Rows.sqlite")
                XCTAssertEqual(try PersonalConversion(database: store, library: store.phone.library).readOnly(copy) {
                    try everything.stamp(in: $0, exported: true)
                }, old, label)
                // No server agreed to what is in the library now.
                XCTAssertNil(try conversion.database.syncFileRecord(source: "server", path: path), label)
            }
        }
    }

    /// Every file under a folder, with its bytes.
    private func tree(_ folder: URL) throws -> [String: Data] {
        let files = try fm.subpathsOfDirectory(atPath: folder.path)
        return try Dictionary(uniqueKeysWithValues: files.compactMap { name in
            let file = folder.appendingPathComponent(name)
            return try PathKind(at: file) == .file ? (name, try Data(contentsOf: file)) : nil
        })
    }

    /// The whole store set aside, with the writing half moved and the library
    /// holding the other kinds already.
    func testAWholeStoreAsideTakesBackOnlyWhatItMoved() async throws {
        for stop in [nil, Step.erasedRows] {
            let label = String(describing: stop)
            let store = try await usedLibraryWithNewStore([.highlights, .notes])
            let userData = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
            var before = try contents(userData)
            var conversion = job(store, .devotional)
            conversion.hook = { if $0 == .personalStaged { throw Killed() } }
            await conversion.run(nil)
            XCTAssertEqual(try contents(userData)["personal_devotionals"]?.isEmpty, false, label)
            conversion.hook = { if $0 == stop { throw Killed() } }
            // Keeps its log, as on a device that was killed.
            let reader = try DatabaseQueue(path: store.fileURL.path)
            defer { try? reader.close() }
            _ = try await reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM modules") }
            let old = try ModuleDatabase.oldStore(at: store.fileURL)
            XCTAssertNotNil(old["-wal"])
            if stop != nil {
                do {
                    try await conversion.setStoreAside()
                    XCTFail("Not reached \(label)")
                } catch is Killed {}
                XCTAssertEqual(try ModuleDatabase.oldStore(at: store.fileURL), old, label)
                XCTAssertNil(store.setAsideFolder, label)
                conversion.hook = { _ in }
            }
            try await conversion.setStoreAside()
            let folder = try XCTUnwrap(store.setAsideFolder)
            XCTAssertEqual(try ModuleDatabase.oldStore(at: folder.appendingPathComponent(store.fileURL.lastPathComponent)), old, label)
            XCTAssertEqual(store.claimedKinds, [], label)
            var after = try contents(userData)
            // Only counts what has changed.
            before["personal_revisions"] = nil; after["personal_revisions"] = nil
            XCTAssertEqual(after, before, label)
            conversion.kinds = LibraryConversion.productionKinds(in: [:])
            await conversion.run(nil)
            XCTAssertEqual(store.claimedKinds, Set(ModuleType.allCases), label)
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], label)
        }
    }

    private func tamper(_ store: ModuleDatabase, _ kind: ModuleType) throws {
        let sql = switch kind {
        case .notes: "UPDATE personal_notes SET content = 'Different' WHERE module_id = 'group'"
        case .devotional: "UPDATE personal_devotionals SET title = 'Different' WHERE id = 'evening'"
        default: "UPDATE highlight_themes SET name = 'Different'"
        }
        try writeLibrary(store.phone.library) { try $0.execute(sql: sql) }
    }

    func testTwoDifferencesSetTheKindAsideWhole() async throws {
        for kind in PersonalConversionPreflight.kinds {
            for stop in [nil, Step.differed, .keptKind, .beforeCommit] {
                let label = "\(kind) \(String(describing: stop))"
                let store = try personal()
                if kind == .notes { try addConflict(store) }
                let path = kind == .notes ? "Notes/group.lamp" : kind == .devotional ? "Writing/journal.lamp" : "Highlights/empty.lamp"
                let other = kind == .notes ? "Writing/journal.lamp" : "Notes/group.lamp"
                try store.write { db in
                    for path in [path, other] {
                        try SyncFileRecord(source: "server", path: path, lastRevision: "1", updatedAt: 1).insert(db)
                    }
                }
                let everything = ConversionInventory.Selection.everything(of: kind)
                let old = try store.read { try everything.stamp(in: $0) }
                var conversion = job(store, kind)
                var differences = 0
                conversion.logBlocker = { if $0.publicText.contains(" differs: ") { differences += 1 } }
                conversion.hook = { step in
                    guard step == .personalStaged else { return }
                    // One the first attempt can name, and one neither can.
                    try self.tamper(store, kind)
                    try self.writeLibrary(store.phone.library) {
                        try LampPersonalLedgerStore.recordDeletion($0, PersonalConversionPreflight.ledgerKinds(kind)[0], "extra", at: 42)
                    }
                }
                if let stop {
                    let staged = conversion.hook
                    conversion.hook = {
                        try staged($0)
                        if $0 == stop { throw Killed() }
                    }
                    await conversion.run(nil)
                    XCTAssertFalse(store.isClaimed(kind), label)
                    try await assertEmpty(store, kind)
                    XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], label)
                    conversion.hook = staged
                    store.conversionGate.clearRests()
                }
                differences = 0
                await conversion.run(nil)
                XCTAssertEqual(differences, 2, label)
                XCTAssertTrue(store.isClaimed(kind), label)
                try await assertEmpty(store, kind)
                let items = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.filter { $0.whole == true }
                XCTAssertEqual(items.count, 1, label)
                let folders = try fm.contentsOfDirectory(at: notMoved(store, kind), includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(kind.displayName + " ") }
                XCTAssertEqual(folders.map(\.lastPathComponent), items.map(\.folder), label)
                let folder = try XCTUnwrap(folders.first)
                let move = PersonalConversion(database: store, library: store.phone.library)
                XCTAssertEqual(try move.readOnly(folder.appendingPathComponent("Rows.sqlite")) {
                    try everything.stamp(in: $0, exported: true)
                }, old, label)
                XCTAssertEqual(try store.read { try everything.stamp(in: $0) }, old, label)
                let archives = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".lamp") }
                XCTAssertEqual(archives.count, kind == .highlights ? 4 : 2, "\(label) \(archives)")
                if kind != .highlights {
                    let pictures = store.documentsURL.appendingPathComponent(kind == .notes ? "NoteMedia" : "WritingMedia")
                    XCTAssertTrue(fm.contentsEqual(atPath: folder.appendingPathComponent("Pictures").path, andPath: pictures.path), label)
                }
                // The server's copy of the kind comes down as to a new device.
                XCTAssertNil(try store.syncFileRecord(source: "server", path: path), label)
                XCTAssertNotNil(try store.syncFileRecord(source: "server", path: other), label)
            }
        }
    }

    /// Two failures end a kind only if a comparison found both.
    func testOnlyComparisonsSetAnythingAside() async throws {
        let failures: [Error] = [GRDB.DatabaseError(resultCode: .SQLITE_BUSY), GRDB.DatabaseError(resultCode: .SQLITE_IOERR),
                                 GRDB.DatabaseError(resultCode: .SQLITE_FULL), CocoaError(.fileWriteOutOfSpace), CancellationError(), Killed()]
        for failure in failures {
            let store = try personal()
            var conversion = job(store, .notes)
            var attempts = 0, differed = 0
            conversion.hook = { step in
                if step == .differed { differed += 1 }
                guard step == .personalStaged else { return }
                attempts += 1
                if attempts == 1 { try self.tamper(store, .notes) } else { throw failure }
            }
            for _ in 0..<3 {
                store.conversionGate.clearRests()
                await conversion.run(nil)
                XCTAssertFalse(store.isClaimed(.notes), "\(failure)")
            }
            XCTAssertEqual(differed, 1, "\(failure)")
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], "\(failure)")
            conversion.hook = { _ in }
            store.conversionGate.clearRests()
            await conversion.run(nil)
            try await verify(store, kind: .notes)
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], "\(failure)")
        }
    }

    func testADifferenceFoundWhileRowsMovedDoesNotCount() async throws {
        for moved in ["store", "library"] {
            let store = try personal()
            var conversion = job(store, .notes)
            conversion.hook = { step in
                XCTAssertNotEqual(step, .differed, moved)
                guard step == .personalStaged else { return }
                try self.tamper(store, .notes)
                if moved == "store" {
                    try store.write { try LampPersonalLedgerStore.recordDeletion($0, .note, "late", at: 55) }
                } else {
                    let file = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
                    let other = file.appendingPathExtension("original")
                    try self.fm.moveItem(at: file, to: other)
                    try self.fm.copyItem(at: other, to: file)
                }
            }
            await conversion.run(nil)
            XCTAssertFalse(store.isClaimed(.notes), moved)
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], moved)
        }
    }

    /// Whatever a footnote or summary was, core reads plain text from it. So
    /// the writing moves, is named, and is in the backup as it was.
    func testAWritingWhoseFormChangesMovesAndIsNamed() async throws {
        let first = #"{"id":"1","content":"First"}"#
        let cases: [(column: String, json: String, named: Bool)] = [
            ("summary_json", #"{"text":"Read John."}"#, false),
            ("summary_json", #""Read John.""#, false),
            ("summary_json", #"{"text":"Read John.","annotations":[]}"#, true),
            ("summary_json", #"{"text":"Read John.","source":"A. Reader"}"#, true),
            ("summary_json", #"{"text":"Read John.","annotations":[{"type":"link","start":0,"end":4,"data":{"url":"https://example.invalid"}}]}"#, true),
            ("summary_json", #"{"text":"Read John.","more":{"deep":[{"x":null}]}}"#, true),
            ("summary_json", #"{"text":7}"#, true),
            ("summary_json", "[1, 2]", true),
            ("summary_json", "Not JSON", true),
            ("footnotes_json", "[]", false),
            ("footnotes_json", #""First""#, false),
            ("footnotes_json", "[\(first)]", true),
            ("footnotes_json", "[\(first),{\"id\":\"2\",\"content\":\"Second\"}]", true),
            ("footnotes_json", #"[{"id":"source","content":"First"}]"#, true),
            ("footnotes_json", "[{\"id\":\"Cafe\u{301}\",\"content\":\"First\"}]", true),
            ("footnotes_json", #"[{"id":"1","content":{"text":"First","source":"A. Reader"}}]"#, true),
            ("footnotes_json", #"[{"id":"1","content":"First","more":[{"deep":true}]}]"#, true),
            ("footnotes_json", #"{"1":"First"}"#, true),
            ("footnotes_json", "Not JSON", true)
        ]
        for (column, json, named) in cases {
            for body in ["Read.[^1][^Café]", "Read.[^1]\n[^1]: First"] {
                let label = "\(column) \(json) \(body)"
                let store = try personal()
                try store.write {
                    try $0.execute(sql: "UPDATE devotional_entries SET content_json = ?, \(column) = ? WHERE id = 'evening'", arguments: [body, json])
                }
                let conversion = job(store, .devotional)
                await conversion.run(nil)
                XCTAssertTrue(store.isClaimed(.devotional), label)
                let ids = try await store.phone.library.heldWritingIDs()
                XCTAssertEqual(ids.count, 3, label)
                XCTAssertTrue(ids.contains("evening"), label)
                let saved = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults))
                XCTAssertEqual(saved.items.map(\.name), [], label)
                XCTAssertEqual(saved.form?.names, named ? ["Evening"] : nil, label)
                guard let form = saved.form else { continue }
                // The folder Settings names has the field to the byte.
                let folder = try store.setAsideParent().appendingPathComponent(form.folder)
                let kept = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "lamp" }.compactMap { file in
                    let db = store.documentsURL.appendingPathComponent(UUID().uuidString)
                    try LampZlib.decompress(fileAt: file, to: db, maximumBytes: LampZlib.largestModule)
                    return try PersonalConversion(database: store, library: store.phone.library).readOnly(db) {
                        try Data.fetchOne($0, sql: "SELECT CAST(\(column) AS BLOB) FROM devotional_entries WHERE id = 'evening'")
                    }
                }
                XCTAssertEqual(kept, [Data(json.utf8)], label)
            }
        }
    }

    /// Pictures in the folders of what is moving that this conversion didn't
    /// put there: a good copy of one, and one that nothing mentions.
    func testTakingBackHalfAMoveLeavesPicturesItDidNotPut() async throws {
        for kind in [ModuleType.notes, .devotional] {
            for end in ["retry", "difference", "aside"] {
                let label = "\(kind) \(end)"
                let store = try personal()
                let folder = try conflictPictures(store, kind: kind, listPhoto: true).library
                if kind == .devotional {
                    _ = try store.saveNewDevotionalEntry(DevotionalEntry(id: "noon", moduleId: "journal", title: "Noon", content: "Rest."))
                } else {
                    // Notes move only the pictures they list.
                    try store.write { try $0.execute(sql: """
                        UPDATE note_entries SET media_json = '[{"id":"photo","type":"image","filename":"photo.png","mimeType":"image/png"}]'
                        WHERE module_id = 'notes' AND verse_id = 1001001
                        """) }
                }
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let theirs = ["remote.png": Data([1]), "beside.png": Data([7])]
                for (name, bytes) in theirs { try bytes.write(to: folder.appendingPathComponent(name)) }
                func check(_ place: String) {
                    for (name, bytes) in theirs {
                        XCTAssertEqual(try? Data(contentsOf: folder.appendingPathComponent(name)), bytes, "\(label) \(name) \(place)")
                    }
                }
                var conversion = job(store, kind), stopped = false
                conversion.hook = { step in
                    check("\(step)")
                    guard step == .personalStaged, !stopped else { return }
                    stopped = true
                    guard end == "difference" else { throw Killed() }
                    try self.writeLibrary(store.phone.library) {
                        try $0.execute(sql: kind == .notes ? "UPDATE personal_notes SET content = 'Different' WHERE module_id = 'group'"
                                                           : "UPDATE personal_devotionals SET title = 'Different' WHERE id = 'noon'")
                    }
                }
                await conversion.run(nil)
                store.conversionGate.clearRests()
                if end == "aside" {
                    XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("photo.png").path), label)
                    try await conversion.setStoreAside()
                    XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("photo.png").path), label)
                } else {
                    if end == "retry" { await conversion.run(nil) }
                    XCTAssertTrue(store.isClaimed(kind), label)
                    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("photo.png")), Data([2]), label)
                    let saved = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults))
                    XCTAssertEqual(saved.items.count, end == "difference" ? 1 : 0, label)
                }
                check("after")
            }
        }
    }

    /// What the first attempt found was of rows that have changed since.
    func testASaveBetweenAttemptsStartsThemAgain() async throws {
        for kind in PersonalConversionPreflight.kinds {
            for turn in [1, 2] {
                let label = "\(kind) \(turn)"
                let store = try personal()
                var conversion = job(store, kind), differed = 0
                conversion.hook = { step in
                    if step == .personalStaged {
                        // The second is one no row accounts for.
                        if differed == 0 { try self.tamper(store, kind) } else {
                            let item = PersonalConversionPreflight.ledgerKinds(kind)[0].rawValue
                            try self.writeLibrary(store.phone.library) {
                                try $0.execute(sql: "INSERT OR REPLACE INTO personal_sync_ledger (kind, item_key, deleted_at) VALUES (?, 'extra', 42)",
                                               arguments: [item])
                            }
                        }
                    }
                    guard step == .differed else { return }
                    differed += 1
                    guard differed == turn else { return }
                    switch kind {
                    case .notes: try store.saveImportedNoteEntry(NoteEntry(moduleId: "group", verseId: 1_001_009, content: "Since."))
                    case .devotional:
                        _ = try store.saveNewDevotionalEntry(DevotionalEntry(id: "since", moduleId: "journal", title: "Since", content: "Since."))
                    default: try store.saveHighlightSet(HighlightSet(id: "since", moduleId: "empty", name: "Since", translationId: "OTHER"))
                    }
                }
                await conversion.run(nil)
                XCTAssertEqual(differed, turn, label)
                XCTAssertFalse(store.isClaimed(kind), label)
                XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], label)
            }
        }
    }

    func testMalformedConflictMediaRefusesOnlyItsWritingModule() async throws {
        let store = try personal()
        try writingConflict(store)
        // Corrupt the stash after import so the archive writer sees the
        // missing filename, past the phone's input media checks.
        func damage(_ library: LampLibrary) throws {
            try writeLibrary(library) {
                try $0.execute(sql: """
                    UPDATE sync_conflicts SET payload_json = json_set(payload_json, '$.mediaJSON', '[{}]')
                    WHERE kind = 'devotional' AND id = 'evening'
                    """)
                XCTAssertEqual($0.changesCount, 1)
            }
        }
        let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
        let reports = try PersonalConversionPreflight.read(reader, source: nil)
        var dry = PersonalConversionDryRun(database: reader, reports: reports, temporaryDirectory: store.documentsURL)
        dry.afterStage = { kind, root in
            if kind == .devotional { try damage(LampLibrary(rootURL: root)) }
        }
        let results = await dry.run { _ in }
        XCTAssertEqual(Set(results.map(\.kind)), [.notes, .devotional, .highlights])
        for report in results {
            if report.kind == .devotional {
                let journal = try XCTUnwrap(report.modules.first { $0.id == "journal" })
                XCTAssertEqual(journal.result.differences, [.conflictCopy: 1, .refused: 1])
                XCTAssertEqual(report.total.differences, journal.result.differences)
            } else {
                XCTAssertEqual(report.total.differences, [:])
            }
        }

        var blocked: [LibraryConversionPreflight.LogLine] = []
        var differed = false
        var conversion = job(store, .devotional)
        conversion.kinds = [.devotional, .notes, .highlights]
        conversion.hook = { step in
            if step == .differed { differed = true }
            if step == .staged("journal"), !differed { try damage(store.phone.library) }
        }
        conversion.logBlocker = { blocked.append($0) }
        await conversion.run(nil)
        // The conflict is saved, and the writing it was about moves.
        XCTAssertEqual(store.claimedKinds, [.devotional, .notes, .highlights])
        XCTAssertEqual(blocked.compactMap(\.moduleID), ["journal"])
        let fields = try XCTUnwrap(blocked.first).publicText.split(separator: " ")
        XCTAssertTrue(fields.contains("conflictCopy=1"))
        XCTAssertTrue(fields.contains("refused=1"))
        let ids = try await store.phone.library.heldWritingIDs()
        XCTAssertTrue(ids.contains("evening"))
        let left = try await store.phone.library.pendingSyncConflicts(kind: .devotional)
        XCTAssertEqual(left.map(\.itemKey), [])
        XCTAssertEqual(try kept(conversion, .devotional).items.count, 1)
    }

    func testWritingConflictMovesWithoutItsForm() async throws {
        let rich = DevotionalAnnotatedText(text: "Read.", annotations: [.init(type: .emphasis, start: 0, end: 4)])
        let cases: [(String, String, (inout Devotional) -> Void)] = [
            ("richSummary", "summary_json", { $0.summary = .annotated(rich) }),
            ("flattenedFootnotes", "footnotes_json", { $0.footnotes = [.init(id: "1", content: .plain("Read."))] }),
            ("flattenedFootnotes", "footnotes_json", { $0.footnotes = [.init(id: "1", content: .annotated(rich))] })
        ]
        func journal(_ store: ModuleDatabase) async throws -> PersonalConversionDryRun.Result {
            let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
            let reports = try PersonalConversionPreflight.read(reader, source: nil).filter { $0.kind == .devotional }
            let dry = PersonalConversionDryRun(database: reader, reports: reports, temporaryDirectory: store.documentsURL)
            let results = await dry.run { _ in }
            return try XCTUnwrap(results.first?.modules.first { $0.id == "journal" }?.result)
        }
        for (field, column, change) in cases {
            let store = try personal()
            let held = try await journal(store)
            try writingConflict(store, change: change)
            let pending = try await journal(store)
            XCTAssertEqual(pending.trimmed, held.trimmed, field)
            XCTAssertEqual(pending.unwrapped, held.unwrapped, field)
            XCTAssertEqual(pending.searchTextChanged, held.searchTextChanged, field)
            XCTAssertEqual(pending.markdownFootnotes, held.markdownFootnotes, field)
            XCTAssertEqual(pending.flattenedFootnotes, held.flattenedFootnotes, field)
            XCTAssertEqual(pending.richSummary, held.richSummary, field)
            try await conflictMoved(store, "\(field) \(column)")
        }
    }

    /// No column that core has no place for keeps a writing out, whether it is
    /// the store's own or a conflict's copy that has something in it.
    func testPopulatedColumnsCoreLacksMove() async throws {
        let values = ["related_ids": "'other'", "series_id": "'different'", "record_change_tag": "'tag'",
                      "subscription_id": "'subscription'", "is_read_only": "1"]
        XCTAssertEqual(Set(values.keys), Set(PersonalConversionDryRun.notKept.keys))
        for (column, value) in values {
            let store = try personal()
            try store.write { try $0.execute(sql: "UPDATE devotional_entries SET \(column) = \(value) WHERE id = 'evening'") }
            let isSeen = ["related_ids", "series_id"].contains(column)
            try await convertedWithForm(store, naming: isSeen ? ["Evening"] : [], column)
            guard isSeen else { continue }
            let other = try personal()
            try writingConflict(other) {
                if column == "related_ids" { $0.relatedDevotionals = ["other"] }
                if column == "series_id" { $0.meta.series = .init(id: "different", name: "Series", order: 1) }
            }
            try await conflictMoved(other, column)
        }
    }

    private func doubleMark(in store: ModuleDatabase) throws {
        try store.write {
            try $0.execute(sql: """
                INSERT INTO highlights (set_id, ref, sc, ec, style, color)
                SELECT set_id, ref, sc, ec, style, color FROM highlights WHERE set_id = 'verbs'
                """)
            XCTAssertEqual($0.changesCount, 2)
        }
    }

    func testADoubledMarkMovesAsOne() async throws {
        let store = try personal()
        try doubleMark(in: store)
        // To core no colour and an empty one are the same.
        try store.write {
            try $0.execute(sql: """
                INSERT INTO highlights (set_id, ref, sc, ec, style, color)
                SELECT set_id, ref, sc, ec, style, '' FROM highlights WHERE set_id = 'verbs' AND color IS NULL LIMIT 1
                """)
        }
        let conversion = job(store, .highlights)
        await conversion.run(nil)
        // As many in the library as without the doubles.
        try await verify(store, kind: .highlights)
        let saved = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults))
        XCTAssertEqual(saved.items.map(\.name), [])
        XCTAssertEqual(saved.changed, [])
    }

    /// With a double of it or without, and with one like it still there.
    func testAMarkTheLibraryLacksStillFails() async throws {
        for (double, like) in [(false, nil), (true, nil), (true, "color = 'FF0000'"), (true, "style = 2"),
                               (true, "ec = 11"), (true, "sc = 6"), (true, "ref = \(UserModulesFixture.verse + 1)")] {
            let store = try personal()
            if double { try doubleMark(in: store) }
            if let like {
                try store.saveHighlight(HighlightEntry(setId: "verbs", ref: UserModulesFixture.verse, sc: 7, ec: 10, color: .yellow))
                // The first of them, as that is the one kept of several alike.
                try store.write {
                    try $0.execute(sql: """
                        UPDATE highlights SET \(like) WHERE id = (SELECT MIN(id) FROM highlights WHERE set_id = 'verbs' AND sc = 7 AND ec = 10)
                        """)
                }
            }
            try await refusal(store, .highlights, fields: ["item=1"]) {
                $0.hook = { step in
                    guard step == .personalStaged else { return }
                    try self.writeLibrary(store.phone.library) {
                        try $0.execute(sql: """
                            DELETE FROM highlights WHERE set_id = 'verbs' AND ref = ? AND sc = 7 AND ec = 10 AND style = 0 AND color = 'FFCC00'
                            """, arguments: [UserModulesFixture.verse])
                    }
                }
            }
        }
    }

    func testNoteConflictLostColumnsRefuse() async throws {
        let cases: [(String, (inout NoteEntry) -> Void)] = [
            ("record_change_tag", { $0.recordChangeTag = "tag" }),
            ("footnotes_json", { $0.footnotesJson = #"[{"id":"1","content":{"text":"Words","annotations":[{}]}}]"# }),
            ("verse_refs_json", { $0.verseRefsJson = #"[43001001,"other"]"# })
        ]
        for (column, change) in cases {
            let store = try personal()
            try addConflict(store, change: change)
            if column == "record_change_tag" {
                // A token of CloudKit's, with none of the person's words.
                await job(store, .notes).run(nil)
                try await verify(store, kind: .notes)
                let pending = try await store.phone.library.pendingSyncConflicts(kind: .note)
                XCTAssertEqual(pending.count, 1)
                continue
            }
            let message = try await refusal(store, .notes)
            XCTAssertTrue(message.contains(" columns=\(column)"), message)
        }
    }

    func testNoteConflictIntroductionTitleSubstitutionRefuses() async throws {
        let store = try personal()
        try store.saveImportedNoteEntry(NoteEntry(id: "personal-notes:1001000", moduleId: "notes", verseId: 1_001_000,
                                                  title: "My heading", content: "Heading text.", lastModified: 123))
        try addConflict(store, verse: 1_001_000) { $0.title = "Introduction" }
        try await refusal(store, .notes, fields: ["conflictCopy=1", "columns=search_text,title"])
    }

    func testEditedStashPayloadCountsOnceAndNamesColumns() async throws {
        let store = try personal()
        try addConflict(store)
        let message = try await refusal(store, .notes, fields: ["conflictCopy=1", "columns=content,media_json,search_text"]) {
            $0.hook = { step in
                guard step == .personalStaged else { return }
                try self.writeLibrary(store.phone.library) {
                    try $0.execute(sql: """
                        UPDATE sync_conflicts SET payload_json = json_set(payload_json, '$.content', 'Private words',
                                                                          '$.mediaJSON', '[]')
                        """)
                }
            }
        }
        XCTAssertFalse(message.contains("Private words"))
    }

    func testSwappedStashKeyAtSameCountRefuses() async throws {
        let store = try personal()
        try addConflict(store)
        try await refusal(store, .notes, fields: ["conflictCopy=1", "conflicts=2"]) {
            $0.hook = { step in
                guard step == .personalStaged else { return }
                try self.writeLibrary(store.phone.library) {
                    try $0.execute(sql: "UPDATE sync_conflicts SET id = 'personal-notes:1001003'")
                }
            }
        }
    }

    func testAConflictCopyOfAnotherVerseIsSetAside() async throws {
        let store = try personal()
        try addConflict(store) {
            $0.verseId = 1_001_002
            $0.id = "personal-notes:1001002"
        }
        try await refusal(store, .notes)
    }

    func testWritingAlreadyMatchingRefusesByName() async throws {
        let store = try personal()
        let local = try XCTUnwrap(store.getDevotionalEntry(id: "evening")?.toDevotional())
        try writingConflict(store) { $0 = local }
        try await refusal(store, .devotional, fields: ["alreadyMatching=1", "conflictCopy=1"])
    }

    func testWrongStashOwnerCountsConflictCopy() async throws {
        let store = try personal()
        try addConflict(store)
        try await refusal(store, .notes) { job in
            job.hook = { step in
                guard step == .personalStaged else { return }
                try self.writeLibrary(store.phone.library) {
                    try $0.execute(sql: "UPDATE sync_conflicts SET payload_json = json_set(payload_json, '$.moduleID', 'group')")
                }
            }
        }
    }

    func testAlreadyMatchingRefusesUntilCleared() async throws {
        let store = try personal()
        let local = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:1001001"))
        try addConflict(store) { $0 = local }
        try await refusal(store, .notes, fields: ["alreadyMatching=1", "conflictCopy=1"], ends: false)
        try store.replacePendingModuleConflicts(moduleId: "notes", type: .notes, conflicts: [NoteConflict](), key: { $0.id })
        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .notes).run(nil)
        try await verify(reopened, kind: .notes)
    }

    func testAConflictCopyOfAnotherWritingIsSetAside() async throws {
        let store = try personal()
        try writingConflict(store) { $0.meta.id = "missing" }
        try await refusal(store, .devotional)

        let other = try personal()
        let local = try XCTUnwrap(other.getDevotionalEntry(id: "Café")?.toDevotional())
        let cloud = try XCTUnwrap(other.getDevotionalEntry(id: "evening")?.toDevotional())
        try other.replacePendingModuleConflicts(
            moduleId: "writing", type: .devotional,
            conflicts: [DevotionalConflict(id: local.id, localEntry: local, cloudEntry: cloud)], key: { $0.id }
        )
        try await refusal(other, .devotional)
    }

    func testUndatedConflictAcceptsOnlyWriterSuppliedDates() async throws {
        let store = try personal()
        try writingConflict(store) {
            $0.meta.created = 0
            $0.meta.lastModified = nil
        }
        await job(store, .devotional).run(nil)
        try await verify(store, kind: .devotional)
        let id = LampSyncConflict.identifier(kind: .devotional, itemKey: "evening")
        guard case .devotional(_, let copy) = try await store.phone.library.syncConflictCopies(id: id)
        else { return XCTFail("Missing undated copy") }
        XCTAssertNil(copy.created)
        XCTAssertNil(copy.lastModified)
    }

    func testChangedOrLostConflictDatesRefuse() async throws {
        for (phone, stash) in [(123, "null"), (123, "456"), (0, "456")] {
            let store = try personal()
            try writingConflict(store) {
                $0.meta.created = phone
                $0.meta.lastModified = phone
            }
            try await refusal(store, .devotional, fields: ["conflictCopy=1", "columns=created,last_modified"]) {
                $0.hook = { step in
                    guard step == .personalStaged else { return }
                    try self.writeLibrary(store.phone.library) {
                        try $0.execute(sql: """
                            UPDATE sync_conflicts SET payload_json =
                                json_set(payload_json, '$.created', \(stash), '$.lastModified', \(stash))
                            """)
                    }
                }
            }
        }
    }

    func testWritingMarkdownOnlyPictureIsCopiedAndItsAddedMetadataDiffers() async throws {
        let store = try personal()
        let folders = try conflictPictures(store, kind: .devotional)
        var differed = false
        try await refusal(store, .devotional, fields: ["conflictCopy=1", "picture=0", "columns=media_json"]) {
            $0.hook = { step in
                if step == .differed { differed = true }
                if step == .personalStaged, !differed {
                    XCTAssertEqual(try Data(contentsOf: folders.library.appendingPathComponent("photo.png")), Data([2]))
                }
            }
        }
    }

    private func conflictPictures(
        _ store: ModuleDatabase, kind: ModuleType, listPhoto: Bool = false
    ) throws -> (phone: URL, library: URL) {
        let image = DevotionalMediaReference(id: "remote", type: .image, filename: "remote.png", mimeType: "image/png")
        let notes = kind == .notes
        let owner = notes ? "1001001" : "evening"
        let text = "Other copy. ![Map](media/remote) ![Photo](lamp-media://\(owner)/photo.png)"
        if notes {
            let local = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:1001001"))
            var cloud = local
            cloud.content = text
            cloud.mediaJson = StoredJSON.string([image])
            try store.replacePendingModuleConflicts(
                moduleId: "notes", type: kind,
                conflicts: [NoteConflict(id: owner, verseId: local.verseId, localEntry: local, cloudEntry: cloud)],
                key: { $0.id }
            )
        } else {
            let photo = DevotionalMediaReference(id: "lamp-media://evening/photo.png", type: .image,
                                                 filename: "photo.png", mimeType: "image/png")
            try writingConflict(store) {
                $0.markdownContent = text
                $0.media = listPhoto ? [image, photo] : [image]
            }
        }
        let phone = store.documentsURL.appendingPathComponent(notes ? "NoteMedia/notes/1001001" : "WritingMedia/journal/evening")
        let root = store.phone.library.rootURL
        let library = root.appendingPathComponent(notes ? "Media/Notes/1001001" : "Media/Devotionals/evening")
        try fm.createDirectory(at: phone, withIntermediateDirectories: true)
        try Data([1]).write(to: phone.appendingPathComponent("remote.png"))
        try Data([2]).write(to: phone.appendingPathComponent("photo.png"))
        return (phone, library)
    }

    func testDamagedLocalPictureUsesPublishedDestinationOrSetsItsWritingAside() async throws {
        enum Destination { case absent, damaged, published }
        let stops: [Step?] = [nil, .keptFile("map.png"), .discardedFile("map.png"), .differed]
        for (state, stop) in [(Destination.absent, nil), (.published, nil), (.published, .personalStaged)] + stops.map({ (.damaged, $0) }) {
            let label = "\(state) \(String(describing: stop))"
            let (store, server, pass) = try await UserModulesFixture.agreedPersonal(in: self, claimingWriting: true)
            let path = "WritingMedia/writing/Café/map.png"
            let local = store.documentsURL.appendingPathComponent(path)
            let original = try Data(contentsOf: local)
            let target = store.phone.library.rootURL.appendingPathComponent("Media/Devotionals/Café/map.png")
            if state != .absent {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (state == .published ? original : Data([9])).write(to: target)
            }
            let damaged = Data([0])
            try damaged.write(to: local)
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            var conversion = job(store, .devotional)
            var lines: [LibraryConversionPreflight.LogLine] = []
            conversion.logMedia = { lines.append($0) }
            conversion.logBlocker = { lines.append($0) }
            if let stop {
                conversion.hook = { if $0 == stop { throw Killed() } }
                await conversion.synced(source: UserModulesFixture.source, storage: pass.storage, manifest: manifest)
                XCTAssertFalse(store.isClaimed(.devotional), label)
                XCTAssertEqual(fm.fileExists(atPath: target.path), stop == .keptFile("map.png") || state == .published, label)
                conversion.hook = { _ in }
                store.conversionGate.clearRests()
            }
            await conversion.synced(source: UserModulesFixture.source, storage: pass.storage, manifest: manifest)
            XCTAssertTrue(store.isClaimed(.devotional), "\(label) \(lines)")
            XCTAssertTrue(lines.contains { $0.path == path && $0.publicText.contains("local bytes differ from the published copy") }, "\(label) \(lines)")
            XCTAssertEqual(try Data(contentsOf: local), damaged, label)
            let held = try await Set(store.phone.library.heldWritingIDs().map { LampExactID($0) })
            // The two spellings of Café are one folder on this volume, so both
            // writings have the damaged picture.
            let both = ["Caf\u{E9}", "Cafe\u{301}"].map { LampExactID($0) }
            XCTAssertEqual(held, Set((state == .published ? both : []) + [LampExactID("evening")]), label)
            guard state != .published else {
                XCTAssertEqual(try Data(contentsOf: target), original, label)
                continue
            }
            // Without a good copy the writing is saved, and what a pass would
            // have sent over the server's is saved and gone from the library.
            XCTAssertFalse(fm.fileExists(atPath: target.path), label)
            let kept = try kept(conversion, .devotional)
            XCTAssertEqual(kept.folders.count, state == .damaged ? 3 : 2, "\(label) \(kept.items)")
            let pictures = try kept.folders.compactMap { try? Data(contentsOf: $0.appendingPathComponent("Pictures/map.png")) }
            XCTAssertEqual(pictures, [damaged, damaged], label)
            let taken = kept.folders.compactMap { try? Data(contentsOf: $0.appendingPathComponent("map.png")) }
            XCTAssertEqual(taken, state == .damaged ? [Data([9])] : [], label)
        }
    }

    /// Another file, a folder or a link where a picture or its folder goes.
    func testWhateverHasAPicturesPlaceIsSavedAndTakenOut() async throws {
        let theirs = Data("theirs".utf8)
        for kind in [ModuleType.notes, .devotional] {
            for occupant in ["file", "folder", "link", "folderFile", "folderLink"] {
                let onFolder = occupant.hasPrefix("folder") && occupant != "folder"
                let name = onFolder ? (kind == .notes ? "1001001" : "evening") : "remote.png"
                for stop in [Step?.none, .keptFile(name), .discardedFile(name), .personalStaged] {
                    let label = "\(kind) \(occupant) \(String(describing: stop))"
                    let store = try personal()
                    let folders = try conflictPictures(store, kind: kind, listPhoto: true)
                    let place = onFolder ? folders.library : folders.library.appendingPathComponent(name)
                    try fm.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let outside = store.documentsURL.appendingPathComponent("Outside")
                    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
                    try theirs.write(to: outside.appendingPathComponent("remote.png"))
                    switch occupant {
                    case "file", "folderFile": try theirs.write(to: place)
                    case "folder":
                        try fm.createDirectory(at: place, withIntermediateDirectories: false)
                        try theirs.write(to: place.appendingPathComponent("inside"))
                    case "link": try fm.createSymbolicLink(atPath: place.path, withDestinationPath: "nowhere")
                    default: try fm.createSymbolicLink(atPath: place.path, withDestinationPath: outside.path)
                    }
                    var conversion = job(store, kind)
                    if let stop {
                        conversion.hook = { if $0 == stop { throw Killed() } }
                        await conversion.run(nil)
                        XCTAssertFalse(store.isClaimed(kind), label)
                        conversion.hook = { _ in }
                        store.conversionGate.clearRests()
                    }
                    await conversion.run(nil)
                    // Its own picture is good, so nothing is left behind.
                    try await verify(store, kind: kind)
                    XCTAssertEqual(try Data(contentsOf: folders.library.appendingPathComponent("remote.png")), Data([1]), label)
                    XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), ["remote.png"], label)
                    let kept = try kept(conversion, kind)
                    XCTAssertEqual(kept.items.map(\.name), [name], label)
                    let copy = try XCTUnwrap(kept.folders.first).appendingPathComponent(name)
                    switch occupant {
                    case "file", "folderFile": XCTAssertEqual(try Data(contentsOf: copy), theirs, label)
                    case "folder": XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("inside")), theirs, label)
                    default:
                        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: copy.path),
                                       occupant == "link" ? "nowhere" : outside.path, label)
                    }
                }
            }
        }
    }

    func testAPictureThatCannotBeSavedStaysInTheLibrary() async throws {
        let store = try personal()
        let folders = try conflictPictures(store, kind: .notes)
        try fm.createDirectory(at: folders.library, withIntermediateDirectories: true)
        let place = folders.library.appendingPathComponent("remote.png")
        try Data([9]).write(to: place)
        var conversion = job(store, .notes)
        // The copy can't be read, or reads back as something else.
        for unreadable in [true, false] {
            conversion.fileDigest = {
                let digest = try LampSyncContentRevision.digest(forFileAt: $0)
                guard $0.path.contains("Not moved") else { return digest }
                if unreadable { throw POSIXError(.EIO) }
                return digest + "0"
            }
            await conversion.run(nil)
            XCTAssertFalse(store.isClaimed(.notes))
            XCTAssertEqual(try Data(contentsOf: place), Data([9]))
            store.conversionGate.clearRests()
        }
        // Nor does one go that changed after it was saved.
        conversion.fileDigest = { try LampSyncContentRevision.digest(forFileAt: $0) }
        conversion.hook = { if $0 == .keptFile("remote.png") { try Data([8]).write(to: place) } }
        await conversion.run(nil)
        XCTAssertFalse(store.isClaimed(.notes))
        XCTAssertEqual(try Data(contentsOf: place), Data([8]))
    }

    /// Each item that uses a bad picture is saved with it, in one go, and the
    /// module's others move.
    func testItemsSharingADamagedPictureAreSetAsideTogether() async throws {
        let store = try personal(), verse = UserModulesFixture.verse
        let image = DevotionalMediaReference(id: "map", type: .image, filename: "shared.png", mimeType: "image/png")
        for (offset, media) in [(3, [image]), (4, [image]), (5, [])] {
            var note = NoteEntry(id: "group:\(verse + offset)", moduleId: "group", verseId: verse + offset, content: "Note \(offset).")
            if !media.isEmpty { note.mediaJson = StoredJSON.string(media) }
            try store.saveImportedNoteEntry(note)
        }
        let folder = store.documentsURL.appendingPathComponent("NoteMedia/group")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([0]).write(to: folder.appendingPathComponent("shared.png"))
        let target = store.phone.library.rootURL
            .appendingPathComponent("Media/Notes/\(LampLibrary.noteModuleMediaOwnerID("group"))/shared.png")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([9]).write(to: target)
        let source = UserModulesFixture.source
        let path = try NoteMedia.remotePath(filename: "shared.png", moduleId: "group", verseId: verse)
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files[path] = .init(uploadedDigest: LampSyncContentRevision.digest(for: Data([1])))
        try store.saveLibraryRecords(records, source: source)
        let conversion = job(store, .notes)
        await conversion.synced(source: source, storage: LibraryServerStorage(server: LibraryServer()), manifest: .init())
        XCTAssertTrue(store.isClaimed(.notes))
        XCTAssertFalse(fm.fileExists(atPath: target.path))
        let kept = try kept(conversion, .notes)
        XCTAssertEqual(kept.items.count, 3, "\(kept.items)")
        for offset in 3...5 {
            let notes = try await store.phone.library.verseNotes(reference: verse + offset, moduleID: "group")
            XCTAssertEqual(notes.map(\.content), offset == 5 ? ["Note 5."] : [])
        }
        let copies = kept.folders.compactMap { try? Data(contentsOf: $0.appendingPathComponent("Pictures/shared.png")) }
        XCTAssertEqual(copies, [Data([0]), Data([0])])
    }

    /// The server can list a picture of a writing whose ID one in another
    /// module has. They share a folder in the library, and the picture the
    /// moved writing has there isn't taken away for the server's.
    func testAPictureOfAnotherItemsIsNotTakenOut() async throws {
        let store = try personal()
        let folders = try conflictPictures(store, kind: .devotional, listPhoto: true)
        let library = store.phone.library
        try fm.createDirectory(at: folders.library, withIntermediateDirectories: true)
        let target = folders.library.appendingPathComponent("remote.png")
        try Data([1]).write(to: target)
        let move = PersonalConversion(database: store, library: library)
        var manifest = LampSyncLibraryManifest()
        let path = "WritingMedia/\(WritingCollection.id)/evening/remote.png"
        manifest = try manifest.recordingWrite(path, revision: "1", replacing: nil, at: 1)
        let server = LibraryConversion.Server(source: UserModulesFixture.source, storage: LibraryServerStorage(server: LibraryServer()),
                                              manifest: manifest)
        var records = LampSyncFileRecords()
        records.sources[server.source, default: .init()].files[path] = .init(uploadedDigest: "another")
        var taken = [URL]()
        try move.keepPublishedPictures(server, records: records, placed: [.init(target)]) { taken.append($0) }
        XCTAssertEqual(taken, [])
        XCTAssertEqual(try Data(contentsOf: target), Data([1]))
        // With nobody's there, it must not go to the server over the good copy.
        try move.keepPublishedPictures(server, records: records, placed: []) { taken.append($0); try fm.removeItem(at: $0) }
        XCTAssertEqual(taken, [target])
        XCTAssertFalse(fm.fileExists(atPath: target.path))
        // The conversion says whose pictures it moved.
        try store.saveLibraryRecords(records, source: server.source)
        let conversion = job(store, .devotional)
        await conversion.synced(source: server.source, storage: server.storage, manifest: manifest)
        XCTAssertTrue(store.isClaimed(.devotional))
        XCTAssertEqual(try Data(contentsOf: target), Data([1]))
        XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [])
    }

    /// One conflict the app can't read, or whose pictures it can't name, is
    /// saved as it was. What it is about and every other conflict moves.
    /// Which copy moves depends on it and its own key, never on another's or
    /// on which was read first.
    func testAConflictMovesOrIsSetAsideByItsOwnKey() async throws {
        enum Copy: String, CaseIterable { case own, older, others, elsewhere, withNUL, media, broken, empty }
        for kind in [ModuleType.notes, .devotional] {
            for (first, second) in Copy.allCases.flatMap({ one in Copy.allCases.map { (one, $0) } }) {
                let label = "\(kind) \(first) \(second)"
                let store = try personal(), verse = UserModulesFixture.verse
                let module = kind == .notes ? "notes" : "journal"
                let keys = kind == .notes ? [String(verse), String(verse + 2)] : ["evening", "noon"]
                let copies = Array(zip(keys, [first, second]))
                if kind == .notes {
                    let conflicts = try copies.map { key, copy in
                        let local = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:\(key)"))
                        var cloud = local
                        cloud.content = "Another reading of \(key)."
                        switch copy {
                        case .older: cloud.id = "notes:\(key)"
                        case .others:
                            cloud.verseId = try XCTUnwrap(Int(keys.first { $0 != key } ?? ""))
                            cloud.id = "personal-notes:\(cloud.verseId)"
                        case .elsewhere: (cloud.id, cloud.verseId) = ("personal-notes:1001099", 1_001_099)
                        case .withNUL: cloud.id += "\0x"
                        case .media: cloud.mediaJson = "[{}]"
                        default: break
                        }
                        return NoteConflict(id: key, verseId: local.verseId, localEntry: local, cloudEntry: cloud)
                    }
                    try store.replacePendingModuleConflicts(moduleId: module, type: kind, conflicts: conflicts, key: { $0.id })
                } else {
                    _ = try store.saveNewDevotionalEntry(DevotionalEntry(id: "noon", moduleId: module, title: "Noon", content: "Rest."))
                    let conflicts = try copies.map { key, copy in
                        let local = try XCTUnwrap(store.getDevotionalEntry(id: key)?.toDevotional())
                        var cloud = local
                        cloud.markdownContent = "Other words of \(key)."
                        switch copy {
                        case .others: cloud.meta.id = keys.first { $0 != key } ?? ""
                        case .elsewhere, .older: cloud.meta.id = "elsewhere"
                        case .withNUL: cloud.meta.id += "\0x"
                        case .media: cloud.markdownContent = "![Map](lamp-media://elsewhere/map.png)"
                        default: break
                        }
                        return DevotionalConflict(id: key, localEntry: local, cloudEntry: cloud)
                    }
                    try store.replacePendingModuleConflicts(moduleId: module, type: kind, conflicts: conflicts, key: { $0.id })
                }
                try store.write { db in
                    for (key, copy) in copies where copy == .broken || copy == .empty {
                        try db.execute(sql: "UPDATE sync_pending_module_conflicts SET payload = ? WHERE entry_key = ?",
                                       arguments: [Data((copy == .empty ? "{}" : "{\"broken").utf8), key])
                    }
                }
                // The verse says which note a copy is, whatever ID its file gave it.
                let moves: Set<Copy> = kind == .notes ? [.own, .older, .withNUL] : [.own]
                let aside = copies.filter { !moves.contains($0.1) }.map(\.0), moved = copies.filter { moves.contains($0.1) }.map(\.0)
                let raw = try store.read { try Row.fetchAll($0, sql: "SELECT entry_key, payload FROM sync_pending_module_conflicts") }
                let payloads = Dictionary(uniqueKeysWithValues: raw.map { ($0["entry_key"] as String, $0["payload"] as Data) })
                let conversion = job(store, kind)
                await conversion.run(nil)
                XCTAssertTrue(store.isClaimed(kind), label)
                let items = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items
                XCTAssertEqual(items.map(\.name).sorted(), aside, label)
                for item in items {
                    let copy = try notMoved(store, kind).appendingPathComponent(item.folder).appendingPathComponent("Rows.sqlite")
                    let saved = try await DatabaseQueue(path: copy.path).read { try Data.fetchAll($0, sql: "SELECT payload FROM sync_pending_module_conflicts") }
                    XCTAssertEqual(saved, [payloads[item.name]], label)
                }
                let pending = try await store.phone.library.pendingSyncConflicts(kind: kind == .notes ? .note : .devotional)
                XCTAssertEqual(pending.map(\.itemKey).sorted(), moved.map { kind == .notes ? "personal-notes:\($0)" : $0 }, label)
                XCTAssertEqual(pending.map(\.otherDevicePreview).sorted(),
                               moved.map { (kind == .notes ? "Another reading of " : "Other words of ") + $0 + "." }, label)
                // The items they are about all move.
                let held = try contents(store.phone.library.rootURL.appendingPathComponent("UserData.sqlite"))
                XCTAssertEqual(held[kind == .notes ? "personal_notes" : "personal_devotionals"]?.count,
                               try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(kind == .notes ? "note_entries" : "devotional_entries")") }, label)
            }
        }
    }

    /// Read as a C string, each of these would be another row's ID.
    func testKeysWithANULAreReadWhole() async throws {
        for kind in [ModuleType.notes, .devotional] {
            let store = try personal()
            if kind == .notes { try addConflict(store) } else { try writingConflict(store) }
            try store.write {
                try $0.execute(sql: "UPDATE sync_pending_module_conflicts SET entry_key = CAST(CAST(entry_key AS BLOB) || x'0078' AS TEXT)")
            }
            func keys(_ db: Database) throws -> [Data] {
                try Data.fetchAll(db, sql: "SELECT CAST(entry_key AS BLOB) FROM sync_pending_module_conflicts")
            }
            let whole = try store.read(keys)
            XCTAssertTrue(whole.allSatisfy { $0.contains(0) }, "\(kind)")
            let conversion = job(store, kind)
            await conversion.run(nil)
            XCTAssertTrue(store.isClaimed(kind), "\(kind)")
            let kept = try kept(conversion, kind)
            XCTAssertEqual(kept.items.count, 1, "\(kind)")
            let copy = try XCTUnwrap(kept.folders.first).appendingPathComponent("Rows.sqlite")
            let saved = try await DatabaseQueue(path: copy.path).read { try keys($0) }
            XCTAssertEqual(saved, whole, "\(kind)")
            try await verify(store, kind: kind)
        }
    }

    /// What can't be read stops the move, and what is set aside then is for the
    /// person to ask for. The kind can go whole, but for two IDs that no file
    /// could tell apart, and the store always can.
    func testARowThatCannotBeReadSetsNothingAsideByItself() async throws {
        for fault in ["date", "span", "twins"] {
            let kind: ModuleType = fault == "span" ? .highlights : .devotional, store = try personal()
            let bad = fault == "span" ? "verbs" : "journal"
            try store.write { db in
                switch fault {
                case "date":
                    try db.execute(sql: "UPDATE devotional_entries SET created = NULL WHERE id = 'evening'")
                case "span":
                    try db.execute(sql: "UPDATE highlights SET sc = 3, ec = 3 WHERE set_id IN (SELECT id FROM highlight_sets WHERE module_id = 'verbs')")
                default:
                    let columns = try db.columns(in: "devotional_entries").map(\.name).filter { $0 != "id" }.joined(separator: ", ")
                    try db.execute(sql: """
                        INSERT INTO devotional_entries (id, \(columns))
                        SELECT CAST(CAST(id AS BLOB) || x'0078' AS TEXT), \(columns) FROM devotional_entries WHERE id = 'evening'
                        """)
                }
                XCTAssertGreaterThan(db.changesCount, 0, fault)
            }
            _ = try await store.phone.library.editableModules()
            let root = store.phone.library.rootURL, userData = root.appendingPathComponent("UserData.sqlite")
            let aside = store.documentsURL.appendingPathComponent("Set Aside")
            func state() throws -> [[String: [String]]] {
                func files(_ folder: URL) throws -> [String: [String]] {
                    guard try PathKind(at: folder) == .folder else { return [:] }
                    return try tree(folder).mapValues { [LibrarySyncPass.digest($0)] }
                }
                var rows = try contents(userData)
                // Only counts what has changed.
                rows["personal_revisions"] = nil
                return try [rows, contents(store.fileURL), files(aside)] + ["Modules", "Databases", "Media"].map { try files(root.appendingPathComponent($0)) }
            }
            let before = try state()
            var conversion = job(store, kind)
            for _ in 0..<2 {
                await conversion.run(nil)
                XCTAssertFalse(store.isClaimed(kind), fault)
                XCTAssertEqual(try state(), before, fault)
                XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], fault)
                store.conversionGate.clearRests()
            }

            // The kind whole, as it goes when the library has some of its own.
            // Nothing is staged now, and the note would take this for the move's.
            try fm.removeItem(at: conversion.noteURL)
            try writeLibrary(store.phone.library) {
                try LampPersonalLedgerStore.recordDeletion($0, kind == .highlights ? .highlightSet : .devotional, "theirs", at: 42)
            }
            let rows = try UserModulesInventoryTests.rows(of: kind, in: store.fileURL)
            XCTAssertFalse(rows.isEmpty)
            await conversion.run(nil)
            XCTAssertEqual(store.isClaimed(kind), fault != "twins", fault)
            XCTAssertEqual(try UserModulesInventoryTests.rows(of: kind, in: store.fileURL), rows, fault)
            if fault == "twins" {
                XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [])
                try await conversion.setStoreAside()
                let folder = try XCTUnwrap(store.setAsideFolder)
                XCTAssertEqual(try UserModulesInventoryTests.rows(of: kind, in: folder.appendingPathComponent(store.fileURL.lastPathComponent)), rows)
                conversion.kinds = LibraryConversion.productionKinds(in: [:])
                await conversion.run(nil)
                XCTAssertEqual(store.claimedKinds, Set(ModuleType.allCases))
                continue
            }
            let kept = try kept(conversion, kind)
            XCTAssertEqual(kept.items.map(\.whole), [true], fault)
            let copy = try XCTUnwrap(kept.folders.first)
            XCTAssertEqual(try UserModulesInventoryTests.rows(of: kind, in: copy.appendingPathComponent("Rows.sqlite")), rows, fault)
            let modules = try store.read { try String.fetchAll($0, sql: "SELECT id FROM modules WHERE type = ?", arguments: [kind.rawValue]) }
            XCTAssertTrue(modules.contains(bad) && modules.count > 1, fault)
            let archives = try fm.contentsOfDirectory(atPath: copy.path).filter { $0.hasSuffix(".lamp") }
            XCTAssertEqual(Set(archives), Set(modules.filter { $0 != bad }.map { $0 + ".lamp" }), fault)
        }
    }

    /// The device's file manager, saying once that a file isn't there.
    private final class FailedLook: FileManager, @unchecked Sendable {
        static let place = OSAllocatedUnfairLock<String?>(initialState: nil)

        override func fileExists(atPath path: String) -> Bool {
            let fails = Self.place.withLock { place in
                guard let end = place, path.hasSuffix(end) else { return false }
                place = nil
                return true
            }
            return !fails && super.fileExists(atPath: path)
        }
    }

    /// Core exports with the shared file manager, and says a picture is
    /// missing also when it couldn't look. That is no difference.
    func testAPictureCoreCouldNotLookAtIsNotMissing() async throws {
        let manager = FileManager.default, own: AnyClass = try XCTUnwrap(object_getClass(manager))
        object_setClass(manager, FailedLook.self)
        defer { object_setClass(manager, own) }
        for ofConflict in [false, true] {
            let label = "ofConflict=\(ofConflict)", store = try personal()
            let end = ofConflict ? "Media/Devotionals/evening/photo.png" : "Media/Devotionals/Caf\u{e9}/map.png"
            if ofConflict { _ = try conflictPictures(store, kind: .devotional, listPhoto: true) }
            var conversion = job(store, .devotional)
            var steps: [Step] = []
            conversion.hook = { step in
                steps.append(step)
                if step == .personalStaged { FailedLook.place.withLock { $0 = end } }
            }
            await conversion.run(nil)
            XCTAssertNil(FailedLook.place.withLock { $0 }, label)
            XCTAssertFalse(store.isClaimed(.devotional), label)
            XCTAssertFalse(steps.contains(.differed), label)
            XCTAssertEqual(try PathKind(at: notMoved(store, .devotional)), .nothing, label)
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], label)
            conversion.hook = { _ in }
            store.conversionGate.clearRests()
            await conversion.run(nil)
            try await verify(store, kind: .devotional)
            XCTAssertEqual(try PathKind(at: notMoved(store, .devotional)), .nothing, label)
            XCTAssertEqual(try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items.map(\.name), [], label)
            let conflicts = try await store.phone.library.pendingSyncConflicts(kind: .devotional)
            XCTAssertEqual(conflicts.map(\.itemKey), ofConflict ? ["evening"] : [], label)
        }
    }

    /// A picture that is a link, a link beside one, and folders that are links.
    func testALinkAmongPicturesIsKeptAsALink() async throws {
        for link in ["picture", "beside", "folder", "module"] {
            let label = link
            let store = try personal()
            let folders = try conflictPictures(store, kind: .devotional, listPhoto: true)
            let outside = store.documentsURL.appendingPathComponent("Outside")
            try fm.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data([7]).write(to: outside.appendingPathComponent("secret"))
            // The writing itself names a picture that isn't there.
            try store.write {
                try $0.execute(sql: "UPDATE devotional_entries SET media_json = ? WHERE id = 'evening'", arguments: [
                    StoredJSON.string([DevotionalMediaReference(id: "gone", type: .image, filename: "gone.png", mimeType: "image/png")])
                ])
            }
            let place = switch link {
            case "picture": folders.phone.appendingPathComponent("gone.png")
            case "beside": folders.phone.appendingPathComponent("aside")
            case "folder": folders.phone
            default: folders.phone.deletingLastPathComponent()
            }
            if link == "folder" || link == "module" { try fm.removeItem(at: place) }
            let target = link == "picture" ? "nowhere" : outside.path
            try fm.createSymbolicLink(atPath: place.path, withDestinationPath: target)
            var conversion = job(store, .devotional)
            // One that leads elsewhere, or a file with that text, isn't the copy.
            for change in ["elsewhere", "file"] {
                conversion.hook = { step in
                    guard step == .beforeFlip else { return }
                    let folder = try XCTUnwrap(self.fm.contentsOfDirectory(at: self.notMoved(store, .devotional), includingPropertiesForKeys: nil).first)
                    var copy = folder.appendingPathComponent("Pictures")
                    if link == "picture" || link == "beside" { copy.appendPathComponent(place.lastPathComponent) }
                    try self.fm.removeItem(at: copy)
                    if change == "file" { try Data(target.utf8).write(to: copy) }
                    else { try self.fm.createSymbolicLink(atPath: copy.path, withDestinationPath: target + "2") }
                }
                await conversion.run(nil)
                XCTAssertFalse(store.isClaimed(.devotional), "\(label) \(change)")
                for folder in try fm.contentsOfDirectory(at: notMoved(store, .devotional), includingPropertiesForKeys: nil) {
                    try fm.removeItem(at: folder)
                }
                store.conversionGate.clearRests()
            }
            conversion.hook = { _ in }
            await conversion.run(nil)
            XCTAssertTrue(store.isClaimed(.devotional), label)
            let held = try await store.phone.library.heldWritingIDs()
            XCTAssertFalse(held.contains("evening"), label)
            XCTAssertEqual(held.count, 2, label)
            let kept = try kept(conversion, .devotional)
            XCTAssertEqual(kept.items.map(\.name), ["Evening"], label)
            var copy = try XCTUnwrap(kept.folders.first).appendingPathComponent("Pictures")
            if link == "picture" || link == "beside" {
                XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("photo.png")), Data([2]), label)
                copy.appendPathComponent(place.lastPathComponent)
            }
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: copy.path), target, label)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), ["secret"], label)
        }
    }

    func testConversionRemovesAbandonedCopiesAndObsoleteEditorCache() async throws {
        let store = try personal()
        let cache = store.documentsURL.appendingPathComponent("TipTapEditorCache")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data([1]).write(to: cache.appendingPathComponent("index.html"))
        var launch = job(store, .notes)
        launch.isSyncOff = { false }
        await launch.runAtLaunch(manager: .forPass(in: store)) {}
        XCTAssertFalse(fm.fileExists(atPath: cache.path))
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        await launch.runAtLaunch(manager: .forPass(in: store)) {}
        XCTAssertTrue(fm.fileExists(atPath: cache.path), "Only remove the old cache once")
        for folder in ["Notes/1001001", "Devotionals/Café"] {
            let dir = store.phone.library.rootURL.appendingPathComponent("Media/\(folder)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data([1]).write(to: dir.appendingPathComponent(".\(UUID()).tmp"))
            try Data([1]).write(to: dir.appendingPathComponent(".abandoned.tmp"))
            try Data([2]).write(to: dir.appendingPathComponent(".photo.png"))
            let conversion = job(store, folder.hasPrefix("Notes") ? .notes : .devotional)
            await conversion.run(nil)
            let names = try fm.contentsOfDirectory(atPath: dir.path)
            XCTAssertFalse(names.contains { $0.hasSuffix(".tmp") })
            XCTAssertTrue(names.contains(".photo.png"))
        }
    }

    func testRetryRepairsTruncatedPicturesWithoutServerRecords() async throws {
        for kind in [ModuleType.notes, .devotional] {
            let store = try personal()
            let folders = try conflictPictures(store, kind: kind, listPhoto: true)
            try fm.createDirectory(at: folders.library, withIntermediateDirectories: true)
            let target = folders.library.appendingPathComponent("remote.png")
            try Data().write(to: target)
            await job(store, kind).run(nil)
            XCTAssertTrue(store.isClaimed(kind))
            XCTAssertEqual(try Data(contentsOf: target), Data([1]))
        }
    }

    func testConflictPicturesUseMetadataAndIgnoreNoteMarkdown() async throws {
        for kind in [ModuleType.notes, .devotional] {
            let store = try personal()
            let folders = try conflictPictures(store, kind: kind, listPhoto: true)
            await job(store, kind).run(nil)
            try await verify(store, kind: kind)
            let pending = try await store.phone.library.pendingSyncConflicts(kind: .note)
                + store.phone.library.pendingSyncConflicts(kind: .devotional)
            XCTAssertEqual(pending.count, 1)
            if kind == .notes { XCTAssertFalse(fm.fileExists(atPath: folders.library.appendingPathComponent("photo.png").path)) }
            for name in kind == .notes ? ["remote.png"] : ["remote.png", "photo.png"] {
                XCTAssertEqual(try Data(contentsOf: folders.library.appendingPathComponent(name)),
                               try Data(contentsOf: folders.phone.appendingPathComponent(name)))
            }
        }
    }

    func testConflictPictureMissingOrChangedBlocksAndNamesFile() async throws {
        for kind in [ModuleType.notes, .devotional] {
            for missing in [true, false] {
                let store = try personal()
                let folders = try conflictPictures(store, kind: kind)
                let name = missing || kind == .notes ? "remote.png" : "photo.png"
                if missing { try fm.removeItem(at: folders.phone.appendingPathComponent(name)) }
                var conversion = job(store, kind)
                var blocked: [LibraryConversionPreflight.LogLine] = []
                conversion.logBlocker = { blocked.append($0) }
                conversion.hook = { step in
                    if !missing, step == .personalStaged {
                        try Data([3]).write(to: folders.library.appendingPathComponent(name))
                    }
                    if step == .differed { throw Killed() }
                }
                await conversion.run(nil)
                XCTAssertFalse(store.isClaimed(kind))
                XCTAssertEqual(blocked.compactMap(\.moduleID), [kind == .notes ? "notes" : "journal"])
                let path = kind == .notes ? "NoteMedia/notes/1001001" : "WritingMedia/journal/evening"
                XCTAssertEqual(blocked.compactMap(\.path), ["\(path)/\(name)"])
                let line = try XCTUnwrap(blocked.first?.publicText)
                XCTAssertTrue(line.contains(" picture=1 "), line)
                XCTAssertFalse(line.contains(name))
                try await assertEmpty(store, kind)
            }
        }
    }

    func testFlipRechecksServerRecordForEachPath() async throws {
        let source = UserModulesFixture.source
        let path = "Notes/notes.lamp"
        for change in ["revision", "pending", "removed", "added"] {
            let store = try personal()
            var records = LampSyncFileRecords()
            if change != "added" {
                records.sources[source, default: .init()].files[path] = .init(installedRevision: "old")
            }
            try store.saveLibraryRecords(records, source: source)
            var conversion = job(store, .notes)
            var deferred: [String] = []
            conversion.logDeferred = { deferred.append($0.publicText) }
            conversion.hook = { step in
                guard step == .beforeFlip else { return }
                switch change {
                case "pending": records.sources[source]?.files[path]?.pendingRevision = "new"
                case "removed": records.sources[source]?.files[path] = nil
                case "added": records.sources[source, default: .init()].files[path] = .init()
                default: records.sources[source]?.files[path]?.installedRevision = "new"
                }
                try store.saveLibraryRecords(records, source: source)
            }
            await conversion.synced(source: source, storage: LibraryServerStorage(server: LibraryServer()), manifest: .init())
            XCTAssertFalse(store.isClaimed(.notes), change)
            XCTAssertTrue(deferred.first?.contains("deferred: changed record ") == true, "\(change) \(deferred)")
        }
    }

    func testInstalledKindOrFoldedIDIsKeptAndTheRestConverts() async throws {
        for id in ["class", "daily"] {
            let (store, files) = try UserModulesFixture.personal(in: self)
            if id == "daily" {
                try store.saveModule(Module(id: "DAILY", type: .notes, name: "New", filePath: "DAILY.lamp", isEditable: true))
            }
            let file = store.documentsURL.appendingPathComponent(id + ".lamp")
            try XCTUnwrap(files.first { $0.0.hasSuffix("/\(id).lamp") }).1.write(to: file)
            try await store.phone.library.install(from: file)
            var installed = try await store.phone.library.installedModuleFiles()
            let bytes = try Data(contentsOf: XCTUnwrap(installed.first).fileURL)
            let conversion = job(store, .notes)
            await conversion.run(nil)
            XCTAssertTrue(store.isClaimed(.notes))
            installed = try await store.phone.library.installedModuleFiles()
            let items = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items
            // It stays, and a module it is in the way of doesn't move.
            XCTAssertEqual(installed.map { $0.module.id }, [id])
            XCTAssertEqual(try installed.map { try Data(contentsOf: $0.fileURL) }, [bytes])
            XCTAssertEqual(items.map(\.name), id == "class" ? [] : ["New"])
            let kept = try await store.phone.library.verseNotes(reference: UserModulesFixture.verse, moduleID: "group")
            XCTAssertEqual(kept.map(\.content), ["Read together."])
        }
    }

    func testFlipRejectsReplacedUserData() async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        let file = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        let saved = file.appendingPathExtension("original")
        var deferred: [String] = []
        conversion.logDeferred = { deferred.append($0.publicText) }
        conversion.hook = { step in
            guard step == .beforeFlip else { return }
            try self.fm.moveItem(at: file, to: saved)
            try self.fm.copyItem(at: saved, to: file)
        }
        await conversion.run(nil)
        XCTAssertFalse(store.isClaimed(.notes))
        XCTAssertTrue(deferred.first?.contains("deferred: changed userData ") == true, "\(deferred)")
    }

    func testFlipRechecksModuleSetLedgerAndConflicts() async throws {
        for (reason, check) in [("module", "modules"), ("ledger", "ledger"),
                                ("conflict", "conflicts"), ("sync", "sync")] {
            let store = try personal()
            var conversion = job(store, .notes)
            var reached = false
            var deferred: [String] = []
            conversion.logDeferred = { deferred.append($0.publicText) }
            conversion.isSyncOff = { !reached || reason != "sync" }
            conversion.hook = { step in
                guard step == .beforeFlip else { return }
                switch reason {
                case "module":
                    try store.saveModule(Module(id: "late", type: .notes, name: "Late", filePath: "late.lamp", isEditable: true))
                case "ledger":
                    try store.write { try LampPersonalLedgerStore.recordDeletion($0, .note, "group:1001002", at: 55) }
                case "conflict":
                    try self.addConflict(store)
                default: break
                }
                reached = true
            }
            await conversion.run(nil)
            XCTAssertTrue(reached, reason)
            XCTAssertTrue(deferred.first?.contains("deferred: changed \(check) ") == true, "\(reason) \(deferred)")
            XCTAssertFalse(store.isClaimed(.notes), reason)
            XCTAssertFalse(try ModuleDatabase(at: store.fileURL).isClaimed(.notes), reason)
        }
    }

    private func addConflict(
        _ store: ModuleDatabase, verse: Int = UserModulesFixture.verse, change: (inout NoteEntry) -> Void = { _ in }
    ) throws {
        let local = try XCTUnwrap(store.getNoteEntry(id: "personal-notes:\(verse)"))
        var cloud = local
        cloud.content = "A different reading."
        change(&cloud)
        try store.replacePendingModuleConflicts(
            moduleId: "notes", type: .notes,
            conflicts: [NoteConflict(id: String(verse), verseId: local.verseId, localEntry: local, cloudEntry: cloud)],
            key: { $0.id }
        )
    }

    func testBackupPrecedesJoinAndKeepsCloudCopyAndOriginalLedger() async throws {
        let store = try personal()
        try addConflict(store)
        let key = "personal-notes:1001001"
        try store.write { try LampPersonalLedgerStore.recordDeletion($0, .note, key, at: 4_000_000_000_000) }
        let original = try store.personalDeletionLedger().entry(.note, key)
        var steps: [Step] = []
        var conversion = job(store, .notes)
        conversion.hook = { steps.append($0) }
        await conversion.run(nil)
        XCTAssertEqual(steps, [.preflight, .exported, .backedUp, .joined, .staged("group"), .staged("notes"),
                               .personalStaged, .checked, .beforeFlip, .beforeCommit, .committed, .notified])
        try await verify(store, kind: .notes)
        let folder = try XCTUnwrap(backups(store, .notes).first)
        XCTAssertTrue(folder.lastPathComponent.hasSuffix("Z"))
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(Set(files), ["0.lamp", "1.lamp", "1-cloud.lamp", "1-cloud.lamp.json", "ledger-0.json"])
        let saved = try LampPersonalDeletionLedger.decode(Data(contentsOf: folder.appendingPathComponent("ledger-0.json")))
        XCTAssertEqual(saved.entry(.note, key), original)
        XCTAssertTrue(saved.entries(of: .highlight).isEmpty)
        let library = store.phone.library
        let ledger = try await library.personalDeletionLedger()
        XCTAssertGreaterThan(try XCTUnwrap(ledger.entry(.note, key)?.presentSince), 4_000_000_000_000)
        let pending = try await library.pendingSyncConflicts(kind: .note)
            + library.pendingSyncConflicts(kind: .devotional)
        XCTAssertEqual(pending.map(\.itemKey), [key])
        let picture = library.rootURL.appendingPathComponent("Media/Notes/1001001/map.png")
        let old = store.documentsURL.appendingPathComponent("NoteMedia/notes/1001001/map.png")
        XCTAssertEqual(try Data(contentsOf: picture), try Data(contentsOf: old))
        await job(store, .highlights).run(nil)
        XCTAssertEqual(store.claimedKinds, [.notes, .highlights])
        let after = try await library.pendingSyncConflicts(kind: .note)
            + library.pendingSyncConflicts(kind: .devotional)
        XCTAssertEqual(after.map(\.itemKey), [key])
    }

    func testSameCountDifferentTextSetsOnlyThatNoteAside() async throws {
        let store = try personal()
        await job(store, .highlights).run(nil)
        var conversion = job(store, .notes)
        let library = store.phone.library
        var reached = false
        conversion.hook = { step in
            if step == .personalStaged {
                try self.writeLibrary(library) {
                    try $0.execute(sql: "UPDATE personal_notes SET content = 'Different' WHERE module_id = 'group'")
                }
                reached = true
            }
        }
        await conversion.run(nil)
        XCTAssertTrue(reached)
        // The one that differs is saved, and the second attempt has the rest.
        XCTAssertEqual(store.claimedKinds, [.highlights, .notes])
        let modules = try await library.editableModules()
        let notes = try await library.verseNotes(reference: UserModulesFixture.verse)
        let sets = try await library.highlightSets()
        XCTAssertEqual(modules.map(\.id), ["group"])
        XCTAssertFalse(notes.contains { $0.moduleID == "group" || $0.content == "Different" })
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(sets.count, 4)
        XCTAssertEqual(try kept(conversion, .notes).items.count, 1)
        XCTAssertEqual(try store.getNoteEntry(id: "group:1001001")?.content, "Read together.")
    }

    func testStagingOfAnotherStoreIsNeverErased() async throws {
        for settingAside in [false, true] { try await checkAnotherStoresStaging(settingAside: settingAside) }
    }

    private func checkAnotherStoresStaging(settingAside: Bool) async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .personalStaged { throw Killed() } }
        await conversion.run(nil)
        let userData = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
        let before = try contents(userData)
        XCTAssertEqual(before["personal_notes"]?.isEmpty, false)
        try store.forceResetDatabase()
        let reopened = try ModuleDatabase(at: store.fileURL)
        try reopened.saveModule(Module(id: "late", type: .notes, name: "Late", filePath: "late.lamp", isEditable: true))
        let retry = job(reopened, .notes)
        if settingAside {
            try await retry.setStoreAside()
            XCTAssertEqual(try contents(userData), before)
            return
        }
        await retry.run(nil)
        XCTAssertTrue(reopened.isClaimed(.notes))
        XCTAssertEqual(try contents(userData), before)
        XCTAssertEqual(try kept(retry, .notes).items.map(\.libraryHeld), [true])
    }

    func testAnyRowTheLibraryAlreadyHadKeepsTheKindThere() async throws {
        // An erase would take each of these, and no other row of the kind is there.
        let rows: [(ModuleType, String)] = PersonalConversionPreflight.kinds.flatMap { kind in
            PersonalConversionPreflight.ledgerKinds(kind).map {
                (kind, "INSERT INTO personal_sync_ledger (kind, item_key, deleted_at) VALUES ('\($0.rawValue)', 'foreign', 42)")
            }
        } + [
            (.highlights, "INSERT INTO highlight_set_folds (folded_id, into_id, module_id) VALUES ('a', 'b', 'c')"),
            (.notes, "INSERT INTO items_held_elsewhere (module_id, kind, item_key, title, holder_id, holder_key) VALUES ('a', 'note', 'b', 'c', 'd', 'e')")
        ]
        for (kind, sql) in rows {
            // With this library's own staging note, and with another library's.
            for foreign in [false, true] {
                let label = "\(sql) \(foreign)"
                let store = try personal(), other = foreign ? try UserModulesFixture.empty(in: self) : store
                var conversion = job(store, kind)
                if foreign {
                    conversion.hook = { if $0 == .personalStaged { throw Killed() } }
                    await conversion.run(nil)
                    XCTAssertTrue(fm.fileExists(atPath: conversion.noteURL.path), label)
                }
                _ = try await other.phone.library.editableModules()
                try writeLibrary(other.phone.library) { try $0.execute(sql: sql) }
                let userData = other.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
                let before = try contents(userData)
                let retry = LibraryConversion(database: try ModuleDatabase(at: store.fileURL), phone: other.phone, support: conversion.support,
                                              kinds: [kind], exceptionDefaults: conversion.exceptionDefaults)
                await retry.run(nil)
                XCTAssertTrue(retry.database.isClaimed(kind), label)
                XCTAssertEqual(try contents(userData), before, label)
                XCTAssertEqual(try kept(retry, kind).items.map(\.libraryHeld), [true], label)
            }
        }
    }

    private let classPath = "Notes/class.lamp"

    private func agreedNotes() async throws -> (ModuleDatabase, LibraryServer, LibraryConversion.Server) {
        let (store, server, _) = try await UserModulesFixture.agreedPersonal(in: self)
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        return (store, server, .init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                     manifest: manifest))
    }

    private func changingArchive(_ original: Data, sql: String) async throws -> Data {
        try await LampSyncScratchFile.with { file in
            try LampZlib.decompress(original, to: file)
            let queue = try DatabaseQueue(path: file.path)
            try await queue.write { try $0.execute(sql: sql) }
            try queue.close()
            return try LampZlib.compress(Data(contentsOf: file))
        }
    }

    func testReadOnlyNotesFetchAgreedBytesWithoutUploading() async throws {
        let (store, server, remote) = try await agreedNotes()
        let original = await server.file(classPath)
        let bytes = try XCTUnwrap(original).data
        var records = try store.libraryRecords(source: remote.source)
        records.sources[remote.source]?.files[classPath]?.uploadedDigest = nil
        try store.saveLibraryRecords(records, source: remote.source)
        let before = try XCTUnwrap(store.libraryRecords(source: remote.source).record(classPath, in: remote.source))
        XCTAssertNil(before.uploadedDigest)
        var conversion = job(store, .notes)
        conversion.logBlocker = { XCTFail($0.publicText) }
        conversion.logDeferred = { XCTFail($0.publicText) }
        await conversion.run(remote)
        let fetches = await server.fetches
        let uploads = await server.attempts
        XCTAssertEqual(fetches.first, classPath)
        XCTAssertEqual(uploads, [])
        try await verify(store, kind: .notes)
        let file = try XCTUnwrap(store.phone.installedModules().first { LampExactID.same($0.module.id, "class") })
        XCTAssertEqual(try Data(contentsOf: file.fileURL), bytes)
        let flag = try store.phone.read(moduleID: "class", kind: .notes) {
            try Int.fetchOne($0, sql: "SELECT is_editable FROM module_meta")
        }
        XCTAssertEqual(flag, 0)
        let record = try XCTUnwrap(store.libraryRecords(source: remote.source).record(classPath, in: remote.source))
        XCTAssertEqual(record.installedRevision, original?.revision)
        XCTAssertEqual(record.uploadedDigest, LampSyncContentRevision.digest(for: bytes))
    }

    @concurrent func testInterruptedNotesFlipShowsReadOnlyFileOnce() async throws {
        for stop in [Step.installed("class"), .beforeCommit] {
            let (store, _, remote) = try await agreedNotes()
            var conversion = job(store, .notes)
            var stopped = false
            conversion.hook = {
                if $0 == stop { stopped = true; throw Killed() }
            }
            await conversion.run(remote)
            XCTAssertTrue(stopped)
            XCTAssertFalse(store.isClaimed(.notes))
            // Warm both snapshots: a cold cache would hide an unguarded
            // registry read of the staged file.
            try await store.phone.load()
            try await store.phone.refreshEditableNotes()
            XCTAssertEqual(try store.phone.installedModules().filter { $0.module.kind == .notes }.map(\.module.id), ["class"])
            let modules = try store.registry.getAllModules().filter { $0.type == .notes && !$0.isEditable }
            XCTAssertEqual(modules.map(\.id), ["class"])
            let hits = try await ModuleSearch(database: store).searchByKind(
                query: "Opening", filter: .init(types: [.notes])
            ).results
            // Neither the old rows nor the staged file's, until the kind has moved.
            XCTAssertEqual(hits.map(\.id), [])
        }
    }

    func testRetryClearsReadOnlyNotesIntentBeforeInstall() async throws {
        let (store, server, remote) = try await agreedNotes()
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .beforeInstall("class") { throw Killed() } }
        await conversion.run(remote)
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)
        let data = try Data(contentsOf: conversion.noteURL)
        let note = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let personal = try XCTUnwrap(note["personal"] as? [String: [String: Any]])
        let installs = try XCTUnwrap(personal["notes"]?["installs"] as? [[String: Any]])
        let file = await server.file(classPath)
        XCTAssertEqual(installs.count, 1)
        XCTAssertEqual(installs.first?["id"] as? String, "class")
        XCTAssertEqual(installs.first?["digest"] as? String, LampSyncContentRevision.digest(for: try XCTUnwrap(file).data))
        XCTAssertNil(installs.first?["identity"])

        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .notes).run(remote)
        try await verify(reopened, kind: .notes)
        let reads = await server.fetches
        XCTAssertEqual(reads.filter { $0 == classPath }.count, 2)
    }

    func testFailedIdentitySaveDiscardsReadOnlyNotesImmediately() async throws {
        let (store, _, remote) = try await agreedNotes()
        var conversion = job(store, .notes)
        let note = conversion.noteURL
        let intent = note.appendingPathExtension("saved")
        conversion.hook = { step in
            guard step == .beforeRecordingIdentity("class") else { return }
            // A directory at the note path makes the atomic identity write fail.
            try self.fm.moveItem(at: note, to: intent)
            try self.fm.createDirectory(at: note, withIntermediateDirectories: false)
        }
        var deferred: [String?] = []
        conversion.logDeferred = { deferred.append($0.moduleID) }
        await conversion.run(remote)
        XCTAssertEqual(deferred, ["class"])
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)

        try fm.removeItem(at: note)
        try fm.moveItem(at: intent, to: note)
        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .notes).run(remote)
        try await verify(reopened, kind: .notes)
    }

    func testRetryDiscardsInterruptedReadOnlyNotesInstall() async throws {
        try await retryInstall(stoppingAt: .installed("class"))
    }

    func testRetryDiscardsReadOnlyNotesBeforeIdentitySave() async throws {
        try await retryInstall(stoppingAt: .beforeRecordingIdentity("class"))
    }

    func testRetryRecognizesStaleReadOnlyNotesIdentity() async throws {
        try await retryInstall(stoppingAt: .installed("class"), replace: true)
    }

    private func retryInstall(stoppingAt stop: Step, replace: Bool = false) async throws {
        let (store, server, remote) = try await agreedNotes()
        var conversion = job(store, .notes)
        var interrupted = false
        conversion.hook = {
            if $0 == stop { interrupted = true; throw Killed() }
        }
        await conversion.run(remote)
        XCTAssertTrue(interrupted)
        XCTAssertFalse(store.isClaimed(.notes))
        let files = try await store.phone.library.installedModuleFiles()
        let old = try XCTUnwrap(files.first { $0.module.id == "class" })
        if replace {
            try Data(contentsOf: old.fileURL).write(to: old.fileURL, options: .atomic)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: old.fileURL.path)
        }
        let reopened = try ModuleDatabase(at: store.fileURL)
        var retry = job(reopened, .notes)
        var blockers: [String] = []
        retry.logBlocker = { blockers.append($0.publicText) }
        retry.hook = { step in
            if step == .preflight { XCTAssertFalse(self.fm.fileExists(atPath: old.fileURL.path)) }
        }
        await retry.run(remote)
        XCTAssertEqual(blockers, [])
        try await verify(reopened, kind: .notes)
        let fetches = await server.fetches
        XCTAssertEqual(fetches.filter { $0 == classPath }.count, 2)
    }

    func testRetryKeepsNotesWithDifferentBytesOrDate() async throws {
        for sameBytes in [false, true] {
            let (store, _, remote) = try await agreedNotes()
            var conversion = job(store, .notes)
            conversion.hook = { if $0 == .installed("class") { throw Killed() } }
            await conversion.run(remote)
            let files = try await store.phone.library.installedModuleFiles()
            let archive = try XCTUnwrap(files.first { $0.module.id == "class" }).fileURL
            if !sameBytes {
                let other = try await changingArchive(Data(contentsOf: archive), sql: "UPDATE note_entries SET title = 'Other'")
                try other.write(to: archive, options: .atomic)
            }
            let date = Date(timeIntervalSince1970: sameBytes ? 42 : 0)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: archive.path)
            let bytes = try Data(contentsOf: archive)
            let reopened = try ModuleDatabase(at: store.fileURL)
            let retry = job(reopened, .notes)
            await retry.run(remote)
            XCTAssertTrue(reopened.isClaimed(.notes), "same bytes: \(sameBytes)")
            XCTAssertEqual(try Data(contentsOf: archive), bytes)
            XCTAssertEqual(LampFileModification.date(of: archive), date)
            // The server's copy can still come, so it is not held out.
            let saved = try LibraryExceptions.load(XCTUnwrap(retry.exceptionDefaults))
            XCTAssertEqual(saved.items.count, 1)
            XCTAssertEqual(saved.withheld, [])
            XCTAssertNil(try reopened.syncFileRecord(source: UserModulesFixture.source, path: classPath))
        }
    }

    func testRetryLogsAChangedArchiveWithoutNamingItPublicly() async throws {
        let (store, _, remote) = try await agreedNotes()
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .beforeRecordingIdentity("class") { throw Killed() } }
        await conversion.run(remote)
        let files = try await store.phone.library.installedModuleFiles()
        let archive = try XCTUnwrap(files.first { $0.module.id == "class" }).fileURL
        let reopened = try ModuleDatabase(at: store.fileURL)
        var retry = job(reopened, .notes)
        var lines: [LibraryConversionPreflight.LogLine] = []
        retry.logDeferred = { lines.append($0) }
        // A local choice lands after the digest check, before core takes its lock.
        var chosen = false
        retry.fileDigest = { url in
            let digest = try LampSyncContentRevision.digest(forFileAt: url)
            if !chosen {
                chosen = true
                try self.fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: archive.path)
            }
            return digest
        }
        await retry.run(remote)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion notes discard skipped: archive changed or missing",
                                     moduleID: "class")])
        // Not ours any more, so it stays and the old store's rows are set aside.
        XCTAssertTrue(reopened.isClaimed(.notes))
        XCTAssertEqual(LampFileModification.date(of: archive), Date(timeIntervalSince1970: 42))
        XCTAssertEqual(try kept(retry, .notes).items.count, 1)
    }

    func testReadOnlyNotesRefuseCarriedMediaBeforeInstall() async throws {
        try await checkRefusal("invalidMedia") { bytes in
            try await self.changingArchive(bytes, sql: """
                CREATE TABLE module_media (path TEXT, size INTEGER, sha256 TEXT, bytes BLOB)
                """)
        }
    }

    func testReadOnlyNotesSetAsideBadArchives() async throws {
        try await checkRefusal("invalidDatabase") { _ in try LampZlib.compress(Data(repeating: 0xff, count: 4096)) }
        try await checkRefusal("identity") { bytes in
            try await self.changingArchive(bytes, sql: "DROP TABLE IF EXISTS module_format; DROP TABLE module_meta")
        }
        try await checkRefusal("ownership") { bytes in
            try await self.changingArchive(bytes, sql: "UPDATE note_entries SET module_id = 'other'")
        }
    }

    private func checkRefusal(_ reason: String, damage: (Data) async throws -> Data) async throws {
        let (store, server, remote) = try await agreedNotes()
        let file = await server.file(classPath)
        let original = try XCTUnwrap(file)
        let bad = try await damage(original.data)
        await server.restore(classPath, .init(data: bad, revision: original.revision))
        var conversion = job(store, .notes)
        conversion.logDeferred = { XCTFail($0.publicText) }
        await conversion.run(remote)
        let reads = await server.fetches
        XCTAssertEqual(reads.filter { $0 == classPath }, [classPath], reason)
        let files = try await store.phone.library.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.id == "class" }, reason)
        XCTAssertTrue(store.isClaimed(.notes), reason)
    }

    func testReadOnlyNotesEditedOnPhoneAreSetAside() async throws {
        let (store, _, remote) = try await agreedNotes()
        // Change only the text. Counts, revision and even the timestamp still match.
        try store.write { try $0.execute(sql: "UPDATE note_entries SET content = 'My edit' WHERE module_id = 'class'") }
        let conversion = job(store, .notes)
        await conversion.run(remote)
        XCTAssertTrue(store.isClaimed(.notes))
        let files = try await store.phone.library.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.id == "class" })
        XCTAssertEqual(try store.getNoteEntry(id: "class:1001001")?.content, "My edit")
    }

    func testReadOnlyNotesCompareEveryRowAndStoredSpelling() async throws {
        let edits = [
            ("added", """
                INSERT INTO note_entries(id, module_id, verse_id, book, chapter, verse, content)
                VALUES ('class:1001002', 'class', 1001002, 1, 1, 2, 'New note')
                """),
            ("deleted", "DELETE FROM note_entries WHERE module_id = 'class'"),
            ("title", "UPDATE note_entries SET title = 'New title' WHERE module_id = 'class'"),
            ("verse_refs_json", "UPDATE note_entries SET verse_refs_json = '[1001002]' WHERE module_id = 'class'"),
            ("last_modified", "UPDATE note_entries SET last_modified = 123456 WHERE module_id = 'class'"),
            ("id", "UPDATE note_entries SET id = 'Cafe\u{301}' WHERE module_id = 'class'")
        ]
        for (field, sql) in edits {
            let (store, server, remote) = try await agreedNotes()
            if field == "id" {
                let file = await server.file(classPath)
                let original = try XCTUnwrap(file)
                let data = try await changingArchive(original.data, sql: "UPDATE note_entries SET id = 'Café'")
                await server.restore(classPath, .init(data: data, revision: original.revision))
            }
            try store.write { try $0.execute(sql: sql) }
            var conversion = job(store, .notes)
            conversion.hook = { if $0 == .beforeInstall("class") { XCTFail("Installed despite \(field)") } }
            await conversion.run(remote)
            XCTAssertTrue(store.isClaimed(.notes), field)
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertFalse(files.contains { $0.module.id == "class" }, field)
        }
    }

    func testReadOnlyNotesConflictsAreSetAside() async throws {
        let (store, server, remote) = try await agreedNotes()
        let local = try XCTUnwrap(store.getNoteEntry(id: "class:1001001"))
        var cloud = local
        cloud.content = "Other reading."
        try store.replacePendingModuleConflicts(
            moduleId: "class", type: .notes,
            conflicts: [NoteConflict(id: "1001001", verseId: local.verseId, localEntry: local, cloudEntry: cloud)],
            key: { $0.id }
        )
        let conversion = job(store, .notes)
        await conversion.run(remote)
        XCTAssertTrue(store.isClaimed(.notes))
        let files = try await store.phone.library.installedModuleFiles()
        XCTAssertFalse(files.contains { $0.module.id == "class" })
        let reads = await server.fetches
        // Only the editable module needs the server's rename date.
        XCTAssertEqual(reads, ["Notes/group.lamp"])

        // Even a caller bypassing preflight may not set aside a read-only conflict.
        var scan = try XCTUnwrap(PersonalConversionPreflight.read(store, source: remote.source).first { $0.kind == .notes })
        scan.modules.removeAll { $0.role != .readOnly }
        let original = await server.file(classPath)
        let bytes = try XCTUnwrap(original).data
        try await LampSyncScratchFile.with { file in
            try bytes.write(to: file)
            var move = PersonalConversion(database: store, library: store.phone.library)
            move.fetchedModules[LampExactID("class")] = .init(
                archive: file, identity: try LampFileIdentity(regularFileAt: file),
                digest: LampSyncContentRevision.digest(for: bytes)
            )
            do {
                _ = try await move.compare(scan, exporter: .forPass(in: store), folder: file.deletingLastPathComponent())
                XCTFail("Staged a read-only conflict")
            } catch PersonalConversion.Failure.readOnly {}
        }
        let pending = try await store.phone.library.pendingSyncConflicts(kind: .note)
        XCTAssertTrue(pending.isEmpty)
    }

    private let dailyPath = "Writing/daily.lamp"

    private func agreedWriting() async throws -> (ModuleDatabase, LibraryServer, LibraryConversion.Server) {
        let (store, server, remote) = try await agreedNotes()
        try store.write { try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = NULL") }
        return (store, server, remote)
    }

    @concurrent func testInterruptedWritingFlipShowsReadOnlyFileOnce() async throws {
        for stop in [Step.installed("daily"), .beforeCommit] {
            let (store, _, remote) = try await agreedWriting()
            var conversion = job(store, .devotional)
            var stopped = false
            conversion.hook = { if $0 == stop { stopped = true; throw Killed() } }
            await conversion.run(remote)
            XCTAssertTrue(stopped)
            XCTAssertFalse(store.isClaimed(.devotional))
            try await store.phone.load()
            try await store.phone.refreshEditableWriting()
            XCTAssertEqual(try store.phone.installedWriting().map(\.module.id), ["daily"])
            let modules = try store.registry.getAllModules().filter { $0.type == .devotional }
            XCTAssertEqual(modules.map(\.id).sorted(), ["daily", "journal", "writing"])
            let hits = try await ModuleSearch(database: store).searchByKind(
                query: "Morning", filter: .init(types: [.devotional])
            ).results
            // Neither the old rows nor the staged file's, until the kind has moved.
            XCTAssertEqual(hits.map(\.id), [])
        }
    }

    func testWritingInstallIntentSurvivesEachInterruption() async throws {
        for stop in [Step.beforeInstall("daily"), .beforeRecordingIdentity("daily"), .installed("daily")] {
            let (store, server, remote) = try await agreedWriting()
            var conversion = job(store, .devotional)
            var reached = false
            conversion.hook = { if $0 == stop { reached = true; throw Killed() } }
            await conversion.run(remote)
            XCTAssertTrue(reached, "\(stop)")
            XCTAssertFalse(store.isClaimed(.devotional))
            let data = try Data(contentsOf: conversion.noteURL)
            let note = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let personal = try XCTUnwrap(note["personal"] as? [String: [String: Any]])
            let installs = try XCTUnwrap(personal["devotional"]?["installs"] as? [[String: Any]])
            let original = await server.file(dailyPath)
            XCTAssertEqual(installs.first?["digest"] as? String, LampSyncContentRevision.digest(for: try XCTUnwrap(original).data))
            XCTAssertEqual(installs.first?["identity"] != nil, stop == .installed("daily"))
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertEqual(files.isEmpty, stop == .beforeInstall("daily"))
            let reopened = try ModuleDatabase(at: store.fileURL)
            var retry = job(reopened, .devotional)
            retry.hook = { step in
                if step == .preflight, let file = files.first { XCTAssertFalse(self.fm.fileExists(atPath: file.fileURL.path)) }
            }
            await retry.run(remote)
            try await verify(reopened, kind: .devotional)
            let reads = await server.fetches
            XCTAssertEqual(reads.filter { $0 == dailyPath }.count, 2)
        }
    }

    func testReadOnlyWritingKeepsServerBytesAndPicture() async throws {
        let (store, server, remote) = try await agreedWriting()
        let ref = DevotionalMediaReference(id: "map", type: .image, filename: "map.png", mimeType: "image/png")
        let json = try XCTUnwrap(StoredJSON.string([ref]))
        let sql = "UPDATE devotional_entries SET media_json = '\(json)' WHERE id = 'morning'"
        try store.write { try $0.execute(sql: sql) }
        let file = await server.file(dailyPath)
        let original = try XCTUnwrap(file)
        let bytes = try await changingArchive(original.data, sql: sql)
        await server.restore(dailyPath, .init(data: bytes, revision: original.revision))
        let folder = store.documentsURL.appendingPathComponent("WritingMedia/daily/morning")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([4, 2]).write(to: folder.appendingPathComponent("map.png"))
        var conversion = job(store, .devotional)
        conversion.logBlocker = { XCTFail($0.publicText) }
        conversion.logDeferred = { XCTFail($0.publicText) }
        await conversion.run(remote)
        try await verify(store, kind: .devotional)
        let uploads = await server.attempts
        XCTAssertEqual(uploads, [])
        let installed = try XCTUnwrap(store.phone.installedModules().first { $0.module.id == "daily" })
        XCTAssertEqual(try Data(contentsOf: installed.fileURL), bytes)
        let record = try XCTUnwrap(store.syncFileRecord(source: remote.source, path: dailyPath))
        XCTAssertEqual(record.uploadedDigest, LampSyncContentRevision.digest(for: bytes))
        let writing = WritingStore(database: store, manager: .forPass(in: store))
        let editable = try await writing.canEdit(moduleId: "daily")
        XCTAssertFalse(editable)
        let url = try XCTUnwrap(writing.mediaURL(for: ref, writingId: "morning", moduleId: "daily"))
        XCTAssertEqual(try Data(contentsOf: url), Data([4, 2]))
        try await store.adoptInstalledWriting()
        XCTAssertEqual(store.phone.editableWriting?.map(\.id), ["journal"])
    }

    func testReadOnlyWritingChecksLocalPicturesBeforeFetching() async throws {
        let cases: [(String?, String)] = [
            (#"[{"filename":"missing.png"}]"#, "readOnlyMissingPictures"),
            ("{", "invalidMedia"), (nil, "readOnlyMissingPictures")
        ]
        for (media, reason) in cases {
            let (store, server, remote) = try await agreedWriting()
            try store.write {
                try $0.execute(sql: "UPDATE devotional_entries SET media_json = ? WHERE id = 'morning'", arguments: [media])
                if media == nil {
                    try $0.execute(sql: """
                        UPDATE devotional_entries SET
                            content_json = '[{"type":"paragraph","content":{"text":"![Photo](lamp-media://morning/photo.png)"}}]'
                        WHERE id = 'morning'
                        """)
                }
            }
            let checks = try PersonalConversionPreflight.read(store, source: remote.source)
            let daily = try XCTUnwrap(checks.first { $0.kind == .devotional }?.modules.first { $0.id == "daily" })
            XCTAssertTrue(daily.counts.keys.contains { $0.rawValue == reason })
            await job(store, .devotional).run(remote)
            let reads = await server.fetches
            XCTAssertFalse(reads.contains(dailyPath))
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertFalse(files.contains { $0.module.id == "daily" })
        }
    }

    func testReadOnlyWritingRefusalsPrecedeInstallation() async throws {
        for reason in ["readOnlyRowsDiffer", "conflicts", "invalidMedia"] {
            let (store, server, remote) = try await agreedWriting()
            let original = await server.file(dailyPath)
            let file = try XCTUnwrap(original)
            switch reason {
            case "conflicts":
                try store.write { try $0.execute(sql: """
                    INSERT INTO sync_pending_module_conflicts (module_id, type, entry_key, payload)
                    VALUES ('daily','devotional','morning',X'00')
                    """) }
            case "invalidMedia":
                let bytes = try await changingArchive(file.data, sql: "CREATE TABLE module_media (path TEXT, size INTEGER, sha256 TEXT, bytes BLOB)")
                await server.restore(dailyPath, .init(data: bytes, revision: file.revision))
            default:
                try store.write { try $0.execute(sql: "UPDATE devotional_entries SET title = 'Café' WHERE id = 'morning'") }
                let bytes = try await changingArchive(file.data, sql: "UPDATE devotional_entries SET title = 'Cafe\u{301}'")
                await server.restore(dailyPath, .init(data: bytes, revision: file.revision))
            }
            var conversion = job(store, .devotional)
            conversion.hook = { if $0 == .beforeInstall("daily") { XCTFail(reason) } }
            await conversion.run(remote)
            XCTAssertTrue(store.isClaimed(.devotional), reason)
            let files = try await store.phone.library.installedModuleFiles()
            XCTAssertFalse(files.contains { $0.module.id == "daily" }, reason)
        }
    }

    func testUploadedWritingDeletedElsewhereNeedsNoRescue() async throws {
        let (store, _, remote) = try await agreedWriting()
        await job(store, .devotional).run(remote)
        XCTAssertTrue(store.isClaimed(.devotional))
        let library = store.phone.library
        let side = LampSyncLibrarySide(library: library, workspace: store.documentsURL, readRemote: { _ in throw Killed() })
        _ = try await side.editableCollections(kinds: [.writing]) { _ in nil }
        try await side.deleteLocally("Writing/journal.lamp")
        let module = try await library.editableModule(id: "journal")
        let notices = try await library.pendingRescueNotices()
        let held = try await library.heldWritingIDs()
        XCTAssertNil(module)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertFalse(held.contains("evening"))
    }

    func testWritingConflictKeepsOtherCopyAndPicturesThroughFetch() async throws {
        let (store, _, remote) = try await agreedWriting()
        let folders = try conflictPictures(store, kind: .devotional, listPhoto: true)
        await job(store, .devotional).run(remote)
        XCTAssertTrue(store.isClaimed(.devotional))
        let id = LampSyncConflict.identifier(kind: .devotional, itemKey: "evening")
        guard case .devotional(_, let copy) = try await store.phone.library.syncConflictCopies(id: id) else {
            return XCTFail("Missing writing conflict")
        }
        XCTAssertEqual(copy.moduleID, "journal")
        XCTAssertEqual(try LampPortableDevotionalMedia.filenames(in: copy.mediaJSON).sorted(), ["photo.png", "remote.png"])
        for name in ["photo.png", "remote.png"] {
            XCTAssertEqual(try Data(contentsOf: folders.library.appendingPathComponent(name)),
                           try Data(contentsOf: folders.phone.appendingPathComponent(name)))
        }
    }

    func testWritingRetriesEachPrecommitHookWithReadOnlyInstall() async throws {
        for stop in [Step.preflight, .exported, .backedUp, .joined, .staged("daily"), .staged("journal"),
                     .staged(WritingCollection.id), .personalStaged, .checked, .beforeFlip, .beforeCommit] {
            let (store, _, remote) = try await agreedWriting()
            var conversion = job(store, .devotional)
            var reached = false
            conversion.hook = { if $0 == stop { reached = true; throw Killed() } }
            await conversion.run(remote)
            XCTAssertTrue(reached, "\(stop)")
            let reopened = try ModuleDatabase(at: store.fileURL)
            XCTAssertFalse(reopened.isClaimed(.devotional))
            XCTAssertEqual(try reopened.getDevotionalEntry(id: "morning")?.title, "Morning")
            await job(reopened, .devotional).run(remote)
            try await verify(reopened, kind: .devotional)
        }
    }

    func testWritingLaunchRecoversLostClaimAndAdoptsUnderGate() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let library = store.phone.library
        _ = try await library.createEditableModule(kind: .devotional, name: "Journal", id: "journal")
        let file = store.documentsURL.appendingPathComponent("extra.lamp")
        try LampPersonalWritingFile.archive(rows: [], moduleID: "extra", name: "Extra").write(to: file)
        try await library.install(from: file)
        let manager = ModuleSyncManager.forPass(in: store)
        var conversion = job(store, .devotional)
        conversion.isSyncOff = { true }
        await LampLibrary.$beforeRemovingAdoptedInstall.withValue({ _ in
            XCTAssertTrue(manager.isSyncing)
        }) {
            await conversion.launch(manager: manager)
            // Once open, as the app does.
            await conversion.runAtLaunch(manager: manager) {}
        }
        XCTAssertTrue(store.isClaimed(.devotional))
        XCTAssertEqual(store.phone.editableWriting?.map(\.id).sorted(), ["extra", "journal"])
    }

    func testRealStageRefusesReadOnlyInstallEvenWithoutPreflightBlock() async throws {
        let (store, _, _) = try await UserModulesFixture.agreedPersonal(in: self)
        let reports = try PersonalConversionPreflight.read(store, source: nil)
        for var scan in reports where scan.kind != .highlights {
            scan.modules.removeAll { $0.role != .readOnly }
            XCTAssertEqual(scan.modules.count, 1)
            let library = store.phone.library
            let move = PersonalConversion(database: store, library: library)
            do {
                _ = try await LampSyncScratchFile.with { file in
                    try await move.compare(scan, exporter: .forPass(in: store), folder: file.deletingLastPathComponent())
                }
                XCTFail("Installed a read-only phone export")
            } catch PersonalConversion.Failure.readOnly {}
            let files = try await library.installedModuleFiles()
            XCTAssertTrue(files.isEmpty)
        }
    }

    func testGenerationChangesDespiteIdenticalEmptyInventory() async throws {
        let store = try UserModulesFixture.empty(in: self)
        var conversion = job(store, .highlights)
        var reset = false
        conversion.hook = { step in
            if step == .beforeFlip {
                try store.forceResetDatabase()
                reset = true
            }
        }
        await conversion.run(nil)
        XCTAssertTrue(reset)
        XCTAssertFalse(try ModuleDatabase(at: store.fileURL).isClaimed(.highlights))
    }

    func testGateAndRestPreventAnotherStart() async throws {
        let store = try personal()
        let start = ContinuousClock.now
        var conversion = job(store, .highlights)
        var attempts = 0
        conversion.clock = { start }
        conversion.hook = { step in
            guard step == .preflight else { return }
            attempts += 1
            throw Killed()
        }
        try store.conversionGate.beginEdit(.highlights)
        await conversion.run(nil)
        store.conversionGate.endEdit(.highlights)
        XCTAssertEqual(attempts, 0)
        _ = try store.conversionGate.failed(.highlights, endpoint: nil, from: start - .seconds(1), to: start)
        await conversion.run(nil)
        XCTAssertEqual(attempts, 0)
        conversion.clock = { start + .seconds(11) }
        await conversion.run(nil)
        XCTAssertEqual(attempts, 1)
    }

    private func interruptedNotes(claimHighlights: Bool = false) async throws -> ModuleDatabase {
        let store = try personal()
        if claimHighlights { await job(store, .highlights).run(nil) }
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .personalStaged { throw Killed() } }
        await conversion.run(nil)
        let reopened = try ModuleDatabase(at: store.fileURL)
        XCTAssertTrue(try PersonalConversion(database: reopened, library: reopened.phone.library).hasPersonalRows(.notes))
        return reopened
    }

    func testRetryDiscardsStagingErasureButKeepsBothSourcesNotesRecords() async throws {
        try await retryKeepingNotesRecords(interruptedNotes())
    }

    func testDiscardForgetsEarlierClaimedHighlightsErasureAndKeepsNotesRecords() async throws {
        let store = try await interruptedNotes(claimHighlights: true)
        XCTAssertTrue(store.isClaimed(.highlights))
        XCTAssertFalse(store.isClaimed(.notes))
        let path = "Highlights/verbs.lamp"
        try store.write { db in
            try SyncFileRecord(source: UserModulesFixture.otherSource, path: path,
                               lastRevision: "old", updatedAt: 1).save(db)
        }
        try await store.phone.library.erasePersonalData(kinds: [.highlights], keepingModules: true)
        let pending = try await store.phone.library.pendingErasure()
        XCTAssertEqual(pending.paths, ["Highlights/"])
        XCTAssertEqual(try store.syncSources(recording: path), [UserModulesFixture.otherSource])
        try await retryKeepingNotesRecords(store)
        XCTAssertEqual(try store.syncSources(recording: path), [])
    }

    private func retryKeepingNotesRecords(_ store: ModuleDatabase) async throws {
        try store.write { db in
            for source in [UserModulesFixture.source, UserModulesFixture.otherSource] {
                for path in ["Notes/notes.lamp", "Notes/group.lamp"] {
                    try SyncFileRecord(source: source, path: path, lastRevision: "old", uploadedDigest: "digest",
                                       updatedAt: 12, offered: Data("{}".utf8)).save(db)
                }
            }
        }
        func agreements() throws -> [Row] {
            try store.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT CAST(source AS BLOB), CAST(path AS BLOB), CAST(last_revision AS BLOB),
                           CAST(uploaded_digest AS BLOB), updated_at, CAST(pending_revision AS BLOB), offered
                    FROM sync_file_records WHERE path IN ('Notes/notes.lamp', 'Notes/group.lamp')
                    ORDER BY source, path
                    """)
            }
        }
        let before = try agreements()
        XCTAssertEqual(before.count, 4)
        await job(store, .notes).run(nil)
        XCTAssertTrue(store.isClaimed(.notes))
        let pending = try await store.phone.library.pendingErasure()
        XCTAssertEqual(pending.paths, [])
        XCTAssertEqual(try agreements(), before)
    }

    func testRetryDiscardsBoundStageBeforeNewBlocker() async throws {
        let store = try await interruptedNotes()
        try store.write { try $0.execute(sql: "INSERT INTO sync_backend_transition VALUES (1, '{}')") }
        var conversion = job(store, .notes)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        await conversion.run(nil)
        XCTAssertEqual(blocked, ["Library conversion notes blocked: backendTransition"])
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)
    }

    func testEarlyFailuresRestBeforeRepeatingPreflight() async throws {
        for reason in ["changed", "discard"] {
            let store: ModuleDatabase
            if reason == "discard" {
                store = try await interruptedNotes()
                try writeLibrary(store.phone.library) {
                    try $0.execute(sql: """
                        CREATE TRIGGER refuse_delete BEFORE DELETE ON personal_notes
                        BEGIN SELECT RAISE(ABORT, 'injected discard failure'); END
                        """)
                }
            } else {
                store = try personal()
            }
            var conversion = job(store, .notes)
            let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
            conversion.clock = {
                time.withLock { now in
                    defer { now += .seconds(1) }
                    return now
                }
            }
            var failures: [String] = []
            var progress: [String] = []
            conversion.logBlocker = { failures.append($0.publicText) }
            conversion.logDeferred = { failures.append($0.publicText) }
            conversion.logProgress = { progress.append($0.publicText) }
            if reason == "changed" {
                conversion.afterPersonalSnapshot = {
                    try store.saveModule(Module(id: "late", type: .notes, name: "Late", filePath: "late.lamp", isEditable: true))
                }
                conversion.hook = { XCTFail("Unexpected step \($0)") }
            }
            await conversion.run(nil)
            await conversion.run(nil)
            XCTAssertEqual(failures.count, 1, "\(reason) \(failures)")
            if reason == "changed" {
                let error = PhoneLibrary.errorCase(LibraryConversion.Failure.changed)
                XCTAssertTrue(failures.first?.contains("deferred: \(error) ") == true, "\(failures)")
                XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
                XCTAssertFalse(fm.fileExists(atPath: store.documentsURL.appendingPathComponent("Set Aside").path))
            }
            XCTAssertEqual(progress.count, 2, reason)
            XCTAssertTrue(progress.first?.contains("notes prepared:") == true, "\(reason) \(progress)")
            XCTAssertTrue(progress.last?.contains("notes resting:") == true, "\(reason) \(progress)")
            XCTAssertFalse(store.isClaimed(.notes), reason)
            if reason == "discard" {
                XCTAssertTrue(failures.first?.contains("notes deferred:") == true, "\(failures)")
                XCTAssertTrue(try PersonalConversion(database: store, library: store.phone.library).hasPersonalRows(.notes))
            }
        }
    }

    func testSetAsideFileUsesNextFolder() async throws {
        let store = try personal()
        let file = store.documentsURL.appendingPathComponent("Set Aside")
        try Data([1]).write(to: file)
        await job(store, .notes).run(nil)
        try await verify(store, kind: .notes)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
        let folder = store.documentsURL.appendingPathComponent("Set Aside 2")
        let copies = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies.first?.lastPathComponent.hasPrefix("Before moving notes ") == true)
    }

    func testInterruptedBackupNeverPublishesPartialFolder() async throws {
        let store = try personal()
        let parent = store.documentsURL.appendingPathComponent("Set Aside")
        var steps: [Step] = []
        var conversion = job(store, .notes)
        conversion.hook = { steps.append($0) }
        var interrupted = false
        conversion.copyBackup = { source, target in
            XCTAssertTrue(target.lastPathComponent.hasPrefix(".lamp-conversion-backup-"))
            try self.fm.createDirectory(at: target, withIntermediateDirectories: false)
            try self.fm.copyItem(at: source.appendingPathComponent("0.lamp"), to: target.appendingPathComponent("0.lamp"))
            XCTAssertTrue(try self.backups(store, .notes).isEmpty)
            interrupted = true
            throw Killed()
        }
        await conversion.run(nil)
        XCTAssertTrue(interrupted)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
        XCTAssertEqual(steps, [.preflight, .exported])
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)
    }

    private func convertWithServerRecord(
        agreed: Bool = true, time: Int64 = 1234, change: (inout Module) -> Void = { _ in },
        tamper: Bool = false
    ) async throws -> ModuleDatabase {
        let store = try personal()
        let server = LibraryServer()
        let path = "Notes/group.lamp"
        var record = try XCTUnwrap(store.registry.oldModule(id: "group", excluding: []))
        change(&record)
        let schema = LampPersonalFile.metaSchema + LampPersonalNotesFile.schema
        let data = try LampPersonalFile.archive(kind: .notes, moduleID: "group", schema: schema) { db in
            try db.execute(sql: "ALTER TABLE module_meta ADD COLUMN renamed_at INTEGER")
            try db.execute(sql: """
                INSERT INTO module_meta (id, name, description, author, version, renamed_at)
                VALUES ('group', ?, ?, ?, ?, ?)
                """, arguments: [record.name, record.description, record.author, record.version, time])
        }
        let revision = await server.seed(path, data)
        let source = UserModulesFixture.source
        var records = LampSyncFileRecords()
        records.sources[source, default: .init()].files[path] = .init(installedRevision: agreed ? revision : "older")
        try store.saveLibraryRecords(records, source: source)
        var conversion = job(store, .notes)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        if tamper {
            conversion.hook = { step in
                if step == .personalStaged {
                    try self.writeLibrary(store.phone.library) {
                        try $0.execute(sql: "UPDATE editable_modules SET renamed_at = 9999 WHERE id = 'group'")
                    }
                }
            }
        }
        await conversion.synced(source: source, storage: LibraryServerStorage(server: server), manifest: .init())
        let fetches = await server.fetches
        XCTAssertEqual(fetches, agreed ? [path] : [])
        if tamper {
            // The module is saved and doesn't move, and the rest does.
            XCTAssertTrue(blocked.contains { $0.contains(" column=1 ") }, "\(blocked)")
            XCTAssertTrue(store.isClaimed(.notes))
            let modules = try await store.phone.library.editableModules()
            XCTAssertEqual(modules.map(\.id), [])
            XCTAssertEqual(try kept(conversion, .notes).items.count, 1)
        } else {
            XCTAssertEqual(blocked, [])
            try await verify(store, kind: .notes)
        }
        return store
    }

    func testOnlyAnAgreedRevisionSuppliesRenameTime() async throws {
        for agreed in [true, false] {
            let store = try await convertWithServerRecord(agreed: agreed)
            let module = try await store.phone.library.editableModule(id: "group")
            XCTAssertEqual(module?.renamedAt, agreed ? 1234 : nil)
        }
    }

    func testChangedStagedRenameTimeIsNeverClaimed() async throws {
        _ = try await convertWithServerRecord(tamper: true)
    }

    func testDifferentServerRecordClaimsWithoutRenameTime() async throws {
        let changes: [(inout Module) -> Void] = [
            { $0.name = "Other" }, { $0.description = nil }, { $0.author = "" }, { $0.version = "2.0" }
        ]
        for change in changes {
            let store = try await convertWithServerRecord(change: change)
            let module = try await store.phone.library.editableModule(id: "group")
            XCTAssertNil(module?.renamedAt)
        }
    }

    func testNegativeServerRenameTimeClaimsUndated() async throws {
        let store = try await convertWithServerRecord(time: -1)
        let module = try await store.phone.library.editableModule(id: "group")
        XCTAssertNil(module?.renamedAt)
    }

    func testRetryReplacesStagedPresenceWithPhoneDeletion() async throws {
        let store = try personal()
        let mark = try XCTUnwrap(store.getAllHighlights(setId: "verbs").first)
        let key = ModuleDatabase.ledgerKey(mark)
        try store.write { try LampPersonalLedgerStore.recordDeletion($0, .highlight, key, at: 4_000_000_000_000) }
        var conversion = job(store, .highlights)
        conversion.hook = { if $0 == .personalStaged { throw Killed() } }
        await conversion.run(nil)
        let staged = try await store.phone.library.personalDeletionLedger()
        XCTAssertGreaterThan(try XCTUnwrap(staged.entry(.highlight, key)?.presentSince), 4_000_000_000_000)
        try store.deleteHighlight(id: XCTUnwrap(mark.id))
        let reopened = try ModuleDatabase(at: store.fileURL)
        let phone = try reopened.personalDeletionLedger()
        await job(reopened, .highlights).run(nil)
        XCTAssertTrue(reopened.isClaimed(.highlights))
        let library = reopened.phone.library
        let marks = try await library.verseHighlights(translationID: "HEB1", reference: mark.ref)
        XCTAssertEqual(marks.count, 5)
        XCTAssertFalse(marks.contains { $0.setID == mark.setId && $0.startOffset == mark.sc && $0.endOffset == mark.ec })
        let ledger = try await library.personalDeletionLedger()
        XCTAssertEqual(ledger.entries, phone.entries.filter { PersonalConversionPreflight.ledgerKinds(.highlights).contains($0.key) })
    }

    func testExtraStagedLedgerKeySetsTheKindAside() async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        conversion.hook = { step in
            if step == .personalStaged {
                try self.writeLibrary(store.phone.library) {
                    try LampPersonalLedgerStore.recordDeletion($0, .note, "extra", at: 42)
                }
            }
        }
        await conversion.run(nil)
        XCTAssertTrue(blocked.contains { $0.contains(" ledger=1 ") }, "\(blocked)")
        // Neither attempt can name a row for it.
        XCTAssertEqual(store.claimedKinds, [.notes])
        try await assertEmpty(store, .notes)
        let items = try LibraryExceptions.load(XCTUnwrap(conversion.exceptionDefaults)).items
        XCTAssertEqual(items.map(\.whole), [true])
    }

    func testUnmatchedSetRecordAndRowsOutsideExportsRefuse() async throws {
        let cases: [(ModuleType, String)] = [
            (.highlights, """
                INSERT INTO highlight_sets (id, name, translation_id, created, last_modified, module_id)
                VALUES ('extra', 'Extra', 'OTHER', 1, 1, 'outside')
                """),
            (.highlights, """
                INSERT INTO highlight_themes (set_id, color, style, name) VALUES ('blank', 'unknown', 999, 'Extra')
                """),
            (.notes, "INSERT INTO editable_modules (id, kind, name, created) VALUES ('extra', 'notes', 'Extra', 1)"),
            (.notes, """
                INSERT INTO personal_notes (id, module_id, verse_id, book, chapter, verse, content, last_modified)
                VALUES ('extra:1001001', 'extra', 1001001, 1, 1, 1, 'Extra', 1)
                """),
            (.notes, """
                INSERT INTO personal_notes (id, module_id, verse_id, book, chapter, verse, content, last_modified)
                VALUES ('wrong', 'group', 1001002, 1, 1, 2, 'Extra', 1)
                """),
            (.devotional, """
                INSERT INTO personal_devotionals
                    (id, module_id, title, tags_json, key_scriptures_json, content, created, last_modified)
                VALUES ('extra', 'outside', 'Extra', '[]', '[]', 'More', 1, 1)
                """)
        ]
        for (kind, sql) in cases {
            let store = try personal()
            try await refusal(store, kind, fields: ["item=1"]) {
                $0.hook = { step in
                    if step == .personalStaged {
                        try self.writeLibrary(store.phone.library) { try $0.execute(sql: sql) }
                    }
                }
            }
        }
    }

    func testExtraStashRefusesEvenWithAllPhoneCopiesMatched() async throws {
        let store = try personal()
        try addConflict(store)
        try await refusal(store, .notes, fields: ["conflicts=1", "conflictCopy=0"]) {
            $0.hook = { step in
                if step == .personalStaged {
                    try self.writeLibrary(store.phone.library) {
                        try $0.execute(sql: """
                            INSERT INTO sync_conflicts (kind, id, detected, payload_json)
                            SELECT kind, 'personal-notes:1001003', detected, payload_json FROM sync_conflicts
                            """)
                    }
                }
            }
        }
    }

    func testNotesRetryPreservesClaimedKindsLedger() async throws {
        let store = try personal()
        await job(store, .highlights).run(nil)
        await job(store, .devotional).run(nil)
        XCTAssertEqual(store.claimedKinds, [.highlights, .devotional])
        // Compare the stored keys by byte, including both spellings of Café.
        func otherRows() throws -> [Row] {
            let file = store.phone.library.rootURL.appendingPathComponent("UserData.sqlite")
            var config = Configuration()
            config.readonly = true
            let queue = try DatabaseQueue(path: file.path, configuration: config)
            return try queue.read {
                try Row.fetchAll($0, sql: """
                    SELECT kind, CAST(item_key AS BLOB), present_since, deleted_at FROM personal_sync_ledger
                    WHERE kind != 'note' ORDER BY kind, item_key
                    """)
            }
        }
        let before = try otherRows()
        let kinds = Set(before.map { $0["kind"] as String })
        XCTAssertTrue(kinds.contains("highlight"))
        XCTAssertTrue(kinds.contains("devotional"))
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .personalStaged { throw Killed() } }
        await conversion.run(nil)
        XCTAssertFalse(store.isClaimed(.notes))
        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .notes).run(nil)
        XCTAssertEqual(reopened.claimedKinds, [.notes, .highlights, .devotional])
        XCTAssertEqual(try otherRows(), before)
    }

    func testRepeatedFailedCompareBacksUpOnlyChangedInputs() async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        let start = ContinuousClock.now
        conversion.clock = { start }
        var failures = 0
        conversion.logBlocker = { if $0.publicText.contains(" column=1 ") { failures += 1 } }
        conversion.hook = { step in
            if step == .personalStaged {
                try self.writeLibrary(store.phone.library) {
                    try $0.execute(sql: "UPDATE editable_modules SET renamed_at = 9999 WHERE id = 'group'")
                }
            }
            if step == .differed { throw Killed() }
        }
        await conversion.run(nil)
        let parent = try store.setAsideParent()
        let stale = parent.appendingPathComponent(".lamp-conversion-backup-" + UUID().uuidString)
        let unrelated = parent.appendingPathComponent("." + UUID().uuidString)
        for folder in [stale, unrelated] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        store.conversionGate.clearRests()
        await conversion.run(nil)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        XCTAssertEqual(failures, 2)
        XCTAssertEqual(try backups(store, .notes).count, 1)
        try store.write { try LampPersonalLedgerStore.recordDeletion($0, .note, "group:1001002", at: 55) }
        store.conversionGate.clearRests()
        await conversion.run(nil)
        store.conversionGate.clearRests()
        await conversion.run(nil)
        XCTAssertEqual(failures, 4)
        let copies = try backups(store, .notes)
        XCTAssertEqual(copies.count, 2)
        let ledgers = try copies.map { try Data(contentsOf: $0.appendingPathComponent("ledger-0.json")) }
        XCTAssertEqual(Set(ledgers).count, 2)
        XCTAssertFalse(store.isClaimed(.notes))
    }
}

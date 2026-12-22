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
                          kinds: [kind], finalMode: false)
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
                try await conversion.recoverPersonalClaims(source: nil)
                XCTAssertNotEqual(obstruction, "race")
            } catch LibraryConversion.Failure.changed {
                XCTAssertEqual(obstruction, "race")
            }
            XCTAssertEqual(store.isClaimed(.highlights), obstruction == "none", obstruction)
        }
    }

    func testLaunchRecoveryRespectsEnabledKindsAndStaging() async throws {
        let store = try UserModulesFixture.empty(in: self)
        var interrupted = job(store, .highlights)
        interrupted.hook = { if $0 == .personalStaged { throw Killed() } }
        await interrupted.run(nil)
        XCTAssertTrue(fm.fileExists(atPath: interrupted.noteURL.path))
        try await store.phone.library.saveHighlightSet(.init(id: "only", name: "Only copy", translationID: "HEB1"))
        var launch = job(store, .highlights)
        launch.isSyncOff = { false }
        let manager = ModuleSyncManager.forPass(in: store)
        await launch.runAtLaunch(manager: manager, schedule: {})
        XCTAssertFalse(store.isClaimed(.highlights))
        try fm.removeItem(at: launch.noteURL)
        launch.kinds = []
        await launch.runAtLaunch(manager: manager, schedule: {})
        XCTAssertFalse(store.isClaimed(.highlights))
        launch.kinds = [.highlights]
        await launch.runAtLaunch(manager: manager, schedule: {})
        XCTAssertTrue(store.isClaimed(.highlights))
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
        _ = try await pass.run()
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

    func testUnmatchedFootnoteWordsOrderAndCountBlockWriting() async throws {
        for field in ["First|Changed", "Second|First", "First"] {
            let store = try personal()
            try repeatedFootnotes(store)
            let notes = field.split(separator: "|").enumerated().map { ["id": String($0.offset), "content": String($0.element)] }
            let json = try XCTUnwrap(StoredJSON.string(notes))
            try store.write {
                try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = ? WHERE id = 'evening'", arguments: [json])
            }
            try await refusal(store, .devotional, fields: ["flattenedFootnotes=1", "notKept=1", "columns=footnotes_json"])
        }
    }

    func testWritingLossBlocksOnlyTheRealMove() async throws {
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
            XCTAssertFalse(store.isClaimed(.devotional), field)
            XCTAssertEqual(blocked.compactMap(\.moduleID), ["journal"], field)
            let line = blocked.first?.publicText ?? ""
            XCTAssertTrue(line.contains(" \(field)=1 ") && line.contains(" notKept=1 "), line)
            try await assertEmpty(store, .devotional)
        }
    }

    func testSharedFixtureStillExercisesPlainFootnoteLoss() async throws {
        let (store, _) = try UserModulesFixture.personal(in: self)
        try await refusal(store, .devotional, fields: ["flattenedFootnotes=1", "notKept=1", "columns=footnotes_json"])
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
        configure: (inout LibraryConversion) throws -> Void = { _ in },
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> String {
        var conversion = job(store, kind)
        try configure(&conversion)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        await conversion.run(nil)
        XCTAssertFalse(store.isClaimed(kind), "\(fields)", file: file, line: line)
        let message = try XCTUnwrap(blocked.first, "\(fields)", file: file, line: line)
        for field in fields {
            XCTAssertTrue(message.split(separator: " ").contains(Substring(field)), "\(field) in \(message)", file: file, line: line)
        }
        try await assertEmpty(store, kind)
        return message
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

        var conversion = job(store, .devotional)
        conversion.kinds = [.devotional, .notes, .highlights]
        conversion.hook = { step in
            if step == .staged("journal") { try damage(store.phone.library) }
        }
        var blocked: [LibraryConversionPreflight.LogLine] = []
        conversion.logBlocker = { blocked.append($0) }
        await conversion.run(nil)
        XCTAssertEqual(store.claimedKinds, [.notes, .highlights])
        XCTAssertEqual(blocked.compactMap(\.moduleID), ["journal"])
        let fields = try XCTUnwrap(blocked.first).publicText.split(separator: " ")
        XCTAssertTrue(fields.contains("conflictCopy=1"))
        XCTAssertTrue(fields.contains("refused=1"))
        try await assertEmpty(store, .devotional)
    }

    func testWritingConflictFlatteningRefusesEachLoss() async throws {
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
            try await refusal(store, .devotional, fields: ["conflictCopy=1", "\(field)=0", "notKept=1", "columns=\(column)"])
        }
    }

    func testWritingConflictPopulatedColumnsRefuse() async throws {
        let values = ["related_ids": "'other'", "series_id": "'different'", "record_change_tag": "'tag'",
                      "subscription_id": "'subscription'", "is_read_only": "1"]
        XCTAssertEqual(Set(values.keys), Set(PersonalConversionDryRun.notKept.keys))
        for (column, value) in values {
            let store = try personal()
            try writingConflict(store) {
                if column == "related_ids" { $0.relatedDevotionals = ["other"] }
                if column == "series_id" { $0.meta.series = .init(id: "different", name: "Series", order: 1) }
            }
            try await refusal(store, .devotional, fields: ["conflictCopy=1", "notKept=1", "columns=\(column)"]) { job in
                // DevotionalConflict can't express these three portable fields.
                // Plant each in the unpacked input the compare reads.
                guard column != "related_ids", column != "series_id" else { return }
                job.copyBackup = { source, target in
                    try self.fm.copyItem(at: source, to: target)
                    let files = try self.fm.contentsOfDirectory(at: source.deletingLastPathComponent(),
                                                               includingPropertiesForKeys: nil)
                    let input = try XCTUnwrap(files.first { $0.pathExtension == "cloud" })
                    let queue = try DatabaseQueue(path: input.path)
                    try queue.write { try $0.execute(sql: "UPDATE devotional_entries SET \(column) = \(value)") }
                    try queue.close()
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

    func testNoteNotHeldRefusesByName() async throws {
        let store = try personal()
        try addConflict(store) {
            $0.verseId = 1_001_002
            $0.id = "personal-notes:1001002"
        }
        try await refusal(store, .notes, fields: ["notHeld=1", "conflictCopy=1"])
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
        try await refusal(store, .notes, fields: ["alreadyMatching=1", "conflictCopy=1"])
        try store.replacePendingModuleConflicts(moduleId: "notes", type: .notes, conflicts: [NoteConflict](), key: { $0.id })
        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .notes).run(nil)
        try await verify(reopened, kind: .notes)
    }

    func testNotHeldAndSkippedAnswersAreNamed() async throws {
        let store = try personal()
        try writingConflict(store) { $0.meta.id = "missing" }
        try await refusal(store, .devotional, fields: ["notHeld=1", "conflictCopy=1"])

        let other = try personal()
        let local = try XCTUnwrap(other.getDevotionalEntry(id: "Café")?.toDevotional())
        let cloud = try XCTUnwrap(other.getDevotionalEntry(id: "evening")?.toDevotional())
        try other.replacePendingModuleConflicts(
            moduleId: "writing", type: .devotional,
            conflicts: [DevotionalConflict(id: local.id, localEntry: local, cloudEntry: cloud)], key: { $0.id }
        )
        try await refusal(other, .devotional, fields: ["skipped=1", "conflictCopy=1"])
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
        try await refusal(store, .devotional, fields: ["conflictCopy=1", "picture=0", "columns=media_json"]) {
            $0.hook = { step in
                if step == .personalStaged {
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

    func testDamagedLocalPictureUsesPublishedDestinationOrBlocksWithPath() async throws {
        enum Destination { case absent, damaged, published }
        for state in [Destination.absent, .damaged, .published] {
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
            await conversion.synced(source: UserModulesFixture.source, storage: pass.storage, manifest: manifest)
            XCTAssertEqual(store.isClaimed(.devotional), state == .published, "\(lines)")
            XCTAssertTrue(lines.contains { $0.path == path && $0.publicText.contains("local bytes differ from the published copy") }, "\(lines)")
            XCTAssertEqual(try Data(contentsOf: local), damaged)
            if state == .published { XCTAssertEqual(try Data(contentsOf: target), original) }
            if state == .absent { XCTAssertFalse(fm.fileExists(atPath: target.path)) }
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

    func testUnsettledManifestBlocksBeforeBackup() async throws {
        let source = UserModulesFixture.source
        let path = "Notes/group.lamp"
        for deleted in [false, true] {
            let store = try personal()
            var manifest = try LampSyncLibraryManifest().recordingWrite(path, revision: "held", replacing: nil, at: 1)
            if deleted {
                manifest = try manifest.removing(path, at: 2, revision: "held")
                var records = LampSyncFileRecords()
                records.sources[source, default: .init()].files[path] = .init(installedRevision: "held")
                try store.saveLibraryRecords(records, source: source)
            }
            var conversion = job(store, .notes)
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            conversion.hook = { XCTFail("Unexpected step \($0)") }
            await conversion.synced(source: source, storage: LibraryServerStorage(server: LibraryServer()), manifest: manifest)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: unsettled", moduleID: "group")])
            XCTAssertFalse(store.isClaimed(.notes))
            XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
        }
    }

    func testInstalledKindOrFoldedIDBlocksBeforeBackup() async throws {
        for id in ["class", "daily"] {
            let (store, files) = try UserModulesFixture.personal(in: self)
            if id == "daily" {
                try store.saveModule(Module(id: "DAILY", type: .notes, name: "New", filePath: "DAILY.lamp", isEditable: true))
            }
            let file = store.documentsURL.appendingPathComponent(id + ".lamp")
            try XCTUnwrap(files.first { $0.0.hasSuffix("/\(id).lamp") }).1.write(to: file)
            try await store.phone.library.install(from: file)
            var conversion = job(store, .notes)
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            conversion.hook = { XCTFail("Unexpected step \($0)") }
            await conversion.run(nil)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: libraryOnly", moduleID: id)])
            XCTAssertFalse(store.isClaimed(.notes))
            XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
            let installed = try await store.phone.library.installedModuleFiles()
            XCTAssertEqual(installed.map { $0.module.id }, [id])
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

    func testFlipRechecksModuleSetSettlementLedgerAndConflicts() async throws {
        for (reason, check) in [("module", "modules"), ("publication", "settlement"), ("ledger", "ledger"),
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
                case "publication":
                    try store.markPendingModulePublication(moduleId: "group", type: .notes)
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

    func testSameCountDifferentTextDiscardsOnlyThisKind() async throws {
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
        XCTAssertEqual(store.claimedKinds, [.highlights])
        let modules = try await library.editableModules()
        let notes = try await library.verseNotes(reference: UserModulesFixture.verse)
        let sets = try await library.highlightSets()
        XCTAssertTrue(modules.isEmpty)
        XCTAssertTrue(notes.isEmpty)
        XCTAssertEqual(sets.count, 4)
        XCTAssertEqual(try store.getNoteEntry(id: "group:1001001")?.content, "Read together.")
    }

    func testForeignStagingIsNeverErased() async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .personalStaged { throw Killed() } }
        await conversion.run(nil)
        let before = try await store.phone.library.personalDeletionLedger()
        XCTAssertFalse(before.entries(of: .note).isEmpty)
        try store.forceResetDatabase()
        let reopened = try ModuleDatabase(at: store.fileURL)
        var retry = job(reopened, .notes)
        var blocked: [String] = []
        retry.logBlocker = { blocked.append($0.publicText) }
        await retry.run(nil)
        XCTAssertEqual(blocked, ["Library conversion notes blocked: libraryOnly"])
        XCTAssertFalse(reopened.isClaimed(.notes))
        let notes = try await reopened.phone.library.verseNotes(reference: UserModulesFixture.verse, moduleID: "group")
        XCTAssertEqual(notes.map(\.content), ["Read together."])
        let after = try await reopened.phone.library.personalDeletionLedger()
        XCTAssertEqual(after, before)
    }

    func testStagingNoteForAnotherLibraryCannotAuthorizeDiscard() async throws {
        let store = try personal()
        var conversion = job(store, .notes)
        conversion.hook = { if $0 == .personalStaged { throw Killed() } }
        await conversion.run(nil)
        XCTAssertTrue(fm.fileExists(atPath: conversion.noteURL.path))

        let replacement = try UserModulesFixture.empty(in: self)
        var foreign = LampPersonalDeletionLedger()
        foreign.recordDeletion(.note, "foreign", at: 42)
        try await replacement.phone.library.mergePersonalDeletionLedger(foreign)
        let reopened = try ModuleDatabase(at: store.fileURL)
        var retry = LibraryConversion(database: reopened, phone: replacement.phone, support: conversion.support,
                                      kinds: [.notes], finalMode: false)
        var blocked: [String] = []
        retry.logBlocker = { blocked.append($0.publicText) }
        await retry.run(nil)
        XCTAssertEqual(blocked, ["Library conversion notes blocked: libraryOnly"])
        XCTAssertFalse(reopened.isClaimed(.notes))
        let after = try await replacement.phone.library.personalDeletionLedger()
        XCTAssertEqual(after, foreign)
    }

    func testForeignLedgerAloneBlocksBeforeBackup() async throws {
        for kind in PersonalConversionPreflight.kinds {
            for item in PersonalConversionPreflight.ledgerKinds(kind) {
                let store = try personal()
                var foreign = LampPersonalDeletionLedger()
                foreign.recordDeletion(item, "foreign", at: 42)
                try await store.phone.library.mergePersonalDeletionLedger(foreign)
                var conversion = job(store, kind)
                var blocked: [String] = []
                conversion.logBlocker = { blocked.append($0.publicText) }
                await conversion.run(nil)
                XCTAssertEqual(blocked, ["Library conversion \(kind.rawValue) blocked: libraryOnly"])
                XCTAssertFalse(store.isClaimed(kind))
                XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
                XCTAssertFalse(fm.fileExists(atPath: store.documentsURL.appendingPathComponent("Set Aside").path))
                let after = try await store.phone.library.personalDeletionLedger()
                XCTAssertEqual(after, foreign)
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
            let (store, server, remote) = try await agreedNotes()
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
            let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: remote.source,
                                        deviceName: "Fixture", database: store)
            addTeardownBlock { await side.cleanUp() }
            _ = try await side.recordsForPass()
            let gathered = try await side.gather()
            let paths = Array(gathered.heldWithoutAFile) + gathered.local.map(\.path)
            XCTAssertEqual(paths.filter { $0 == classPath }, [classPath])
            XCTAssertTrue(gathered.heldWithoutAFile.contains(classPath))
            let hits = try await ModuleSearch(database: store).searchByKind(
                query: "Opening", filter: .init(types: [.notes])
            ).results
            XCTAssertEqual(hits.filter { $0.moduleId == "class" }.map(\.verseId), [UserModulesFixture.verse])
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

    func testRetryPreservesNotesWithDifferentBytesOrDate() async throws {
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
            let identity = try LampFileIdentity(regularFileAt: archive)
            let reopened = try ModuleDatabase(at: store.fileURL)
            var retry = job(reopened, .notes)
            var blocked: [LibraryConversionPreflight.LogLine] = []
            retry.logBlocker = { blocked.append($0) }
            await retry.run(remote)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: libraryOnly", moduleID: "class")],
                           "same bytes: \(sameBytes)")
            XCTAssertEqual(try LampFileIdentity(regularFileAt: archive), identity)
            XCTAssertFalse(reopened.isClaimed(.notes))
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
        retry.fileDigest = { url in
            let digest = try LampSyncContentRevision.digest(forFileAt: url)
            try self.fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: archive.path)
            return digest
        }
        await retry.run(remote)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion notes discard skipped: archive changed or missing",
                                     moduleID: "class")])
        XCTAssertEqual(try LampFileIdentity(regularFileAt: archive).modifiedSeconds, 42)
        XCTAssertFalse(reopened.isClaimed(.notes))
    }

    func testReadOnlyNotesRefuseCarriedMediaBeforeInstall() async throws {
        try await checkRefusal("invalidMedia") { bytes in
            try await self.changingArchive(bytes, sql: """
                CREATE TABLE module_media (path TEXT, size INTEGER, sha256 TEXT, bytes BLOB)
                """)
        }
    }

    func testReadOnlyNotesRetryDecompressionFailureAtSameRevision() async throws {
        let (store, server, remote) = try await agreedNotes()
        let file = await server.file(classPath)
        let original = try XCTUnwrap(file)
        await server.restore(classPath, .init(data: Data("not zlib".utf8), revision: original.revision))
        var conversion = job(store, .notes)
        let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        conversion.clock = { time.withLock { now in
            defer { now += .seconds(1) }
            return now
        } }
        var deferred: [String?] = []
        conversion.logDeferred = { deferred.append($0.moduleID) }
        conversion.logBlocker = { XCTFail($0.publicText) }
        await conversion.run(remote)
        XCTAssertEqual(deferred, ["class"])
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)

        await server.restore(classPath, original)
        await conversion.run(remote)
        let resting = await server.fetches
        XCTAssertEqual(resting, [classPath])
        time.withLock { $0 += .seconds(3600) }
        await conversion.run(remote)
        let reads = await server.fetches
        XCTAssertEqual(reads.filter { $0 == classPath }.count, 2)
        XCTAssertTrue(store.isClaimed(.notes))
    }

    func testReadOnlyNotesRememberBadArchivesPerRevision() async throws {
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
        let now = ContinuousClock.now
        conversion.clock = { now }
        conversion.hook = { if $0 == .beforeInstall("class") { XCTFail("Tried installing \(reason)") } }
        conversion.logDeferred = { XCTFail($0.publicText) }
        var blocked: [LibraryConversionPreflight.LogLine] = []
        conversion.logBlocker = { blocked.append($0) }
        await conversion.run(remote)
        await conversion.run(remote)
        let line = LibraryConversionPreflight.LogLine(publicText: "Library conversion notes blocked: \(reason)", moduleID: "class")
        XCTAssertEqual(blocked, [line, line])
        let reads = await server.fetches
        XCTAssertEqual(reads, [classPath], reason)
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)

        let revision = await server.seed(classPath, original.data)
        var records = try store.libraryRecords(source: remote.source)
        records.sources[remote.source]?.files[classPath]?.installedRevision = revision
        try store.saveLibraryRecords(records, source: remote.source)
        conversion.hook = { _ in }
        await conversion.run(remote)
        XCTAssertTrue(store.isClaimed(.notes), reason)
    }

    func testReadOnlyNotesEditedOnPhoneBlockAndNameModule() async throws {
        let (store, _, remote) = try await agreedNotes()
        // Change only the text. Counts, revision and even the timestamp still match.
        try store.write { try $0.execute(sql: "UPDATE note_entries SET content = 'My edit' WHERE module_id = 'class'") }
        var conversion = job(store, .notes)
        var blocked: [LibraryConversionPreflight.LogLine] = []
        conversion.logBlocker = { blocked.append($0) }
        await conversion.run(remote)
        XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: readOnlyRowsDiffer", moduleID: "class")])
        XCTAssertFalse(store.isClaimed(.notes))
        XCTAssertEqual(try store.getNoteEntry(id: "class:1001001")?.content, "My edit")
        try await assertEmpty(store, .notes)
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
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            conversion.hook = { if $0 == .beforeInstall("class") { XCTFail("Installed despite \(field)") } }
            await conversion.run(remote)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: readOnlyRowsDiffer",
                                           moduleID: "class")], field)
            XCTAssertFalse(store.isClaimed(.notes), field)
            try await assertEmpty(store, .notes)
        }
    }

    func testReadOnlyNotesConflictsBlockBeforeStaging() async throws {
        let (store, server, remote) = try await agreedNotes()
        let local = try XCTUnwrap(store.getNoteEntry(id: "class:1001001"))
        var cloud = local
        cloud.content = "Other reading."
        try store.replacePendingModuleConflicts(
            moduleId: "class", type: .notes,
            conflicts: [NoteConflict(id: "1001001", verseId: local.verseId, localEntry: local, cloudEntry: cloud)],
            key: { $0.id }
        )
        var conversion = job(store, .notes)
        var blocked: [LibraryConversionPreflight.LogLine] = []
        conversion.logBlocker = { blocked.append($0) }
        conversion.hook = { XCTFail("Unexpected step \($0)") }
        await conversion.run(remote)
        XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: conflicts", moduleID: "class")])
        XCTAssertFalse(store.isClaimed(.notes))
        let reads = await server.fetches
        XCTAssertTrue(reads.isEmpty)
        try await assertEmpty(store, .notes)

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

    func testReadOnlyNotesMissingOnReadNameModuleAndConversion() async throws {
        let (store, server, remote) = try await agreedNotes()
        let path = classPath
        let vanished = LibraryConversionTests.SlowStore(server: server, delay: .read) {
            try await server.delete(path, condition: .unconditional)
        }
        var conversion = job(store, .notes)
        var blocked: [LibraryConversionPreflight.LogLine] = []
        var progress: [String] = []
        conversion.logBlocker = { blocked.append($0) }
        conversion.logProgress = { progress.append($0.publicText) }
        await conversion.synced(source: remote.source, storage: vanished, manifest: remote.manifest)
        XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: readOnlyNoServerCopy", moduleID: "class")])
        XCTAssertEqual(progress.first, "Library conversion notes readOnlyNoServerCopy=1")
        XCTAssertEqual(progress.count, 2)
        XCTAssertTrue(progress.last?.hasPrefix("Library conversion notes prepared: modules=3 seconds=") == true)
        let reads = await server.fetches
        XCTAssertEqual(reads, [path])
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)
    }

    func testReadOnlyNotesWaitForListedRevisionBeforeReading() async throws {
        let (store, server, remote) = try await agreedNotes()
        await server.seed(classPath, Data("new revision".utf8))
        var conversion = job(store, .notes)
        var blocked: [LibraryConversionPreflight.LogLine] = []
        conversion.logBlocker = { blocked.append($0) }
        conversion.hook = { XCTFail("Unexpected step \($0)") }
        await conversion.run(remote)
        XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: waitingForRevision", moduleID: "class")])
        let reads = await server.fetches
        XCTAssertTrue(reads.isEmpty)
        XCTAssertFalse(store.isClaimed(.notes))
        XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
        try await assertEmpty(store, .notes)
    }

    func testReadOnlyNotesWithoutServerCopyOrSyncBlockBeforeStaging() async throws {
        for off in [false, true] {
            let (store, server, remote) = try await agreedNotes()
            if !off { try await server.delete(classPath, condition: .unconditional) }
            var conversion = job(store, .notes)
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            conversion.hook = { XCTFail("Unexpected step \($0)") }
            await conversion.run(off ? nil : remote)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion notes blocked: readOnlyNoServerCopy",
                                          moduleID: "class")], "sync off: \(off)")
            XCTAssertFalse(store.isClaimed(.notes))
            XCTAssertEqual(try store.getNoteEntry(id: "class:1001001")?.content, "Opening words.")
            XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
            XCTAssertFalse(fm.fileExists(atPath: store.documentsURL.appendingPathComponent("Set Aside").path))
            try await assertEmpty(store, .notes)
        }
    }

    private let dailyPath = "Writing/daily.lamp"

    private func agreedWriting() async throws -> (ModuleDatabase, LibraryServer, LibraryConversion.Server) {
        let (store, server, remote) = try await agreedNotes()
        try store.write { try $0.execute(sql: "UPDATE devotional_entries SET footnotes_json = NULL") }
        return (store, server, remote)
    }

    @concurrent func testInterruptedWritingFlipShowsReadOnlyFileOnce() async throws {
        for stop in [Step.installed("daily"), .beforeCommit] {
            let (store, server, remote) = try await agreedWriting()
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
            let side = PhonePassLibrary(storage: LibraryServerStorage(server: server), source: remote.source,
                                        deviceName: "Fixture", database: store)
            addTeardownBlock { await side.cleanUp() }
            _ = try await side.recordsForPass()
            let gathered = try await side.gather()
            let paths = Array(gathered.heldWithoutAFile) + gathered.local.map(\.path)
            XCTAssertEqual(paths.filter { $0 == dailyPath }, [dailyPath])
            XCTAssertTrue(gathered.heldWithoutAFile.contains(dailyPath))
            let hits = try await ModuleSearch(database: store).searchByKind(
                query: "Morning", filter: .init(types: [.devotional])
            ).results
            XCTAssertEqual(hits.filter { $0.moduleId == "daily" }.map(\.id), ["morning"])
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
            var conversion = job(store, .devotional)
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            await conversion.run(remote)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion devotional blocked: \(reason)", moduleID: "daily")])
            let reads = await server.fetches
            XCTAssertFalse(reads.contains(dailyPath))
            XCTAssertFalse(store.isClaimed(.devotional))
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
            var blocked: [LibraryConversionPreflight.LogLine] = []
            conversion.logBlocker = { blocked.append($0) }
            conversion.hook = { if $0 == .beforeInstall("daily") { XCTFail(reason) } }
            await conversion.run(remote)
            XCTAssertEqual(blocked, [.init(publicText: "Library conversion devotional blocked: \(reason)", moduleID: "daily")])
            XCTAssertFalse(store.isClaimed(.devotional))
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
            await conversion.runAtLaunch(manager: manager) {}
        }
        XCTAssertTrue(store.isClaimed(.devotional))
        XCTAssertEqual(store.phone.editableWriting?.map(\.id).sorted(), ["extra", "journal"])
    }

    func testReadOnlyWritingBlocksWholeKindBeforeStaging() async throws {
        let (store, _, _) = try await UserModulesFixture.agreedPersonal(in: self)
        var conversion = job(store, .devotional)
        var blocked: [LibraryConversionPreflight.LogLine] = []
        conversion.logBlocker = { blocked.append($0) }
        conversion.hook = { XCTFail("Unexpected step \($0)") }
        await conversion.run(nil)
        XCTAssertEqual(blocked, [.init(publicText: "Library conversion devotional blocked: readOnlyNoServerCopy", moduleID: "daily")])
        XCTAssertFalse(store.isClaimed(.devotional))
        XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
        XCTAssertFalse(fm.fileExists(atPath: store.documentsURL.appendingPathComponent("Set Aside").path))
        try await assertEmpty(store, .devotional)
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
        _ = try store.conversionGate.failed(.highlights, endpoint: nil, from: start - .seconds(1), to: start, finalMode: false)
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
        try store.markPendingModulePublication(moduleId: "group", type: .notes)
        var conversion = job(store, .notes)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        await conversion.run(nil)
        XCTAssertEqual(blocked, ["Library conversion notes blocked: pendingPublication"])
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)
    }

    func testEarlyFailuresRestBeforeRepeatingPreflight() async throws {
        for reason in ["preflight", "libraryOnly", "changed", "discard"] {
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
                if reason == "preflight" {
                    try store.markPendingModulePublication(moduleId: "group", type: .notes)
                } else if reason == "libraryOnly" {
                    var ledger = LampPersonalDeletionLedger()
                    ledger.recordDeletion(.note, "foreign", at: 1)
                    try await store.phone.library.mergePersonalDeletionLedger(ledger)
                }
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
                        XCTAssertEqual($0.changesCount, 1)
                    }
                }
            }
        }
        await conversion.synced(source: source, storage: LibraryServerStorage(server: server), manifest: .init())
        let fetches = await server.fetches
        XCTAssertEqual(fetches, agreed ? [path] : [])
        if tamper {
            XCTAssertTrue(blocked.contains { $0.contains(" column=1 ") }, "\(blocked)")
            XCTAssertFalse(store.isClaimed(.notes))
            try await assertEmpty(store, .notes)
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

    func testChangedStagedRenameTimeBlocksClaim() async throws {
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

    func testExtraStagedLedgerKeyBlocksDiscardsAndRetries() async throws {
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
        XCTAssertFalse(store.isClaimed(.notes))
        try await assertEmpty(store, .notes)
        let reopened = try ModuleDatabase(at: store.fileURL)
        await job(reopened, .notes).run(nil)
        try await verify(reopened, kind: .notes)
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
        }
        await conversion.run(nil)
        let parent = try store.setAsideParent()
        let stale = parent.appendingPathComponent(".lamp-conversion-backup-" + UUID().uuidString)
        let unrelated = parent.appendingPathComponent("." + UUID().uuidString)
        for folder in [stale, unrelated] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        await conversion.run(nil)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        XCTAssertEqual(failures, 2)
        XCTAssertEqual(try backups(store, .notes).count, 1)
        try store.write { try LampPersonalLedgerStore.recordDeletion($0, .note, "group:1001002", at: 55) }
        await conversion.run(nil)
        await conversion.run(nil)
        XCTAssertEqual(failures, 4)
        let copies = try backups(store, .notes)
        XCTAssertEqual(copies.count, 2)
        let ledgers = try copies.map { try Data(contentsOf: $0.appendingPathComponent("ledger-0.json")) }
        XCTAssertEqual(Set(ledgers).count, 2)
        XCTAssertFalse(store.isClaimed(.notes))
    }

    func testPreflightStopsBeforeBackupsOrStaging() async throws {
        let store = try personal()
        try store.saveModule(Module(id: "unpaired", type: .highlights, name: "New", filePath: "new.lamp", isEditable: true))
        var conversion = job(store, .highlights)
        var blocked: [String] = []
        conversion.logBlocker = { blocked.append($0.publicText) }
        await conversion.run(nil)
        XCTAssertEqual(blocked, ["Library conversion highlights blocked: noSet"])
        XCTAssertFalse(store.isClaimed(.highlights))
        XCTAssertFalse(fm.fileExists(atPath: conversion.noteURL.path))
    }
}

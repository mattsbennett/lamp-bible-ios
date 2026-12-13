import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class LibraryConversionTests: XCTestCase {
    private typealias Step = LibraryConversion.Step
    private let source = UserModulesFixture.source
    private let other = UserModulesFixture.otherSource
    private let review = "Quizzes/review.lamp"
    private let practice = "Quizzes/practice.lamp"
    private struct Stop: Error {}

    private func conversion(_ store: ModuleDatabase) -> LibraryConversion {
        let support = store.documentsURL.appendingPathComponent("Support")
        let phone = PhoneLibrary(rootURL: support.appendingPathComponent("Library"))
        return LibraryConversion(database: store, phone: phone, support: support, kinds: [.quiz],
                                 availableBytes: { _ in .max })
    }

    private func agreed() async throws -> (ModuleDatabase, LibraryServer, LibraryConversion.Server) {
        let (store, server, pass) = try await UserModulesFixture.agreed(in: self)
        // The editable guide is fetched on every pass in the original fixture.
        try store.write { try $0.execute(sql: "UPDATE modules SET is_editable = 0 WHERE id = 'guide'") }
        // Its picture is now visible to gather. Publish it once before measuring.
        guard case .synced(_, let report) = try await pass.run() else { throw Stop() }
        XCTAssertEqual(report.sent, ["BookMedia/guide/map.png"])
        await server.resetLog()
        let bundle = await server.file(LampSyncSettingsStore.path)
        let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
        return (store, server, .init(storage: LibraryServerStorage(server: server), manifest: manifest))
    }

    @MainActor private func quiet(_ store: ModuleDatabase, _ server: LibraryServer) async throws {
        await server.resetLog()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = LibrarySyncPass(storage: LibraryServerStorage(server: server), source: source,
                                   database: store, defaults: defaults)
        guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected migrated library") }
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

    func testProductionDoesNothing() async throws {
        XCTAssertTrue(LibraryConversion.enabledKinds.isEmpty)
        let (store, server, evidence) = try await agreed()
        let support = store.documentsURL.appendingPathComponent("Unused")
        var job = LibraryConversion(database: store, phone: PhoneLibrary(rootURL: support), support: support)
        job.hook = { XCTFail("Unexpected step \($0)") }
        await job.run(source: nil, server: nil)
        await job.failed(source: source, error: URLError(.timedOut))
        await job.synced(source: source, storage: evidence.storage, manifest: evidence.manifest)
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path))
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [])
    }

    func testFetchAndRebuild() async throws {
        for fetch in [true, false] {
            let (store, server, evidence) = try await agreed()
            let job = conversion(store)
            let before = try answers(job)
            await job.run(source: fetch ? source : nil, server: fetch ? evidence : nil)
            let gets = await server.fetches.sorted()
            XCTAssertEqual(gets, fetch ? [practice, review] : [])
            try await verify(job, server: fetch ? server : nil, expected: before)
            try await quiet(store, server)
        }
    }

    func testMissingOnServerRebuildsJustThatQuiz() async throws {
        let (store, server, evidence) = try await agreed()
        try await server.delete(review, condition: .unconditional)
        let previous = try store.syncFileRecord(source: source, path: review)
        let job = conversion(store)
        let before = try answers(job)
        await job.run(source: source, server: evidence)
        let gets = await server.fetches
        XCTAssertEqual(gets, [practice])
        try await verify(job, server: nil, expected: before)
        XCTAssertEqual(try store.syncFileRecord(source: source, path: review)?.lastRevision, previous?.lastRevision)
    }

    func testInterruptions() async throws {
        let steps: [Step] = [.preflight, .installed("practice"), .staged("practice"),
                             .installed("review"), .staged("review"), .pruned, .checked,
                             .beforeFlip, .beforeCommit, .committed, .notified]
        for fetch in [true, false] {
            let (base, _, agreedServer) = try await agreed()
            let reference = conversion(base)
            let endpoint = fetch ? source : nil
            await reference.run(source: endpoint, server: fetch ? agreedServer : nil)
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
                await job.run(source: endpoint, server: fetch ? evidence : nil)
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
                await next.run(source: endpoint, server: fetch ? evidence : nil)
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
            await job.run(source: source, server: evidence)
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
            await next.run(source: source, server: evidence)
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

    private func outage(_ job: LibraryConversion) async {
        for offset in [0, 1, 86_400] {
            await job.failed(source: source, error: URLError(.timedOut),
                             now: Date(timeIntervalSince1970: 1_700_000_000 + Double(offset)))
        }
    }

    func testOutageBlocksEntireKindWithoutActiveRecord() async throws {
        let (store, _, _) = try await agreed()
        try store.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ? AND path = ?", arguments: [source, review])
        }
        var job = conversion(store)
        let expected = try answers(job)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        await outage(job)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: needsPass", moduleID: "review")])
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertEqual(try answers(job), expected)
        let files = try await job.phone.library.installedModuleFiles()
        XCTAssertTrue(files.isEmpty)
        XCTAssertNil(try store.syncFileRecord(source: other, path: review)?.uploadedDigest)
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
                await server.seed(alias, Data())
            } else if reason != "exact" {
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
            await job.run(source: source, server: online)
            XCTAssertEqual(reachedFlip, reason == "source" || reason == "other", reason)
            XCTAssertEqual(store.isClaimed(.quiz), reason == "exact", reason)
            XCTAssertEqual(try store.syncFileRecord(source: other, path: path)?.uploadedDigest != nil,
                           reason == "exact", reason)
        }
    }

    func testRebuiltWhileHeld() async throws {
        let (store, server, evidence) = try await agreed()
        let before = try answers(conversion(store))
        // Make the rebuilt bytes observably different even with deterministic packing.
        try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'Offline' WHERE id = 'review'") }
        let offline = try answers(conversion(store))
        XCTAssertNotEqual(offline, before)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let error = WebDAVError.networkError(URLError(.notConnectedToInternet))
        for offset in [0, 1, 86_399] {
            await conversion(store).failed(source: source, error: error, now: start.addingTimeInterval(Double(offset)))
            XCTAssertFalse(store.isClaimed(.quiz))
        }
        let job = conversion(try ModuleDatabase(at: store.fileURL))
        await job.failed(source: source, error: error, now: start.addingTimeInterval(86_400))
        try await verify(job, server: nil, expected: offline)
        let noGets = await server.fetches
        XCTAssertEqual(noGets, [])
        let next = conversion(try ModuleDatabase(at: store.fileURL))
        try await next.phone.load()
        try await quiet(next.database, server)
        await server.resetLog()
        await next.synced(source: source, storage: evidence.storage, manifest: evidence.manifest)
        let gets = await server.fetches.sorted()
        XCTAssertEqual(gets, [practice, review])
        try await verify(next, server: server, expected: before)
        await server.resetLog()
        await next.synced(source: source, storage: evidence.storage, manifest: evidence.manifest)
        let repeats = await server.fetches
        XCTAssertEqual(repeats, [])
    }

    @MainActor private func migrated(
        _ job: LibraryConversion, _ server: LibraryServer, fail: Bool = false
    ) async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pass = LibrarySyncPass(storage: LibraryServerStorage(server: server), source: source,
                                   database: job.database, defaults: defaults)
        if fail { await server.failNextRevision(of: LampSyncSettingsStore.path) }
        do {
            let outcome = try await pass.runIfMigrated(conversion: job, knownArchiveRevision: fail ? "\"old\"" : nil)
            XCTAssertFalse(fail)
            guard case .synced = outcome else { return XCTFail("Expected a settled pass") }
        } catch let error as URLError where fail && error.code == .timedOut {}
    }

    func testRunIfMigratedConvertsOnSettlementAndThirdFailure() async throws {
        for fail in [false, true] {
            let (store, server, _) = try await agreed()
            let job = conversion(store)
            let expected = try answers(job)
            if fail {
                for time in [1_700_000_000, 1_700_000_001] {
                    await job.failed(source: source, error: URLError(.timedOut),
                                     now: Date(timeIntervalSince1970: Double(time)))
                }
            }
            XCTAssertFalse(store.isClaimed(.quiz))
            try await migrated(job, server, fail: fail)
            try await verify(job, server: fail ? nil : server, expected: expected)
            let quizzes = await server.fetches.filter { $0.hasPrefix("Quizzes/") }.sorted()
            XCTAssertEqual(quizzes, fail ? [] : [practice, review])
        }
    }

    private func markers(_ store: ModuleDatabase) throws -> [String] {
        try store.read { try String.fetchAll($0, sql: "SELECT path FROM library_refetches ORDER BY path") }
    }

    func testRefetchInterruptionsRecoverBeforePass() async throws {
        for stop in [Step.refetching("review"), .refetched("review"), .rebased("review")] {
            let (store, server, evidence) = try await agreed()
            var job = conversion(store)
            let original = try answers(job)
            try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'Offline' WHERE id = 'review'") }
            await outage(job)
            let rebuilt = try XCTUnwrap(store.syncFileRecord(source: source, path: review)?.uploadedDigest)
            let remote = await server.file(review)
            let fetched = LibrarySyncPass.digest(try XCTUnwrap(remote).data)
            XCTAssertNotEqual(rebuilt, fetched)
            var reached = false
            job.hook = { step in
                if step == stop { reached = true; throw Stop() }
            }
            await job.run(source: source, server: evidence)
            XCTAssertTrue(reached)
            let next = conversion(try ModuleDatabase(at: store.fileURL))
            let installed = stop != .refetching("review")
            XCTAssertEqual(try markers(next.database), stop == .rebased("review") ? [] : [review])
            XCTAssertEqual(try next.database.syncFileRecord(source: source, path: review)?.uploadedDigest,
                           stop == .rebased("review") ? fetched : rebuilt)
            await server.resetLog()
            // Fail the very first HEAD. The repair must already have happened,
            // without requiring another successful pass or another download.
            try await migrated(next, server, fail: true)
            XCTAssertEqual(try markers(next.database), [])
            for endpoint in [source, other] {
                XCTAssertEqual(try next.database.syncFileRecord(source: endpoint, path: review)?.uploadedDigest,
                               installed ? fetched : rebuilt)
            }
            try await migrated(next, server)
            let gets = await server.fetches.filter { $0.hasPrefix("Quizzes/") }
            XCTAssertEqual(gets, installed ? [] : [review])
            try await verify(next, server: server, expected: original)
        }
    }

    private func interruptedReplacement() async throws -> (LibraryConversion, LibraryServer, LibraryConversion.Server) {
        let (store, server, evidence) = try await agreed()
        var job = conversion(store)
        try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'Offline' WHERE id = 'review'") }
        await outage(job)
        var reached = false
        job.hook = { step in
            if step == .refetched("review") { reached = true; throw Stop() }
        }
        await job.run(source: source, server: evidence)
        XCTAssertTrue(reached)
        let next = conversion(try ModuleDatabase(at: store.fileURL))
        XCTAssertEqual(try markers(next.database), [review])
        return (next, server, evidence)
    }

    func testRecoveryFailureAndUndecodableNoteStillSyncPersonalData() async throws {
        let (job, server, _) = try await interruptedReplacement()
        let store = job.database
        let rebuilt = try XCTUnwrap(store.syncFileRecord(source: source, path: review)?.uploadedDigest)
        let remote = await server.file(review)
        let fetched = LibrarySyncPass.digest(try XCTUnwrap(remote).data)
        XCTAssertNotEqual(rebuilt, fetched)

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
        XCTAssertEqual(try markers(store), [review])

        // Make deletion fail after the UPDATE. Both writes must roll back.
        try store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_recovery BEFORE DELETE ON library_refetches
                BEGIN SELECT RAISE(ABORT, 'keep marker'); END
                """)
        }
        try await syncNote(1_001_005)
        XCTAssertEqual(try markers(store), [review])
        for endpoint in [source, other] {
            XCTAssertEqual(try store.syncFileRecord(source: endpoint, path: review)?.uploadedDigest, rebuilt)
        }
        try store.write { try $0.execute(sql: "DROP TRIGGER refuse_recovery") }

        // Recovery must be able to finish without decoding the staging cache.
        try Data("bad note".utf8).write(to: job.noteURL)
        try await syncNote(1_001_006)
        XCTAssertEqual(try markers(store), [])
        for endpoint in [source, other] {
            XCTAssertEqual(try store.syncFileRecord(source: endpoint, path: review)?.uploadedDigest, fetched)
        }
    }

    func testUnrecognizedReplacementKeepsMarkerAndBlocksRefetch() async throws {
        for change in ["removed", "edited", "record"] {
            let (next, server, evidence) = try await interruptedReplacement()
            var job = next
            let store = job.database
            let before = try store.syncFileRecord(source: other, path: review)?.uploadedDigest
            if change == "removed" {
                try await job.phone.library.remove(moduleID: "review")
            } else if change == "record" {
                try store.write { db in
                    try db.execute(sql: "UPDATE sync_file_records SET last_revision = 'new' WHERE source = ? AND path = ?",
                                   arguments: [source, review])
                }
            } else {
                try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'Hand edit' WHERE id = 'review'") }
                try await ModuleRebuild.withDatabase(kind: .quiz, moduleID: "review", from: store.fileURL) {
                    _ = try await job.phone.library.installReporting(compiledDatabaseAt: $0)
                }
            }
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            await server.resetLog()
            await job.run(source: source, server: evidence)
            XCTAssertEqual(try markers(store), [review])
            XCTAssertEqual(try store.syncFileRecord(source: other, path: review)?.uploadedDigest, before)
            let reason = change == "record" ? "changedRecord" : "changed"
            XCTAssertEqual(lines, [.init(publicText: "Library refetch quiz blocked: \(reason)", moduleID: "review")])
            let gets = await server.fetches
            XCTAssertEqual(gets, [])
        }
    }

    func testManifestMemberSurvivesListingGapAndStaleRefetchesExpire() async throws {
        for reason in ["held", "gone", "moved", "removed", "switched"] {
            let (store, server, evidence) = try await agreed()
            let job = conversion(store)
            let revision = try XCTUnwrap(store.syncFileRecord(source: source, path: review)?.lastRevision)
            let manifest = try evidence.manifest.recordingWrite(review, revision: revision, replacing: nil, at: 123)
            // Empty listing, same manifest. Both quizzes can be rebuilt,
            // but only the member at its old revision should be fetched later.
            await job.synced(source: source, storage: LibraryServerStorage(server: LibraryServer()), manifest: manifest)
            XCTAssertTrue(store.isClaimed(.quiz))
            if reason == "moved" {
                try store.write { db in
                    try db.execute(sql: "UPDATE sync_file_records SET last_revision = 'new' WHERE path = ? AND source = ?",
                                   arguments: [review, source])
                }
            } else if reason == "gone" {
                try await server.delete(review, condition: .unconditional)
            } else if reason == "removed" {
                try await job.phone.library.remove(moduleID: "review")
            }
            await job.synced(source: reason == "switched" ? other : source, storage: evidence.storage,
                             manifest: reason == "gone" ? .init() : manifest)
            let gets = await server.fetches
            XCTAssertEqual(gets.contains(review), reason == "held", reason)
            if reason == "gone" {
                let files = try await job.phone.library.installedModuleFiles()
                XCTAssertTrue(files.contains { $0.module.id == "review" })
            }
            await server.whileListing("Quizzes") { XCTFail("Kept a stale refetch for \(reason)") }
            await job.run(source: source, server: evidence)
        }
    }

    func testOutageNeedsThreeSettledFailuresAtOneSource() async throws {
        let (store, _, _) = try await agreed()
        let job = conversion(store)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let error = URLError(.timedOut)
        await job.failed(source: source, error: error, now: start)
        await job.failed(source: source, error: error, now: start.addingTimeInterval(86_400))
        XCTAssertFalse(store.isClaimed(.quiz))
        await job.failed(source: source, error: WebDAVError.authenticationRequired, now: start.addingTimeInterval(86_401))
        await job.failed(source: source, error: error, now: start.addingTimeInterval(86_402))
        XCTAssertFalse(store.isClaimed(.quiz))
        try store.markPendingModulePublication(moduleId: "notes", type: .notes)
        await job.failed(source: source, error: error, now: start.addingTimeInterval(86_403))
        try store.clearPendingModulePublication(moduleId: "notes")
        for offset in [86_404, 172_805] {
            await job.failed(source: source, error: error, now: start.addingTimeInterval(Double(offset)))
            XCTAssertFalse(store.isClaimed(.quiz))
        }
        await job.failed(source: source, error: error, now: start.addingTimeInterval(172_806))
        XCTAssertTrue(store.isClaimed(.quiz))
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
        await job.run(source: nil, server: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    func testRefusalAfterPreflightBlocksOnceAndLeavesKindUnclaimed() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        var lines: [LibraryConversionPreflight.LogLine] = []
        job.logBlocker = { lines.append($0) }
        job.hook = { step in
            if step == .preflight {
                try store.write {
                    try $0.execute(sql: "UPDATE quiz_modules SET age_groups_json = NULL WHERE id = 'review'")
                }
            }
        }
        await job.run(source: nil, server: nil)
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: notRebuildable age_groups_json",
                                     moduleID: "review")])
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertNotNil(try store.getQuizModule(id: "practice"))
        job.hook = { XCTFail("Retried a blocked rebuild: \($0)") }
        await job.run(source: nil, server: nil)
        XCTAssertEqual(lines.last, .init(publicText: "Library conversion quiz blocked: missingAgeGroups", moduleID: "review"))
        XCTAssertFalse(store.isClaimed(.quiz))
    }

    func testPreflightBlockers() async throws {
        for reason in ["transition", "publication", "manifest", "work", "collision", "invalid", "path",
                       "pending", "lowSpace", "listed", "tombstone", "revision", "otherSource"] {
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
            case "listed", "tombstone":
                try execute("DELETE FROM sync_file_records WHERE source = ? AND path = ?", [source, review])
                if reason == "tombstone" {
                    try await server.delete(review, condition: .unconditional)
                    manifest = try manifest.removing(review, at: Int64.max - 1, revision: "old")
                }
            default:
                _ = await server.seed(review, Data())
            }
            if reason == "path" {
                let reports = try LibraryConversionPreflight.read(store, source: source, availableBytes: .max)
                XCTAssertTrue(reports.first { $0.kind == .quiz }?.blockers.contains(.pathMismatch) == true)
            }
            var passed = false
            var lines: [LibraryConversionPreflight.LogLine] = []
            job.logBlocker = { lines.append($0) }
            job.hook = { if $0 == .preflight { passed = true } }
            await job.synced(source: source, storage: online.storage, manifest: manifest)
            if reason == "tombstone" {
                XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: tombstoned", moduleID: "review")])
            }
            XCTAssertEqual(passed, reason == "otherSource", reason)
            XCTAssertEqual(store.isClaimed(.quiz), reason == "otherSource", reason)
            XCTAssertNotNil(try store.getQuizModule(id: "review"))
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
            await job.run(source: source, server: evidence)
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
            await job.run(source: source, server: evidence)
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
        await job.run(source: nil, server: nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        store.conversionGate.endEdit(.quiz)
        job.hook = { step in
            if step == .preflight {
                XCTAssertThrowsError(try store.deleteQuizModule(id: "review"))
                try store.conversionGate.beginEdit(.plan)
                store.conversionGate.endEdit(.plan)
            }
        }
        await job.run(source: nil, server: nil)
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
            await job.run(source: nil, server: nil)
            XCTAssertTrue(rolledBack)
            XCTAssertFalse(store.isClaimed(.quiz))
            try store.deleteQuizModule(id: "review")
            if removeAll { try store.deleteQuizModule(id: "practice") }
            var next = conversion(try ModuleDatabase(at: store.fileURL))
            next.logBlocker = { XCTFail("Unexpected blocker \($0)") }
            await next.run(source: nil, server: nil)
            XCTAssertTrue(next.database.isClaimed(.quiz))
            XCTAssertEqual(try next.phone.installedModules().map { $0.module.id }, removeAll ? [] : ["practice"])
        }
    }

    func testVerifiedCacheHitRestoresStagingPermission() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        job.hook = { if $0 == .pruned { throw Stop() } }
        await job.run(source: nil, server: nil)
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
        await job.run(source: nil, server: nil)
        XCTAssertTrue(steps.contains(.beforeCommit))
        XCTAssertFalse(steps.contains(.installed("review")))
        try store.deleteQuizModule(id: "review")
        job.hook = { _ in }
        await job.run(source: nil, server: nil)
        XCTAssertTrue(store.isClaimed(.quiz))
        let kept = try quizEntries()
        XCTAssertEqual(kept.count, 1)
        XCTAssertNil(kept.first?["stagedIn"])
    }

    func testResetAtSamePathBlocksPruningUnclaimedStagedFiles() async throws {
        let store = try UserModulesFixture.settled(in: self)
        var job = conversion(store)
        job.hook = { if $0 == .staged("review") { throw Stop() } }
        await job.run(source: nil, server: nil)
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
        await job.run(source: nil, server: nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        XCTAssertEqual(lines, [.init(publicText: "Library conversion quiz blocked: libraryOnly", moduleID: "review")])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0.fileURL) }, before)
    }

    func testSetAsideAndPartialRefillPreserveLibraryCopies() async throws {
        let store = try UserModulesFixture.settled(in: self)
        let original = conversion(store)
        await original.run(source: nil, server: nil)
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
            await job.run(source: nil, server: nil)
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
            await job.run(source: nil, server: nil)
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
            await job.run(source: nil, server: nil)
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
        await job.run(source: nil, server: nil)
        XCTAssertFalse(store.isClaimed(.quiz))
        let files = try await job.phone.library.installedModuleFiles()
        XCTAssertEqual(files.map { $0.module.kind }, [.plan])
    }

    func testBudgetResumesFromNote() async throws {
        let (store, server, evidence) = try await agreed()
        let expected = try answers(conversion(store))
        var job = conversion(store)
        var instant = ContinuousClock.now
        job.clock = { instant }
        job.hook = { if $0 == .staged("practice") { instant += .seconds(21) } }
        await job.run(source: source, server: evidence)
        XCTAssertFalse(store.isClaimed(.quiz))
        let first = await server.fetches
        XCTAssertEqual(first, [practice])
        var next = conversion(store)
        var digested: [URL] = []
        next.fileDigest = { url in
            digested.append(url)
            return try LampSyncContentRevision.digest(forFileAt: url)
        }
        await next.run(source: source, server: evidence)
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

    private func seedCarriedTable(_ store: ModuleDatabase, _ server: LibraryServer) async throws -> Data {
        let remote = await server.file(review)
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
        let body = try Data(contentsOf: archive)
        let revision = await server.seed(review, body)
        try store.write { db in
            try db.execute(sql: "UPDATE sync_file_records SET last_revision = ? WHERE source = ? AND path = ?",
                           arguments: [revision, source, review])
        }
        return body
    }

    func testInterruptedRefetchUsesStrippedDigest() async throws {
        let (store, server, evidence) = try await agreed()
        let body = try await seedCarriedTable(store, server)
        var job = conversion(store)
        let expected = try answers(job)
        try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'Offline' WHERE id = 'review'") }
        await outage(job)
        var reached = false
        job.hook = { step in
            if step == .refetched("review") { reached = true; throw Stop() }
        }
        await job.run(source: source, server: evidence)
        XCTAssertTrue(reached)
        let next = conversion(try ModuleDatabase(at: store.fileURL))
        await next.run(source: source, server: nil)
        try await verify(next, server: nil, expected: expected)
        XCTAssertNotEqual(try next.database.syncFileRecord(source: source, path: review)?.uploadedDigest,
                          LibrarySyncPass.digest(body))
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
        await job.run(source: source, server: evidence)
        XCTAssertEqual(paths, evidence.manifest.paths.sorted())
        XCTAssertTrue(paths.contains("BookMedia/guide/map.png"))
        XCTAssertEqual(lines, [.init(publicText: "Library conversion pictures skipped: 1", moduleID: "review")])
        try await verify(job, server: nil, expected: expected)
        XCTAssertNotEqual(try store.syncFileRecord(source: source, path: review)?.uploadedDigest, LibrarySyncPass.digest(body))
        let hasMedia = try job.phone.read(moduleID: "review", kind: .quiz) { try $0.tableExists("module_media") }
        XCTAssertFalse(hasMedia)
    }
}

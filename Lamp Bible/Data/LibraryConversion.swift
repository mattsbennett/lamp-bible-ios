import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Files staged for an unclaimed kind are disposable. Only usermodules.db
/// decides which store owns a kind, including on the first launch after a kill.
struct LibraryConversion {
    static let enabledKinds: [ModuleType] = []
    static let live = LibraryConversion(
        database: .shared, phone: .shared,
        support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    )

    @MainActor static let launchTask = Task {
        guard !enabledKinds.isEmpty else { return }
        await PhoneLibrary.launchTask.value
        await SearchIndexMaintenance.waitUntilFinished()
        let off = await Task.detached {
            (UserDatabase.shared.getSyncSettings() ?? .default).backend == .none
        }.value
        let manager = ModuleSyncManager.shared
        guard off, !manager.isSyncing else { return }
        manager.isSyncing = true
        defer { manager.isSyncing = false }
        await live.run(source: nil, server: nil)
    }

    /// The pass gate serializes conversions. A hand import or removal can
    /// already be in flight when that gate is taken, including across awaits.
    final class Gate {
        private struct State {
            var converting: ModuleType?
            var edits: [ModuleType: Int] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func beginEdit(_ kind: ModuleType) throws {
            try state.withLock {
                guard $0.converting != kind else { throw SyncError.alreadyRunning }
                $0.edits[kind, default: 0] += 1
            }
        }

        func endEdit(_ kind: ModuleType) {
            state.withLock { $0.edits[kind, default: 0] -= 1 }
        }

        func begin(_ kind: ModuleType) throws {
            try state.withLock {
                guard $0.converting == nil, $0.edits[kind, default: 0] == 0 else { throw SyncError.alreadyRunning }
                $0.converting = kind
            }
        }

        func end() { state.withLock { $0.converting = nil } }
    }

    enum Step: Equatable {
        case preflight, installed(String), staged(String), pruned, checked, beforeFlip, beforeCommit, committed, notified
    }

    enum Failure: Error {
        case blocked, changed, identity, incomplete, counts, expired, unsupported
    }

    struct Server {
        let storage: any LampSyncRemoteStore
        let manifest: LampSyncLibraryManifest
    }

    private struct Outage: Codable {
        let endpoint: String
        let first: Date
        var count: Int
    }

    private enum Method: String, Codable { case fetched, rebuilt, rebuiltWhileHeld }

    private struct Entry: Codable {
        let id: String
        let path: String
        let endpoint: String?
        let recorded: Bool
        let revision: String?
        let method: Method
        let fingerprint: String
        var digest: String
    }

    private struct Note: Codable {
        var outage: Outage?
        var entries: [String: [Entry]] = [:]
    }

    let database: ModuleDatabase
    let phone: PhoneLibrary
    let support: URL
    var kinds = enabledKinds
    var availableBytes: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:)
    var logBlocker: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    var hook: (Step) throws -> Void = { _ in }
    var clock: () -> ContinuousClock.Instant = { .now }

    private var library: LampLibrary { phone.conversionLibrary }
    var noteURL: URL { support.appendingPathComponent(".lamp-conversion-staging.json") }

    private func load() -> Note {
        guard let data = try? Data(contentsOf: noteURL, options: .mappedIfSafe),
              let note = try? JSONDecoder().decode(Note.self, from: data) else { return Note() }
        return note
    }

    private func save(_ note: Note) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONEncoder().encode(note).write(to: noteURL, options: .atomic)
    }

    private func endpoint(_ source: String) -> String {
        LibrarySyncPass.digest(Data(source.utf8))
    }

    @concurrent func synced(source: String, storage: any LampSyncRemoteStore, manifest: LampSyncLibraryManifest) async {
        guard !kinds.isEmpty else { return }
        var note = load()
        if note.outage != nil {
            note.outage = nil
            try? save(note)
        }
        await run(source: source, server: Server(storage: storage, manifest: manifest))
    }

    private func unreachable(_ error: Error) -> Bool {
        if case WebDAVError.networkError(let underlying) = error { return unreachable(underlying) }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed: return true
        default: return false
        }
    }

    @concurrent func failed(source: String, error: Error, now: Date = Date()) async {
        guard kinds.contains(where: { !database.isClaimed($0) }), !Task.isCancelled else { return }
        var note = load()
        do {
            guard unreachable(error), try settled(source: source) else {
                if note.outage != nil {
                    note.outage = nil
                    try save(note)
                }
                return
            }
            let key = endpoint(source)
            var outage = note.outage ?? Outage(endpoint: key, first: now, count: 0)
            if outage.endpoint != key || now < outage.first {
                outage = Outage(endpoint: key, first: now, count: 0)
            }
            if outage.count < 3 { outage.count += 1 }
            note.outage = outage
            try save(note)
            guard outage.count >= 3, now.timeIntervalSince(outage.first) >= 86_400 else { return }
            await run(source: source, server: nil)
        } catch {
            Logger().error("Library conversion deferred: \(PhoneLibrary.errorCase(error), privacy: .public)")
        }
    }

    private func settled(source: String) throws -> Bool {
        guard !LibrarySyncPass.hasStoredWork(librarySource: source, database: database) else { return false }
        return try database.read { db in
            try LibraryConversionPreflight.blockers(in: db, source: source).isEmpty &&
                Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM sync_file_records WHERE source = ? AND pending_revision IS NOT NULL)
                    """, arguments: [source]) == false
        }
    }

    @concurrent func run(source: String?, server: Server?) async {
        guard !kinds.isEmpty else { return }
        let deadline = clock() + .seconds(20)
        for kind in kinds {
            guard !Task.isCancelled, clock() < deadline else { return }
            do {
                try await convert(kind, source: source, server: server, deadline: deadline)
            } catch Failure.blocked {
                // Preflight logged the blocker.
            } catch ModuleRebuild.Failure.notRebuildable(let kind, let id, let column) {
                // The source changed after preflight. Leave the whole kind unclaimed.
                logBlocker(.init(publicText: "Library conversion \(kind.rawValue) blocked: notRebuildable \(column)",
                                 moduleID: id))
            } catch {
                Logger().error("Library conversion \(kind.rawValue, privacy: .public) deferred: \(PhoneLibrary.errorCase(error), privacy: .public)")
            }
        }
    }

    private func checkpoint(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard clock() < deadline else { throw Failure.expired }
    }

    // Folder stores list names without revisions. Match the bundle pass's
    // fallback order, then verify the revision of the actual download.
    private func listing(
        _ kind: ModuleType, server: Server?, deadline: ContinuousClock.Instant
    ) async throws -> [LampSyncRemoteEntry] {
        guard let server else { return [] }
        let folder = kind.libraryFolder + "/"
        let items = try await server.storage.list(directory: folder) ?? []
        var files: [LampSyncRemoteEntry] = []
        for item in items where !item.isDirectory {
            try checkpoint(deadline)
            let path = folder + item.name
            let member = server.manifest.entry(at: path)
            var revision = item.revision ?? (member?.isMember == true ? member?.revision : nil)
            if revision == nil { revision = try await server.storage.revision(path: path) }
            files.append(.init(path: path, name: item.name, isDirectory: false, revision: revision,
                               modifiedAt: item.modifiedAt, size: item.size))
        }
        return files
    }

    private func convert(
        _ kind: ModuleType, source: String?, server: Server?, deadline: ContinuousClock.Instant
    ) async throws {
        try database.conversionGate.begin(kind)
        defer { database.conversionGate.end() }
        try ModuleRebuild.clearTemporaryFiles()
        var note = load()
        let claimed = database.isClaimed(kind)
        if claimed {
            guard let source, server != nil, note.entries[kind.rawValue]?.contains(where: {
                $0.method == .rebuiltWhileHeld && $0.endpoint == endpoint(source)
            }) == true else { return }
        }

        // Core returns the committed manifest, but its listing is private.
        // Refresh just this folder and require the GET to agree with it.
        let listing = try await self.listing(kind, server: server, deadline: deadline)
        let paths = Set(listing.map { LampExactID($0.path) })
        let evidence = server.map { LibraryConversionPreflight.Server(manifest: $0.manifest, listedPaths: paths) }
        let generation = database.generation
        if claimed {
            if let server, let source {
                try await refetch(kind, source: source, server: server, listing: listing,
                                  note: &note, deadline: deadline)
            }
            return
        }
        let reports = try LibraryConversionPreflight.read(
            database, source: source, availableBytes: availableBytes(database.fileURL), server: evidence
        )
        guard let report = reports.first(where: { $0.kind == kind }) else { throw Failure.unsupported }
        if let blocker = report.blockers.first {
            logBlocker(.init(
                publicText: "Library conversion \(kind.rawValue) blocked: \(blocker.rawValue)",
                moduleID: report.modules.first { $0.blockers.contains(blocker) }?.id
            ))
            throw Failure.blocked
        }
        let installed = try await library.installedModuleFiles()
        let ids = Set(report.modules.map { LampExactID($0.id) })
        guard ids.count == report.count else { throw Failure.changed }
        guard !installed.contains(where: { $0.module.kind != kind && ids.contains(LampExactID($0.module.id)) })
        else { throw Failure.identity }

        let records = try source.map { try database.libraryRecords(source: $0) }
        let planned = try report.modules.map { module -> Entry in
            try checkpoint(deadline)
            let path = try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: module.id)
            let record = source.flatMap { records?.record(path, in: $0) }
            let revision = record?.installedRevision
            let method: Method
            if let remote = listing.first(where: { LampExactID.same($0.path, path) }) {
                guard let revision, LampSyncConditionalWrite.namesSameRevision(remote.revision, revision)
                else { throw Failure.changed }
                method = .fetched
            } else {
                method = server == nil && revision != nil ? .rebuiltWhileHeld : .rebuilt
            }
            let fingerprint = try database.read { try self.fingerprint(kind, id: module.id, in: $0) }
            return Entry(id: module.id, path: path, endpoint: source.map(endpoint), recorded: record != nil,
                         revision: revision, method: method, fingerprint: fingerprint, digest: "")
        }
        try hook(.preflight)
        var staged: [Entry] = []
        for var entry in planned {
            try checkpoint(deadline)
            if let cached = note.entries[kind.rawValue]?.first(where: {
                LampExactID.same($0.path, entry.path) && LampExactID.same($0.id, entry.id) &&
                $0.endpoint == entry.endpoint && $0.recorded == entry.recorded &&
                LampExactID.same($0.revision, entry.revision) &&
                $0.method == entry.method && $0.fingerprint == entry.fingerprint
            }), let file = file(entry.id, kind, in: installed),
               try digest(file) == cached.digest {
                staged.append(cached)
                continue
            }
            if let server, entry.method == .fetched {
                try await fetch(entry, kind: kind, server: server, listing: listing)
            } else {
                try await ModuleRebuild.withDatabase(kind: kind, moduleID: entry.id, from: database.fileURL) {
                    _ = try await library.installReporting(compiledDatabaseAt: $0)
                }
            }
            try hook(.installed(entry.id))
            guard let file = file(entry.id, kind, in: try await library.installedModuleFiles())
            else { throw Failure.incomplete }
            entry.digest = try digest(file)
            staged.append(entry)
            note.entries[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
            note.entries[kind.rawValue, default: []].append(entry)
            try save(note)
            try hook(.staged(entry.id))
        }

        try checkpoint(deadline)
        for extra in installed where extra.module.kind == kind && !ids.contains(LampExactID(extra.module.id)) {
            try await library.remove(moduleID: extra.module.id)
        }
        note.entries[kind.rawValue] = staged
        try save(note)
        try hook(.pruned)
        try await phone.load()
        let files = try phone.installedModules().filter { $0.module.kind == kind }
        guard files.count == staged.count else { throw Failure.incomplete }
        for entry in staged {
            try checkpoint(deadline)
            guard let installed = file(entry.id, kind, in: files), try digest(installed) == entry.digest
            else { throw Failure.incomplete }
            try checkCounts(kind, id: entry.id)
        }
        try hook(.checked)
        try checkpoint(deadline)
        try hook(.beforeFlip)
        try flip(kind, staged, source: source, generation: generation)
        try hook(.committed)
        await notify(kind)
        try hook(.notified)
    }

    private func file(_ id: String, _ kind: ModuleType, in files: [LampInstalledModuleFile]) -> LampInstalledModuleFile? {
        files.first { $0.module.kind == kind && LampExactID.same($0.module.id, id) }
    }

    private func digest(_ file: LampInstalledModuleFile) throws -> String {
        try LampSyncContentRevision.digest(forFileAt: file.fileURL)
    }

    private func notify(_ kind: ModuleType) async {
        guard database.isAppDatabase else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .libraryModulesDidChange, object: nil,
                userInfo: [LibraryModulesChange.typesKey: Set([kind])])
        }
    }

    private func fetch(
        _ entry: Entry, kind: ModuleType, server: Server, listing: [LampSyncRemoteEntry]
    ) async throws {
        try await LampSyncScratchFile.with { scratch in
            let folder = scratch.deletingLastPathComponent()
            let archive = scratch.appendingPathExtension("lamp")
            guard let body = try await server.storage.read(path: entry.path, into: archive),
                  let revision = entry.revision, LampSyncConditionalWrite.namesSameRevision(body.revision, revision)
            else { throw Failure.changed }
            try Task.checkCancellation()
            // Canonical read-only .lamp files cannot use a filename fallback.
            // Inspect on disk so media preparation can use the same unpack.
            try LampZlib.decompress(fileAt: archive, to: scratch, maximumBytes: LampZlib.largestModule)
            let content = try LampPortableModuleInspector.inspect(databaseAt: scratch)
            guard content.kind == kind, LampExactID.same(content.id, entry.id),
                  LampSyncModuleFiles.matchesContentIdentity(listedID: entry.id, contentID: content.id, isNotes: false)
            else { throw Failure.identity }
            try LampPortableModuleInspector.validateOwnership(
                databaseURL: scratch, expectedID: entry.id, kind: kind, verifyIntegrity: false
            )
            let prepared = try LampModuleMedia.prepare(
                databaseAt: scratch, moduleID: entry.id, kind: kind,
                stagingFolder: folder.appendingPathComponent("media"),
                beforeStaging: { try ModuleSyncManager.requireFreeSpace($0, at: folder) }
            )
            guard let stripped = prepared.strippedDatabaseURL else {
                try FileManager.default.removeItem(at: scratch)
                _ = try await library.installReporting(from: archive)
                return
            }
            var placed: [LampModuleMedia.Placed] = []
            do {
                _ = try ModuleSyncManager.forPass(in: database).placeCarriedMedia(
                    prepared, of: entry.id, type: kind, libraryPaths: listing.map(\.path),
                    stagingFolder: folder.appendingPathComponent("placing"), placed: &placed
                )
                _ = try await library.installReporting(compiledDatabaseAt: stripped)
            } catch {
                placed.forEach { $0.removeIfStillHere() }
                throw error
            }
        }
    }

    // The old store can be reimported between passes without changing either
    // the registry ID or the number of questions. Bind cached work to its rows.
    private func fingerprint(_ kind: ModuleType, id: String, in db: Database) throws -> String {
        guard kind == .quiz, let header = try QuizModule.fetchOne(db, key: id) else { throw Failure.changed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        hash.update(data: try encoder.encode(header))
        let rows = try QuizQuestion.filter(Column("quiz_module_id") == id).order(Column("id")).fetchCursor(db)
        while let row = try rows.next() { hash.update(data: try encoder.encode(row)) }
        return Data(hash.finalize()).base64EncodedString()
    }

    private func checkCounts(_ kind: ModuleType, id: String) throws {
        guard kind == .quiz else { throw Failure.unsupported }
        let counts = try database.read { db in
            (headers: try QuizModule.filter(Column("id") == id).fetchCount(db),
             questions: try QuizQuestion.filter(Column("quiz_module_id") == id).fetchCount(db))
        }
        try phone.read(moduleID: id, kind: kind) { db in
            guard try QuizModule.fetchCount(db) == counts.headers, try QuizModule.fetchOne(db, key: id) != nil,
                  try QuizQuestion.fetchCount(db) == counts.questions else { throw Failure.counts }
        }
    }

    private func rebase(_ entry: Entry, in db: Database) throws {
        try db.execute(sql: "UPDATE sync_file_records SET uploaded_digest = ? WHERE path = ?",
                       arguments: [entry.digest, entry.path])
    }

    private func flip(_ kind: ModuleType, _ staged: [Entry], source: String?, generation: UUID) throws {
        try database.writeWithoutTransaction { db in
            try db.inTransaction(.immediate) {
                guard kind == .quiz, database.generation == generation,
                      try LibraryConversionPreflight.blockers(in: db, source: source).isEmpty,
                      try String.fetchAll(db, sql: "SELECT id FROM quiz_modules ORDER BY id").map(LampExactID.init)
                        == staged.map({ LampExactID($0.id) }),
                      try Int.fetchOne(db, sql: """
                        SELECT COUNT(*) FROM quiz_modules q WHERE q.id IN
                        (SELECT id FROM modules UNION ALL SELECT id FROM translations UNION ALL SELECT id FROM plans)
                        """) == 0 else { throw Failure.changed }
                if let source {
                    let records = try ModuleDatabase.libraryRecords(source: source, in: db)
                    guard !LibrarySyncPass.hasUnsentDocuments(source: source, database: database, records: records),
                          !LibrarySyncPass.hasUnsentReviews(source: source, database: database, records: records)
                    else { throw Failure.changed }
                    for entry in staged {
                        let record = records.record(entry.path, in: source)
                        guard (record != nil) == entry.recorded, record?.pendingRevision == nil,
                              LampExactID.same(record?.installedRevision, entry.revision)
                        else { throw Failure.changed }
                    }
                }
                for entry in staged {
                    guard try fingerprint(kind, id: entry.id, in: db) == entry.fingerprint else { throw Failure.changed }
                    try rebase(entry, in: db)
                }
                try database.recordClaim(kind, in: db)
                try hook(.beforeCommit)
                try Task.checkCancellation()
                return .commit
            }
        }
    }

    /// An offline rebuild satisfied the claim, but the server's original
    /// bytes still win at the same revision. A newer revision belongs to sync.
    private func refetch(
        _ kind: ModuleType, source: String, server: Server, listing: [LampSyncRemoteEntry],
        note: inout Note, deadline: ContinuousClock.Instant
    ) async throws {
        let records = try database.libraryRecords(source: source)
        for var entry in note.entries[kind.rawValue] ?? [] where
            entry.method == .rebuiltWhileHeld && entry.endpoint == endpoint(source) {
            try checkpoint(deadline)
            let path = try LampSyncFolderLayout.modulePath(kind: .init(kind), moduleID: entry.id)
            guard LampExactID.same(path, entry.path), let revision = entry.revision,
                  let record = records.record(path, in: source), record.pendingRevision == nil,
                  record.uploadedDigest == entry.digest, LampExactID.same(record.installedRevision, revision),
                  listing.contains(where: {
                      LampExactID.same($0.path, path) && LampSyncConditionalWrite.namesSameRevision($0.revision, revision)
                  })
            else { continue }
            try await fetch(entry, kind: kind, server: server, listing: listing)
            try await phone.load()
            guard let installed = file(entry.id, kind, in: try phone.installedModules()) else { throw Failure.incomplete }
            entry.digest = try digest(installed)
            try database.write { db in
                let current = try ModuleDatabase.libraryRecords(source: source, in: db).record(path, in: source)
                guard database.isClaimed(kind), current?.pendingRevision == nil,
                      current?.uploadedDigest == entry.digest || current?.uploadedDigest == record.uploadedDigest,
                      LampExactID.same(current?.installedRevision, revision) else { throw Failure.changed }
                try rebase(entry, in: db)
            }
            note.entries[kind.rawValue]?.removeAll { LampExactID.same($0.id, entry.id) }
            try save(note)
            await notify(kind)
        }
    }
}

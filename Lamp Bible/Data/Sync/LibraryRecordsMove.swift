import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Inspect the files and agreements in place. Opening LampLibrary's user
/// database through its normal API would also create or migrate it.
enum LibraryRecordsMove {
    private struct Source {
        var records = 0
        var unreadable = 0
        var writes = 0
        var deletes = 0
        var unknown = 0
    }

    private struct Inventory {
        var sources: [LampExactID: Source] = [:]
        var mediaPaths: [String] = []
        var held: [String] = []
        var rescued: [String] = []
        var deleted: Set<String> = []
        var missingModuleID = 0
    }

    static func schedule(
        database: ModuleDatabase? = nil,
        emit: @escaping @Sendable (String) -> Void = { print($0) }
    ) {
        Task.detached(priority: .utility) {
            await preflight(database: database, emit: emit)
        }
    }

    @concurrent static func preflight(
        database: ModuleDatabase? = nil,
        activeSource: String? = nil, rejected: [String: [String: String]] = [:],
        capacity: (URL) -> Int64? = LibraryConversionPreflight.capacity(at:),
        probe: (Database) -> Void = { _ in },
        emit: (String) -> Void = { print($0) },
        log: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    ) async {
        var line = "LIBRARY PREFLIGHT sync"
        defer {
            emit(line)
            log(.init(publicText: line))
        }
        do {
            let live = database ?? .shared
            let store = try ModuleDatabase(readOnlyAt: live.fileURL)
            let root = live.phone.library.rootURL
            let claims = store.claimedKinds.map(\.rawValue).sorted()
            line += " claimed=" + (claims.isEmpty ? "none" : claims.joined(separator: ","))
            let active = database == nil
                ? LibraryConversionPreflight.librarySource(for: UserDatabase.shared.getSyncSettings() ?? .default)
                : activeSource
            let rejected = database == nil
                ? UserDefaults.standard.dictionary(forKey: LibrarySyncPass.rejectedHighlightsKey) as? [String: [String: String]] ?? [:]
                : rejected
            let scan = try inventory(store, root: root, probe: probe)
            // Source strings contain server addresses and user names. Number
            // inactive sources in SQLite's byte order instead of logging either.
            var sources = scan.sources
            if let active, sources[LampExactID(active)] == nil { sources[LampExactID(active)] = Source() }
            if sources.isEmpty { line += " sources=0" }
            for (index, id) in sources.keys.sorted().enumerated() {
                guard let counts = sources[id] else { continue }
                let name = LampExactID.same(id.string, active) ? "active" : "source\(index + 1)"
                line += " \(name)[records=\(counts.records) badOffers=\(counts.unreadable)"
                line += " writes=\(counts.writes) deletes=\(counts.deletes)"
                if counts.unknown > 0 { line += " unknown=\(counts.unknown)" }
                line += "]"
            }
            line += try workspaces(scan, documents: store.documentsURL)
            line += try pictures(store, phone: live.phone, paths: scan.mediaPaths)
            line += " removals=\(LampSyncRemovedModules.load(fromLibraryAt: root).removedAt.count)"
            line += " setsWithoutModuleID=\(scan.missingModuleID)"
            line += " rejectedHighlights=\(rejected.values.reduce(0) { $0 + $1.count })"
            line += " availableBytes=" + (capacity(store.fileURL).map(String.init) ?? "unknown")
        } catch {
            line += " readFailed=\(PhoneLibrary.errorCase(error))"
        }
    }

    private static func inventory(_ store: ModuleDatabase, root: URL, probe: (Database) -> Void) throws -> Inventory {
        var scan = Inventory()
        let writing = store.isClaimed(.devotional)
        let highlights = store.isClaimed(.highlights)
        let missingID = "SELECT COUNT(*) FROM highlight_sets WHERE module_id IS NULL OR module_id = ''"
        try store.read { db in
            probe(db)
            let decoder = JSONDecoder()
            let rows = try Row.fetchCursor(db, sql: "SELECT source, path, offered FROM sync_file_records")
            while let row = try rows.next() {
                let id = LampExactID(row["source"])
                scan.sources[id, default: Source()].records += 1
                if let data: Data = row["offered"], (try? decoder.decode([String: String].self, from: data)) == nil {
                    scan.sources[id, default: Source()].unreadable += 1
                }
                let path: String = row["path"]
                switch LampSyncFolderLayout.kind(of: path) {
                case .bookMedia, .commentaryMedia, .dictionaryMedia: scan.mediaPaths.append(path)
                default: break
                }
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT source, change, COUNT(*) AS n FROM sync_pending_manifest_changes GROUP BY source, change
                """) {
                let id = LampExactID(row["source"])
                switch SyncPendingManifestChange.Change(rawValue: row["change"]) {
                case .write: scan.sources[id, default: Source()].writes = row["n"]
                case .delete: scan.sources[id, default: Source()].deletes = row["n"]
                case nil: scan.sources[id, default: Source()].unknown += row["n"] as Int
                }
            }
            if !writing {
                scan.held = try String.fetchAll(db, sql: "SELECT id FROM devotional_entries")
                scan.deleted = try LampWritingReviewStore.deletedWritings(in: ModuleDatabase.personalDeletionLedger(in: db))
            }
            if !highlights { scan.missingModuleID = try Int.fetchOne(db, sql: missingID) ?? 0 }
        }
        let file = root.appendingPathComponent("UserData.sqlite")
        if FileManager.default.fileExists(atPath: file.path) || writing || highlights {
            var config = Configuration()
            config.readonly = true
            config.busyMode = .timeout(5)
            let queue = try DatabaseQueue(path: file.path, configuration: config)
            try queue.read { db in
                probe(db)
                if try db.tableExists("rescued_items") {
                    scan.rescued = try String.fetchAll(db, sql: "SELECT item_key FROM rescued_items WHERE kind = ?",
                                                       arguments: [LampModuleKind.devotional.rawValue])
                }
                if writing {
                    scan.held = try String.fetchAll(db, sql: "SELECT id FROM personal_devotionals")
                    scan.deleted = try LampWritingReviewStore.deletedWritings(in: ModuleDatabase.personalDeletionLedger(in: db))
                }
                if highlights { scan.missingModuleID = try Int.fetchOne(db, sql: missingID) ?? 0 }
            }
        }
        return scan
    }

    private static func workspaces(_ scan: Inventory, documents: URL) throws -> String {
        let reviews = try LampWritingReviewStore(rootURL: documents).reviewed()
        let root = LibrarySyncPass.documentStore(in: documents).rootURL
        let folder = LampWritingWorkspaceLayout.directoryName(for:)
        var folders = Set<String>()
        var files = 0
        let fm = FileManager.default
        if fm.fileExists(atPath: root.path) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                folders.insert(url.lastPathComponent)
                for item in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)) {
                    if try item.resourceValues(forKeys: keys).isRegularFile == true { files += 1 }
                }
            }
        }
        let held = Set(scan.held.map { $0.lowercased() })
        for review in reviews where !held.contains(review.writingID.lowercased()) {
            folders.insert(folder(review.writingID))
        }
        let unheld = folders.subtracting(scan.held.map(folder))
        let rescued = unheld.intersection(scan.rescued.map(folder))
        let sweepable = unheld.intersection(scan.deleted.filter { !held.contains($0.lowercased()) }.map(folder))
        return " marks=\(reviews.count) documents=\(files) rescuedOldWorkspaces=\(rescued.count)"
            + " orphanWorkspaces=\(unheld.subtracting(rescued).count) sweepable=\(sweepable.count)"
    }

    private static func pictures(_ store: ModuleDatabase, phone: PhoneLibrary, paths: [String]) throws -> String {
        typealias Media = LampBookMediaFiles
        guard let installed = phone.installedModuleFiles else { return " pictures=unknown" }
        let cache = ModuleMediaStorage(documentsURL: store.documentsURL)
        let root = phone.library.rootURL
        let claims = store.claimedKinds
        var owners = try store.registry.oldModules(excluding: claims).map { ($0.id, $0.type) }
        for file in installed where claims.contains(file.module.kind) {
            owners.append((file.module.id, file.module.kind))
        }
        func ids(_ kind: ModuleType) -> [String] { owners.filter { $0.1 == kind }.map(\.0) }
        let books = ids(.book)
        let pictures = Media.outgoing(
            books: Set(books), otherModules: Set(owners.filter { $0.1 != .book }.map(\.0)),
            remotePaths: paths, folders: cache.bookFolders(for:)
        )
        var refused = pictures.unplaceable.count
        let bookCount = pictures.files.filter { file in
            Media.installURL(forRemotePath: file.remotePath, folders: {
                Media.libraryFolders(libraryRootURL: root, moduleID: $0, kind: .book, otherModulesOfKind: books)
            }) != nil
        }.count
        refused += pictures.files.count - bookCount
        func count(_ kind: Media.Kind, _ ids: Media.PlainIDs, _ folders: Media.PlainFolders) -> Int {
            let pictures = Media.outgoing(ids: ids, folders: folders)
            let destination: Media.PlainFolders = {
                Media.libraryFolders(libraryRootURL: root, moduleID: $0, kind: kind, otherModulesOfKind: $1)
            }
            let placed = pictures.files.filter { file in
                kind == .commentary
                    ? Media.installURL(forCommentaryRemotePath: file.remotePath, ids: ids, folders: destination) != nil
                    : Media.installURL(forDictionaryRemotePath: file.remotePath, ids: ids, folders: destination) != nil
            }.count
            refused += pictures.unplaceable.count + pictures.files.count - placed
            return placed
        }
        let commentary = count(.commentary, .init(commentaries: ids(.commentary), remotePaths: paths),
                               cache.commentaryFolders(for:among:))
        let dictionary = count(.dictionary, .init(dictionaries: ids(.dictionary), remotePaths: paths),
                               cache.dictionaryFolders(for:among:))
        return " bookPictures=\(bookCount) commentaryPictures=\(commentary) dictionaryPictures=\(dictionary)"
            + " unplaceable=\(refused)"
    }
}

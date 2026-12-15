//  PersonalConversionDryRun.swift
//  Lamp Bible

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// After preflight, rehearse only export, ledger join, staging and comparison.
/// No endpoint, pass, claim or application library participates. Even backup
/// files live only as long as the temporary library.
struct PersonalConversionDryRun {
    typealias Scan = PersonalConversionPreflight
    typealias Line = LibraryConversionPreflight.LogLine
    let database: ModuleDatabase
    let reports: [Scan.Report]
    var temporaryDirectory = FileManager.default.temporaryDirectory
    var afterStage: (ModuleType, URL) async throws -> Void = { _, _ in }
    var now: () -> ContinuousClock.Instant = { .now }
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    enum Difference: String, CaseIterable {
        case item, column, json, notKept, ledger, conflicts, picture, moduleID, refused, changedDuringRead
    }

    struct Result {
        var items = 0
        var bytesChanged = 0
        // Count writings once per transformation, even if several fields trim.
        var trimmed = 0
        var unwrapped = 0
        // Core would show these twice, as a preamble and a numbered list.
        var markdownFootnotes = 0
        var richFootnotes = 0
        var richSummary = 0
        var searchTextChanged = 0
        var firstPictureMismatch: String?
        var differingColumns = Set<String>()
        var differences: [Difference: Int] = [:]

        mutating func add(_ difference: Difference, _ count: Int = 1) {
            if count > 0 { differences[difference, default: 0] += count }
        }

        func fields(for kind: ModuleType) -> String {
            var line = "items=\(items) bytesChanged=\(bytesChanged)"
            if kind == .devotional {
                line += " trimmed=\(trimmed) unwrapped=\(unwrapped) markdownFootnotes=\(markdownFootnotes)"
                line += " richFootnotes=\(richFootnotes) richSummary=\(richSummary) searchTextChanged=\(searchTextChanged)"
            }
            for field in Difference.allCases {
                line += " \(field.rawValue)=\(differences[field, default: 0])"
            }
            return line
        }
    }

    struct Report {
        let kind: ModuleType
        var unreferencedFiles = 0
        var modules: [(id: String, result: Result)] = []
        // A deletion can outlive its entire module.
        var unassigned = Result()

        var total: Result {
            var sum = unassigned
            for (_, result) in modules {
                sum.items += result.items
                sum.bytesChanged += result.bytesChanged
                sum.trimmed += result.trimmed
                sum.unwrapped += result.unwrapped
                sum.markdownFootnotes += result.markdownFootnotes
                sum.richFootnotes += result.richFootnotes
                sum.richSummary += result.richSummary
                sum.searchTextChanged += result.searchTextChanged
                sum.differingColumns.formUnion(result.differingColumns)
                for (key, count) in result.differences { sum.add(key, count) }
            }
            return sum
        }

        func log(_ emit: (Line) -> Void) {
            let prefix = "LIBRARY DRYRUN \(kind.rawValue)"
            let pictures = kind == .devotional ? " unreferencedFiles=\(unreferencedFiles)" : ""
            let sum = total
            // Only column names from the local archive schemas, never their values.
            let columns = sum.differingColumns.isEmpty ? "" : " columns=" + sum.differingColumns.sorted().joined(separator: ",")
            emit(Line(publicText: "\(prefix) count=\(modules.count) \(sum.fields(for: kind))\(pictures)\(columns)"))
            for (id, result) in modules {
                emit(Line(publicText: "\(prefix) module \(result.fields(for: kind))", moduleID: Scan.Launch.field(id)))
            }
        }
    }

    private enum Failure: Error { case writableStore }

    // One budget for all three kinds. Cancel immediately, then let any
    // in-flight synchronous core call return before removing its files.
    @discardableResult
    func run(log: (Line) -> Void = { line in
        if line.moduleID == nil { print(line.publicText) }
        line.write()
    }) async -> [Report] {
        let deadline = now().advanced(by: .seconds(10))
        let manager = FileManager.default
        let parent = temporaryDirectory.appendingPathComponent("PersonalConversionDryRun", isDirectory: true)
        let folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let pending = reports.filter { !database.isClaimed($0.kind) }
        func failed(_ kind: ModuleType, _ error: Error) {
            let failure = Scan.Launch.field(String(describing: type(of: error)))
            log(Line(publicText: "LIBRARY DRYRUN \(kind.rawValue) readFailed=\(failure)"))
        }
        do {
            guard database.readOnly else { throw Failure.writableStore }
            // Launch runs once. Reclaim private copies a killed launch
            // couldn't remove, even if every kind has since been claimed.
            if manager.fileExists(atPath: parent.path) { try manager.removeItem(at: parent) }
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            for scan in pending { failed(scan.kind, error) }
            return []
        }
        defer { try? manager.removeItem(at: folder) }
        let exporter = ModuleSyncManager(database: database)
        var completed: [Report] = []
        var timedOut = false
        for scan in pending {
            let timeout = Line(publicText: "LIBRARY DRYRUN \(scan.kind.rawValue) timedOut=1")
            if timedOut || now() >= deadline {
                log(timeout)
                continue
            }
            do {
                let report: Report? = try await withThrowingTaskGroup(of: Report?.self) { group in
                    group.addTask(priority: .utility) {
                        let root = folder.appendingPathComponent(scan.kind.rawValue + "/Library")
                        return try await PersonalConversion(
                            database: database, library: LampLibrary(rootURL: root), dryRun: true, afterStage: afterStage
                        ).compare(scan, exporter: exporter, folder: folder)
                    }
                    group.addTask {
                        try await sleep(now().duration(to: deadline))
                        return nil
                    }
                    let next = try await group.next() ?? nil
                    group.cancelAll()
                    if next == nil || now() >= deadline {
                        log(timeout)
                        return nil
                    }
                    return next
                }
                guard let report else {
                    timedOut = true
                    continue
                }
                report.log(log)
                completed.append(report)
            } catch {
                failed(scan.kind, error)
            }
        }
        return completed
    }
}

/// The launch rehearsal and the real move use the same input archives,
/// first-conversion imports and item comparison. The caller owns the
/// destination and the lifetime of the private working directory.
struct PersonalConversion {
    typealias Scan = PersonalConversionPreflight
    typealias Ledger = LampPersonalDeletionLedger
    typealias Report = PersonalConversionDryRun.Report
    typealias Result = PersonalConversionDryRun.Result

    let database: ModuleDatabase
    let library: LampLibrary
    var dryRun = false
    var afterStage: (ModuleType, URL) async throws -> Void = { _, _ in }
    var hook: (LibraryConversion.Step) throws -> Void = { _ in }
    var keepBackup: (URL) throws -> Void = { _ in }
    typealias Records = [LampExactID: LampSyncEditableModules.ModuleRecord]
    var renameTimes: (Records) async throws -> [LampExactID: Int64] = { _ in [:] }

    enum Failure: Error { case missingModule, invalidLedger, invalidMediaPath, missingSet, readOnly }

    // Take these before preflight so a change to an owner's role, sets or
    // conflicts during the scan can't invalidate the checks we just made.
    // Neither conflicts nor ledger-only writes advance the module counters.
    struct Snapshot {
        struct Conflict: Equatable {
            let module: LampExactID
            let key: LampExactID
            let payload: Data
        }

        let changes: [LampExactID: Int64]
        fileprivate let ledger: [LedgerRow]
        let conflicts: [Conflict]

        func verifyUnchanged(from other: Self) throws {
            guard changes == other.changes else { throw LibraryConversion.ClaimChange.modules }
            guard ledger == other.ledger else { throw LibraryConversion.ClaimChange.ledger }
            guard conflicts == other.conflicts else { throw LibraryConversion.ClaimChange.conflicts }
        }

        init(_ kind: ModuleType, in db: Database) throws {
            try ModuleDatabase.requireUnclaimed(kind, in: db)
            let ids = try Data.fetchAll(db, sql: "SELECT CAST(id AS BLOB) FROM modules WHERE type = ?",
                                        arguments: [kind.rawValue])
            var counts = [LampExactID: Int64]()
            for bytes in ids {
                let id = String(decoding: bytes, as: UTF8.self)
                guard !id.utf8.contains(0), id.utf8.elementsEqual(bytes) else { throw Failure.missingModule }
                counts[LampExactID(id)] = try ModuleDatabase.collectionChanges(moduleID: id, in: db)
            }
            changes = counts
            ledger = try PersonalConversion.ledgerRows(db, kinds: Scan.ledgerKinds(kind))
            conflicts = try Row.fetchAll(db, sql: """
                SELECT module_id, entry_key, payload FROM sync_pending_module_conflicts
                WHERE type = ? ORDER BY module_id, entry_key
                """, arguments: [kind.rawValue]).map {
                Conflict(module: LampExactID($0["module_id"]), key: LampExactID($0["entry_key"]), payload: $0["payload"])
            }
        }
    }

    // An absent or unreadable staging note never grants permission to
    // erase rows, even if only the ledger remains.
    func hasPersonalRows(_ kind: ModuleType) throws -> Bool {
        try readOnly(library.rootURL.appendingPathComponent("UserData.sqlite")) { db in
            let kinds = Scan.ledgerKinds(kind).map(\.rawValue)
            if try Int.fetchOne(db, sql: """
                SELECT 1 FROM personal_sync_ledger WHERE kind IN (\(kinds.map { _ in "?" }.joined(separator: ","))) LIMIT 1
                """, arguments: StatementArguments(kinds)) != nil { return true }
            if kind == .highlights {
                return try Int.fetchOne(db, sql: "SELECT 1 FROM highlight_sets LIMIT 1") != nil
            }
            let table = kind == .notes ? "personal_notes" : "personal_devotionals"
            let conflict: LampSyncConflict.Kind = kind == .notes ? .note : .devotional
            return try Int.fetchOne(db, sql: """
                SELECT 1 FROM \(table)
                UNION ALL SELECT 1 FROM editable_modules WHERE kind = ?
                UNION ALL SELECT 1 FROM sync_conflicts WHERE kind = ? LIMIT 1
                """, arguments: [kind.rawValue, conflict.rawValue]) != nil
        }
    }

    private struct Export {
        let module: Module
        let role: Scan.Role
        let changes: Int64
        let file: URL
        let cloud: URL?
        let conflicts: Int
        let before: URL
        var renamedAt: Int64?
        var setID: String?
        var pictures: [Picture] = []
        var held: [Key: Held] = [:]
        var result = Result()
    }

    func compare(
        _ scan: Scan.Report, exporter: ModuleSyncManager, folder: URL, snapshot: Snapshot? = nil
    ) async throws -> Report {
        try Task.checkCancellation()
        let kind = scan.kind
        let backup = folder.appendingPathComponent(kind.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let root = library.rootURL
        var report = Report(kind: kind)
        var exports: [Export] = []
        var records = Records()
        for (index, owner) in scan.modules.enumerated() {
            try Task.checkCancellation()
            guard let role = owner.role, owner.counts[.invalidPath] == nil,
                  owner.counts[.multipleSets] == nil, owner.counts[.noSet] == nil else {
                var result = Result(items: owner.items)
                result.add(.refused)
                report.modules.append((owner.id, result))
                continue
            }
            let changes = try snapshot?.changes[LampExactID(owner.id)] ?? database.devotionalCollectionChanges(moduleID: owner.id)
            guard let module = try database.registry.oldModule(id: owner.id, excluding: []), module.type == kind else {
                throw Failure.missingModule
            }
            let file = backup.appendingPathComponent("\(index).lamp")
            let bytes: Data
            switch kind {
            case .notes: bytes = try exporter.exportNoteModuleToSQLite(module)
            case .devotional: bytes = try exporter.exportDevotionalModuleToSQLite(module)
            case .highlights: bytes = try exporter.exportHighlightModuleToSQLite(module)
            default: throw Failure.missingModule
            }
            try Task.checkCancellation()
            try bytes.write(to: file)
            let (cloud, count) = try conflicts(module, snapshot: snapshot, in: backup.appendingPathComponent("\(index)-cloud.lamp"))
            let before = try unpack(file, to: folder.appendingPathComponent("\(kind.rawValue)-\(index).sqlite"))
            try Task.checkCancellation()
            var export = Export(module: module, role: role, changes: changes, file: file, cloud: cloud,
                                conflicts: count, before: before)
            try inspect(&export, root: root, records: &records)
            // The other copy may be the only one that names a picture.
            // It contributes no held items or change dates.
            if let cloud {
                let copy = try unpack(cloud, to: before.appendingPathExtension("cloud"))
                try readOnly(copy) { try inspectEntries($0, export: &export, root: root, conflict: true) }
            }
            exports.append(export)
        }

        try hook(.exported)
        let dates = try await renameTimes(records)
        if kind == .devotional {
            // The export can also name a picture just in Markdown. Count
            // what the copy leaves behind, including folders with no owner.
            let referenced = Set(exports.flatMap(\.pictures).map {
                LampBookMediaFiles.fileSystemKey($0.source.standardizedFileURL.path)
            })
            let files = LibrarySyncPass.mediaFiles(
                in: database.documentsURL, directory: LampSyncFolderLayout.devotionalMediaDirectory
            )
            report.unreferencedFiles = files.values.filter {
                !referenced.contains(LampBookMediaFiles.fileSystemKey($0.standardizedFileURL.path))
            }.count
        }

        let rows = try snapshot?.ledger ?? database.read { try Self.ledgerRows($0, kinds: scan.ledger.map(\.kind)) }
        try Task.checkCancellation()
        try await join(rows, into: library, backup: backup)
        try hook(.joined)

        for index in exports.indices {
            try Task.checkCancellation()
            guard exports[index].result.differences[.refused] == nil else { continue }
            let id = LampExactID(exports[index].module.id)
            exports[index].renamedAt = LampSyncEditableModules.renameTime(dates[id])
            do {
                try await stage(exports[index], in: library)
                try hook(.staged(exports[index].module.id))
            } catch LampLibraryError.unsafeModuleIdentifier, LampLibraryError.reservedModuleIdentifier,
                    LampLibraryError.invalidPersonalContent("Add devotional content before saving.") {
                exports[index].result.add(.refused)
            }
        }
        try hook(.personalStaged)
        try await afterStage(kind, root)
        try Task.checkCancellation()
        let staged = try readOnly(root.appendingPathComponent("UserData.sqlite")) {
            try Self.ledgerRows($0, kinds: scan.ledger.map(\.kind))
        }
        // pendingSyncConflicts also retires resolved conflicts, including
        // those of other kinds. Inspect only the keys of this kind here.
        var conflictKeys = try readOnly(root.appendingPathComponent("UserData.sqlite")) { db -> Set<Key> in
            guard kind != .highlights else { return [] }
            let item: LampPersonalItemKind = kind == .notes ? .note : .devotional
            let keys = try Data.fetchAll(db, sql: "SELECT CAST(id AS BLOB) FROM sync_conflicts WHERE kind = ?",
                                         arguments: [item.rawValue])
            return Set(keys.map { Key(item, String(decoding: $0, as: UTF8.self)) })
        }
        var remaining = try Self.ledgerDifferences(rows, staged, exports: exports)
        for var export in exports {
            try Task.checkCancellation()
            let id = export.module.id
            for key in export.held.keys where remaining.remove(key) != nil { export.result.add(.ledger) }
            if export.result.differences[.refused] == nil {
                let actual = export.held.keys.filter { conflictKeys.remove($0) != nil }.count
                export.result.add(.conflicts, abs(export.conflicts - actual))
                for picture in export.pictures {
                    try Task.checkCancellation()
                    if try !picture.matches() {
                        export.result.add(.picture)
                        if export.result.firstPictureMismatch == nil {
                            export.result.firstPictureMismatch = LampPath.relativePath(
                                of: picture.source, under: database.documentsURL
                            ) ?? picture.source.lastPathComponent
                        }
                    }
                }
                do {
                    try await compareArchive(&export, in: library)
                } catch LampWebDAVCompatibilityError.missingDevotionalMedia {
                    // Core refuses to export a writing with a missing picture.
                    // Count the refusal without losing the other modules.
                    export.result.add(.refused)
                }
            }
            // The projection measures these changes even when all the
            // flattened words match. Only a rehearsal can accept them.
            if !dryRun {
                let result = export.result
                export.result.add(.notKept, result.richFootnotes + result.richSummary + result.markdownFootnotes)
            }
            if try database.devotionalCollectionChanges(moduleID: id) != export.changes {
                export.result.add(.changedDuringRead)
            }
            report.modules.append((id, export.result))
        }
        report.unassigned.add(.ledger, remaining.count)
        report.unassigned.add(.conflicts, conflictKeys.count)
        return report
    }

    private func conflicts(_ module: Module, snapshot: Snapshot?, in file: URL) throws -> (URL?, Int) {
        let saved = snapshot?.conflicts.filter { $0.module == LampExactID(module.id) }.map(\.payload)
        let payloads = try saved ?? database.read { db in
            try Data.fetchAll(db, sql: """
                SELECT payload FROM sync_pending_module_conflicts WHERE type = ? AND module_id = ? ORDER BY entry_key
                """, arguments: [module.type.rawValue, module.id])
        }
        guard !payloads.isEmpty else { return (nil, 0) }
        if snapshot != nil {
            try JSONEncoder().encode(payloads).write(to: file.appendingPathExtension("json"))
        }
        let decoder = JSONDecoder()
        if module.type == .notes {
            let notes = try payloads.map { try decoder.decode(NoteConflict.self, from: $0).cloudEntry }
            try ModuleSyncManager.notesArchive(notes, moduleID: module.id).write(to: file)
        } else {
            let writings = try payloads.map {
                DevotionalEntry(from: try decoder.decode(DevotionalConflict.self, from: $0).cloudEntry, moduleId: module.id)
            }
            try ModuleSyncManager.writingsArchive(writings, moduleID: module.id, name: module.name).write(to: file)
        }
        return (file, payloads.count)
    }

    private func stage(_ export: Export, in library: LampLibrary) async throws {
        let module = export.module
        for picture in export.pictures {
            try Task.checkCancellation()
            try picture.copy()
        }
        try Task.checkCancellation()
        if module.type == .highlights {
            guard let set = export.setID else { throw Failure.missingSet }
            _ = try await library.importHighlightSetForSync(
                from: export.file, setID: set, moduleID: module.id, firstConversion: true
            )
        } else if export.role == .readOnly {
            // Only the rehearsal may install a phone export marked editable.
            guard dryRun else { throw Failure.readOnly }
            try await library.install(from: export.file)
        } else if export.role == .editable {
            _ = try await library.createEditableModule(
                kind: module.type == .notes ? .notes : .devotional, name: module.name, description: module.description,
                author: module.author, version: module.version, id: module.id, renamedAt: export.renamedAt
            )
            try Task.checkCancellation()
            try await library.importEditableModule(from: export.file, forSync: true, firstConversion: true)
        } else if module.type == .notes {
            _ = try await library.importNotesForSync(from: export.file, firstConversion: true)
        } else {
            _ = try await library.importWritingsForSync(from: export.file, firstConversion: true)
        }
        if let cloud = export.cloud {
            try Task.checkCancellation()
            _ = try await library.setAsideSyncConflicts(from: cloud)
        }
    }
}

private extension PersonalConversion {
    struct Key: Hashable {
        let kind: LampPersonalItemKind
        let id: LampExactID

        init(_ kind: LampPersonalItemKind, _ id: String) {
            self.kind = kind
            self.id = LampExactID(id)
        }
    }

    struct Held {
        let modified: Int?
    }

    struct LedgerRow: Equatable {
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key == rhs.key && lhs.entry == rhs.entry
        }

        let kind: LampPersonalItemKind
        let id: String
        let entry: Ledger.Entry

        var key: Key { Key(kind, id) }
    }

    static func ledgerRows(_ db: Database, kinds: [LampPersonalItemKind]) throws -> [LedgerRow] {
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT kind, CAST(item_key AS BLOB) AS item_key, present_since, deleted_at FROM personal_sync_ledger
            WHERE kind IN (\(kinds.map { _ in "?" }.joined(separator: ","))) ORDER BY kind, item_key
            """, arguments: StatementArguments(kinds.map(\.rawValue)))
        var rows: [LedgerRow] = []
        while let row = try cursor.next() {
            try Task.checkCancellation()
            guard let kind = LampPersonalItemKind(rawValue: row["kind"]) else { throw Failure.invalidLedger }
            rows.append(LedgerRow(kind: kind, id: row["item_key"],
                                  entry: .init(presentSince: row["present_since"], deletedAt: row["deleted_at"])))
        }
        return rows
    }

    private func join(_ rows: [LedgerRow], into library: LampLibrary, backup: URL) async throws {
        // The ledger value uses Swift String keys. Send byte-distinct but
        // canonically equivalent IDs in separate batches so both reach SQLite.
        var batches: [Ledger] = []
        var batch = Ledger()
        for row in rows {
            try Task.checkCancellation()
            if batch.entry(row.kind, row.id) != nil {
                batches.append(batch)
                batch = Ledger()
            }
            batch.set(row.entry, kind: row.kind, key: row.id)
        }
        batches.append(batch)
        for (index, ledger) in batches.enumerated() {
            try Task.checkCancellation()
            try ledger.encoded().write(to: backup.appendingPathComponent("ledger-\(index).json"))
        }
        try keepBackup(backup)
        try hook(.backedUp)
        for ledger in batches {
            try Task.checkCancellation()
            try await library.mergePersonalDeletionLedger(ledger)
        }
    }

    private static func ledgerDifferences(_ old: [LedgerRow], _ new: [LedgerRow], exports: [Export]) throws -> Set<Key> {
        var actual = Dictionary(new.map { ($0.key, $0.entry) }, uniquingKeysWith: { first, _ in first })
        var held: [Key: Held] = [:]
        for export in exports where export.result.differences[.refused] == nil {
            held.merge(export.held) { first, _ in first }
        }
        var differences = Set<Key>()
        for row in old {
            try Task.checkCancellation()
            let key = row.key
            let staged = actual.removeValue(forKey: key)
            // First conversion must advance presence for exactly the items
            // the joined ledger would delete. The deletion itself must stay.
            if let item = held[key], row.entry.isDeleted(itemModified: item.modified) {
                if staged?.deletedAt != row.entry.deletedAt || staged?.isDeleted(itemModified: nil) != false {
                    differences.insert(key)
                }
            } else if staged != row.entry {
                differences.insert(key)
            }
        }
        differences.formUnion(actual.keys)
        return differences
    }

    struct Picture {
        let source: URL
        let destination: URL

        func copy() throws {
            let manager = FileManager.default
            guard !manager.fileExists(atPath: destination.path),
                  manager.fileExists(atPath: source.path),
                  try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return }
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: source, to: destination)
        }

        func matches() throws -> Bool {
            guard FileManager.default.fileExists(atPath: source.path),
                  FileManager.default.fileExists(atPath: destination.path) else { return false }
            return try LampSyncContentRevision.digest(forFileAt: source) == LampSyncContentRevision.digest(forFileAt: destination)
        }
    }

    // Derive keys and picture references from the very file we are about
    // to import, not a later read of the live store.
    private func inspect(_ export: inout Export, root: URL, records: inout Records) throws {
        let module = export.module
        try readOnly(export.before) { db in
            if module.type == .highlights {
                guard let meta = try Row.fetchOne(db, sql: "SELECT * FROM highlight_meta") else { throw Failure.missingSet }
                let set: String = meta["id"]
                export.setID = set
                export.held[Key(.highlightSet, set)] = Held(modified: meta["last_modified"])
                let marks = try Row.fetchCursor(db, sql: "SELECT * FROM highlights")
                while let row = try marks.next() {
                    try Task.checkCancellation()
                    let key = Ledger.highlightKey(setID: set, reference: row["ref"], start: row["sc"], end: row["ec"],
                                                  style: row["style"], color: row["color"])
                    export.held[Key(.highlight, key)] = Held(modified: nil)
                    export.result.items += 1
                }
                let themes = try Row.fetchCursor(db, sql: "SELECT color, style FROM highlight_themes")
                while let row = try themes.next() {
                    try Task.checkCancellation()
                    let key = Ledger.highlightThemeKey(setID: set, color: row["color"], style: row["style"])
                    export.held[Key(.highlightTheme, key)] = Held(modified: nil)
                }
                return
            }
            if export.role == .editable {
                guard let meta = try Row.fetchOne(db, sql: "SELECT * FROM module_meta WHERE id = ?", arguments: [module.id])
                else { throw Failure.missingModule }
                records[LampExactID(module.id)] = .init(name: meta["name"], description: meta["description"],
                                                        author: meta["author"], version: meta["version"], renamedAt: nil)
            }
            try inspectEntries(db, export: &export, root: root, conflict: false)
        }
    }

    private func inspectEntries(_ db: Database, export: inout Export, root: URL, conflict: Bool) throws {
        let module = export.module
        let notes = module.type == .notes
        let table = notes ? "note_entries" : "devotional_entries"
        let cursor = try Row.fetchCursor(db, sql: "SELECT * FROM \(table)")
        while let row = try cursor.next() {
            try Task.checkCancellation()
            let verse: Int = notes ? row["verse_id"] : 0
            let id: String = notes ? NoteEntry.panelID(moduleId: module.id, verseId: verse) : row["id"]
            if !conflict {
                export.result.items += 1
                if export.role != .readOnly {
                    export.held[Key(notes ? .note : .devotional, id)] = Held(modified: row["last_modified"])
                }
            }
            var names = try LampPortableDevotionalMedia.filenames(in: row["media_json"])
            let owner: String
            if notes {
                owner = NoteMedia.isKeptByVerse(module.id) ? NoteMedia.owner(verse)
                    : LampLibrary.noteModuleMediaOwnerID(module.id)
            } else {
                owner = id
            }
            let content: String = notes ? row["content"] : row["content_json"]
            let markdown = notes ? content : LampPortableDevotionalMedia.plainMarkdown(from: content) ?? content
            // A lamp-media link names a file directly. A media/id link
            // resolves through the metadata already read above.
            do {
                let linked = try LampPortableDevotionalMedia.references(in: markdown, devotionalID: owner)
                names += linked.map(\.filename)
            } catch is LampPortableDevotionalMedia.ReferenceError {
                // Count the remaining rows and listed pictures, but don't stage the module.
                if export.result.differences[.refused] == nil { export.result.add(.refused) }
            }
            for name in Set(names.map(LampExactID.init)).map(\.string) {
                let path = notes ? try NoteMedia.remotePath(filename: name, moduleId: module.id, verseId: verse)
                    : try LampPortableDevotionalMedia.iOSRemotePath(moduleID: module.id, devotionalID: id, filename: name)
                guard let folder = LampPortableDevotionalMedia.folderURL(
                    rootURL: root, scope: notes ? .note : .devotional, ownerID: owner
                ) else { throw Failure.invalidMediaPath }
                export.pictures.append(Picture(source: database.documentsURL.appendingPathComponent(path),
                                               destination: folder.appendingPathComponent(name)))
            }
        }
    }

    func unpack(_ file: URL, to destination: URL? = nil) throws -> URL {
        let url = destination ?? file.appendingPathExtension("sqlite")
        try LampZlib.decompress(fileAt: file, to: url, maximumBytes: LampZlib.largestModule)
        return url
    }

    func readOnly<T>(_ file: URL, _ body: (Database) throws -> T) throws -> T {
        var config = Configuration()
        config.readonly = true
        let queue = try DatabaseQueue(path: file.path, configuration: config)
        return try queue.read(body)
    }
}

extension PersonalConversionDryRun {
    // These portable columns have no independent value in UserData. A
    // populated field is evidence for the owner, never permission to drop it.
    static let notKept = [
        "record_change_tag": "Legacy CloudKit token. No current writer sets it.",
        "related_ids": "Core has no links between writings. Neither device reported any.",
        "series_id": "Core reconstructs it from series_name. Neither device reported a distinct ID.",
        "subscription_id": "No phone writer assigns a subscription.",
        "is_read_only": "Subscription flag. Core writes zero for a personal writing."
    ]
}

private extension PersonalConversion {
    enum RowKey: Comparable {
        case id(LampExactID)
        case theme(LampExactID, Int)
        case highlight(Int, Int, Int, Int, Color)

        // Match SQLite's ordering of NULL before even the empty string.
        enum Color: Comparable {
            case absent
            case value(LampExactID)
        }
    }

    private func compareArchive(_ export: inout Export, in library: LampLibrary) async throws {
        let module = export.module
        let directory = export.before.appendingPathExtension("after")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent(module.id + ".lamp")
        if let id = export.setID {
            guard let set = try await library.highlightSets().first(where: { LampExactID.same($0.id, id) }) else {
                export.result.add(.item)
                return
            }
            if !LampExactID.same(set.moduleID, module.id) { export.result.add(.moduleID) }
            let document = try await library.personalHighlightsDocument(
                translationID: set.translationID, moduleID: module.id, name: set.name, setID: id
            )
            _ = try LampModuleCompiler().compile(
                data: document.jsonData, sourceFilename: document.suggestedJSONFilename, destinationURL: file
            )
        } else if export.role == .collection {
            let bytes = try await library.personalArchive(module.type == .notes ? .notes : .writing, moduleID: module.id)
            try Task.checkCancellation()
            try bytes.write(to: file)
        } else {
            try await library.exportModule(moduleID: module.id, format: .lamp, to: file)
        }
        try Task.checkCancellation()
        if try LampSyncContentRevision.digest(forFileAt: file) != LampSyncContentRevision.digest(forFileAt: export.file) {
            export.result.bytesChanged = 1
        }
        let after = try unpack(file)
        let tables = module.type == .highlights
            ? ["highlight_meta", "highlights", "highlight_themes"]
            : ["module_meta", module.type == .notes ? "note_entries" : "devotional_entries"]
        try readOnly(export.before) { before in
            try readOnly(after) { after in
                for table in tables {
                    // A compiler assigns highlights fresh row numbers. Match
                    // their spans, including repeated spans, in SQLite order.
                    // Core deduplicates identical highlights, so repeated spans can give a false no-go.
                    let order: String
                    switch table {
                    case "highlights": order = "ref, sc, ec, style, color"
                    case "highlight_themes": order = "color, style"
                    default: order = "id"
                    }
                    let sql = "SELECT * FROM \(table) ORDER BY \(order)"
                    func key(_ row: Row) -> RowKey {
                        switch table {
                        case "highlights":
                            let color: String? = row["color"]
                            return .highlight(row["ref"], row["sc"], row["ec"], row["style"],
                                              color.map { .value(LampExactID($0)) } ?? .absent)
                        case "highlight_themes": return .theme(LampExactID(row["color"]), row["style"])
                        default: return .id(LampExactID(row["id"]))
                        }
                    }
                    let old = try Row.fetchCursor(before, sql: sql)
                    let new = try Row.fetchCursor(after, sql: sql)
                    var a = try old.next(), b = try new.next()
                    while a != nil || b != nil {
                        try Task.checkCancellation()
                        if let left = a, let right = b, key(left) == key(right) {
                            try Self.compare(left, right, table: table, role: export.role, renamedAt: export.renamedAt,
                                             result: &export.result)
                            a = try old.next()
                            b = try new.next()
                        } else {
                            export.result.add(.item)
                            if let left = a, b.map({ key(left) < key($0) }) ?? true {
                                a = try old.next()
                            } else {
                                b = try new.next()
                            }
                        }
                    }
                }
            }
        }
    }

    // Saving Markdown rebuilds the array. Require the same IDs, order,
    // words and formatting, not just matching plain text.
    private static func markdownRebuildsFootnotes(_ stored: String, from content: String) -> Bool {
        guard !LampPortableDevotionalContent.isStructured(content),
              let notes = MarkdownDevotionalConverter.parseFootnotes(from: content),
              let rebuilt = StoredJSON.string(notes), let expected = canonicalJSON(rebuilt),
              expected == canonicalJSON(stored) else { return false }

        // Core reads stricter definitions and numbers them in reference order.
        let numbered = LampDevotionalFootnotes.numbered(content: content, footnotes: nil).footnotes
        guard numbered.count == notes.count else { return false }
        var byLabel = Dictionary(uniqueKeysWithValues: numbered.map { (LampExactID($0.label), $0.content) })
        return notes.allSatisfy {
            LampExactID.same(byLabel.removeValue(forKey: LampExactID($0.id)), $0.plainText)
        }
    }

    // Only project the columns whose encodings differ. A full round trip
    // through LampDevotional would also erase the very losses we look for.
    private static func writingValues(_ old: Row, result: inout Result) throws -> [String: DatabaseValue] {
        let entry = try DevotionalEntry(row: old)
        var row = entry.writingFileRow(moduleID: entry.moduleId)
        // Apply writePersonalDevotional's rules to the phone side only.
        // A changed word (including a replacement title) must still differ.
        var didTrim = false
        func trimmed(_ value: String?) -> String? {
            guard let value else { return nil }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if !LampExactID.same(value, text) { didTrim = true }
            return text
        }
        row.title = trimmed(row.title) ?? "Untitled"
        row.subtitle = trimmed(row.subtitle)
        let tags = (row.tags ?? "").split(separator: ",").compactMap {
            trimmed(String($0))
        }.joined(separator: ",")
        var values = [
            "title": row.title.databaseValue,
            "subtitle": row.subtitle.databaseValue,
            "author": trimmed(row.author).databaseValue,
            "date": trimmed(row.date).databaseValue,
            "category": trimmed(row.category).databaseValue,
            "series_name": trimmed(row.seriesName).databaseValue,
            "tags": tags.databaseValue,
            "key_scriptures_json": (row.keyScripturesJSON ?? "[]").databaseValue
        ]
        // Only a single unannotated paragraph is a Markdown wrapper.
        if let text = LampPortableDevotionalMedia.plainMarkdown(from: row.contentJSON) {
            result.unwrapped += 1
            row.contentJSON = text
            values["content_json"] = text.databaseValue
        }

        // Trim inside JSON strings. Leave malformed or unexpected scalar
        // values alone so a conversion to NULL will still be reported.
        func decoded(_ json: String?) -> Any? {
            guard let json else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
        }
        let summary = decoded(row.summaryJSON)
        let footnotes = decoded(row.footnotesJSON)
        let structuredSummary = summary as? [String: Any]
        let definitions = footnotes as? [Any]
        var richSummary = false
        var richFootnotes = false
        if let text = summary as? String { row.summaryJSON = try LampPersonalFile.jsonFragment(trimmed(text)) }
        if let text = footnotes as? String { row.footnotesJSON = try LampPersonalFile.jsonFragment(trimmed(text)) }
        if structuredSummary != nil || definitions != nil {
            // Core's plainText reader already trims each text leaf. Count
            // that here, but take the flattened words from core itself.
            let writing = LampPersonalWritingFile.writing(from: row)
            if let object = structuredSummary {
                _ = trimmed(object["text"] as? String)
                richSummary = ["annotations", "footnote_refs"].contains {
                    (object[$0] as? [Any])?.isEmpty == false
                }
                if richSummary { result.richSummary += 1 }
                row.summaryJSON = try LampPersonalFile.jsonFragment(writing.summary)
            }
            if let definitions, !definitions.isEmpty, let stored = row.footnotesJSON {
                for note in definitions {
                    if didTrim { break }
                    let content = (note as? [String: Any])?["content"] ?? note
                    _ = trimmed(content as? String ?? (content as? [String: Any])?["text"] as? String)
                }
                if markdownRebuildsFootnotes(stored, from: row.contentJSON) {
                    result.markdownFootnotes += 1
                } else {
                    richFootnotes = true
                    result.richFootnotes += 1
                }
            }
            if definitions != nil { row.footnotesJSON = try LampPersonalFile.jsonFragment(writing.footnotes) }
        }
        if didTrim { result.trimmed += 1 }
        values["summary_json"] = row.summaryJSON.databaseValue
        values["footnotes_json"] = row.footnotesJSON.databaseValue

        // Compare the full rebuild, but count only search changes due to
        // lost structure, even when the same writing also lost a wrapper.
        guard didTrim || row.title != entry.title || values["content_json"] != nil
            || structuredSummary != nil || definitions != nil
        else { return values }
        let search = DevotionalEntry(row: row).searchText
        values["search_text"] = search.databaseValue
        if richSummary || richFootnotes {
            if richSummary { row.summaryJSON = entry.summaryJson }
            if richFootnotes { row.footnotesJSON = entry.footnotesJson }
            if !LampExactID.same(DevotionalEntry(row: row).searchText, search) {
                result.searchTextChanged += 1
            }
        }
        return values
    }

    private static func compare(
        _ old: Row, _ new: Row, table: String, role: Scan.Role, renamedAt: Int64?, result: inout Result
    ) throws {
        let personal = role != .readOnly
        let writing = personal && table == "devotional_entries"
        var projected = writing ? try writingValues(old, result: &result) : [:]
        // The phone export has no date. Require core to export exactly
        // the date supplied when this editable record was created.
        if role == .editable, table == "module_meta" {
            projected["renamed_at"] = renamedAt.databaseValue
        }
        let columns = Set(old.columnNames).union(new.columnNames).union(projected.keys)
        for name in columns {
            if table == "highlights", name == "id" { continue }
            let lhs: DatabaseValue = projected[name] ?? (old.hasColumn(name) ? old[name] : .null)
            let rhs: DatabaseValue = new.hasColumn(name) ? new[name] : .null
            if personal, PersonalConversionDryRun.notKept[name] != nil {
                func populated(_ row: Row) -> Bool {
                    switch name {
                    case "series_id":
                        let id: String? = row[name]
                        return id != nil && !LampExactID.same(id, row["series_name"])
                    case "is_read_only": return (row[name] as Int? ?? 0) != 0
                    case "related_ids": return !(row[name] as String? ?? "").isEmpty
                    default: return (row[name] as String?) != nil
                    }
                }
                if populated(old) || populated(new) {
                    result.add(.notKept)
                    result.differingColumns.insert(name)
                }
                continue
            }
            if case .string(let a) = lhs.storage, case .string(let b) = rhs.storage {
                if LampExactID.same(a, b) { continue }
                if name.hasSuffix("_json") {
                    // content_json can also hold unwrapped Markdown. Compare
                    // non-JSON text exactly. Keep array order and JSON types.
                    let markdown = name == "content_json" && (!LampPortableDevotionalContent.isStructured(a)
                                                               || !LampPortableDevotionalContent.isStructured(b))
                    if !markdown, let left = canonicalJSON(a), let right = canonicalJSON(b), left == right { continue }
                }
            } else if lhs == rhs { continue }
            result.add(name.hasSuffix("_json") ? .json : .column)
            result.differingColumns.insert(name)
        }
    }

    private static func canonicalJSON(_ text: String) -> Data? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        else { return nil }
        return try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
    }
}

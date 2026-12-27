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
    var timingRead: (LampLibrary, String, [(book: Int, chapter: Int)]) async throws -> Void = {
        _ = try await $0.highlightPassage(translationID: $1, chapters: $2)
    }
    var now: () -> ContinuousClock.Instant = { .now }
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    enum Difference: String, CaseIterable {
        case item, column, json, notKept, ledger, conflicts, conflictCopy, picture, moduleID, refused, changedDuringRead
        case notHeld, alreadyMatching, skipped
    }

    struct Result {
        var items = 0
        var bytesChanged = 0
        var readOnlySkipped = 0
        // Count writings once per transformation, even if several fields trim.
        var trimmed = 0
        var unwrapped = 0
        // Definitions kept in Markdown alone.
        var markdownFootnotes = 0
        var flattenedFootnotes = 0
        var richSummary = 0
        var searchTextChanged = 0
        var firstPictureMismatch: String?
        var differingColumns = Set<String>()
        var differences: [Difference: Int] = [:]
        /// Columns whose flattening lost more than how their words looked.
        var lostStructure = Set<String>()

        /// The columns that can differ with every word still in the library.
        /// The first is a CloudKit token no current code reads. The other two
        /// lose bold, italic and underline, and a footnote its number while
        /// its words stay in order. A loss of more is in `lostStructure`.
        static let formOnly: Set = ["record_change_tag", "footnotes_json", "summary_json"]

        /// Whether anything but form differs. Whatever isn't known to be form
        /// is taken for words.
        var losesWords: Bool {
            !lostStructure.isEmpty || differences.keys.contains { $0 != .notKept }
                || (differences[.notKept] != nil && !differingColumns.isSubset(of: Self.formOnly))
        }

        mutating func add(_ difference: Difference, _ count: Int = 1) {
            if count > 0 { differences[difference, default: 0] += count }
        }

        var losses: Int { flattenedFootnotes + richSummary }

        // Only names from the local archive schemas, never their values.
        var columns: String {
            differingColumns.isEmpty ? "" : " columns=" + differingColumns.sorted().joined(separator: ",")
        }

        mutating func include(_ result: Result) {
            items += result.items
            bytesChanged += result.bytesChanged
            readOnlySkipped += result.readOnlySkipped
            trimmed += result.trimmed
            unwrapped += result.unwrapped
            markdownFootnotes += result.markdownFootnotes
            flattenedFootnotes += result.flattenedFootnotes
            richSummary += result.richSummary
            searchTextChanged += result.searchTextChanged
            lostStructure.formUnion(result.lostStructure)
            includeDifferences(result)
        }

        // A pending copy can block the move, but isn't a held writing.
        mutating func includeDifferences(_ result: Result) {
            differingColumns.formUnion(result.differingColumns)
            for (key, count) in result.differences { add(key, count) }
        }

        mutating func refuseLosses() {
            add(.notKept, losses)
            if richSummary > 0 { differingColumns.insert("summary_json") }
            if flattenedFootnotes > 0 { differingColumns.insert("footnotes_json") }
            add(.json, lostStructure.count)
        }

        func fields(for kind: ModuleType) -> String {
            var line = "items=\(items) bytesChanged=\(bytesChanged)"
            if kind != .highlights { line += " readOnlySkipped=\(readOnlySkipped)" }
            if kind == .devotional {
                line += " trimmed=\(trimmed) unwrapped=\(unwrapped) markdownFootnotes=\(markdownFootnotes)"
                line += " flattenedFootnotes=\(flattenedFootnotes) richSummary=\(richSummary) searchTextChanged=\(searchTextChanged)"
            }
            for field in Difference.allCases {
                if [.notHeld, .alreadyMatching, .skipped].contains(field), differences[field] == nil { continue }
                line += " \(field.rawValue)=\(differences[field, default: 0])"
            }
            return line
        }
    }

    struct Report {
        let kind: ModuleType
        var unreferencedFiles = 0
        var passageMedianMS: Double?
        var highlightIdentity: (sets: Int, digest: String)?
        var modules: [(id: String, result: Result)] = []
        // A deletion can outlive its entire module.
        var unassigned = Result()
        /// What to leave out for the rest to compare equal. Empty when no
        /// difference could be put down to something in the old store.
        var differing = PersonalConversion.Differing()
        var placedPictures = Set<PathKind.Place>()

        var total: Result {
            var sum = unassigned
            for (_, result) in modules { sum.include(result) }
            return sum
        }

        func log(_ emit: (Line) -> Void) {
            let prefix = "LIBRARY DRYRUN \(kind.rawValue)"
            let pictures = kind == .devotional ? " unreferencedFiles=\(unreferencedFiles)" : ""
            let sum = total
            let passage = passageMedianMS.map { " k10aMedianMs=\(String(format: "%.2f", $0))" } ?? ""
            let identity = highlightIdentity.map { " sets=\($0.sets) identity=\($0.digest)" } ?? ""
            emit(Line(publicText: "\(prefix) count=\(modules.count) \(sum.fields(for: kind))\(pictures)\(passage)\(identity)\(sum.columns)"))
            for (id, result) in modules {
                emit(Line(publicText: "\(prefix) module \(result.fields(for: kind))", moduleID: Scan.Launch.field(id)))
            }
        }
    }

    private enum Failure: Error { case writableStore }

    // Include even sets whose module preflight refused. Sort the UTF-8
    // bytes in SQLite so canonically equivalent IDs stay distinct.
    private func highlightIdentity() throws -> (sets: Int, digest: String) {
        try database.read { db in
            let pairs = try Data.fetchAll(db, sql: """
                SELECT CAST(module_id || char(0) || id AS BLOB) AS pair FROM highlight_sets ORDER BY pair
                """)
            let bytes = Data(pairs.joined(separator: [0x0a]))
            return (pairs.count, String(LibrarySyncPass.digest(bytes).prefix(12)))
        }
    }

    /// Measure the same chapter five times in the scratch library. Prefer
    /// one with actual marks, even if the first set happens to be empty.
    private func passageMedian(in library: LampLibrary) async throws -> Double {
        let sample = try database.read { db -> (String, Int)? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.translation_id, h.ref FROM highlights h JOIN highlight_sets s ON s.id = h.set_id
                ORDER BY h.id LIMIT 1
                """) else { return nil }
            return (row["translation_id"], row["ref"])
        }
        let (translation, ref) = sample ?? ("", 1001001)
        let chapters = [(book: ref / 1_000_000, chapter: ref / 1000 % 1000)]
        var times = [UInt64]()
        for _ in 0..<5 {
            try Task.checkCancellation()
            let start = DispatchTime.now().uptimeNanoseconds
            try await timingRead(library, translation, chapters)
            times.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        return Double(times.sorted()[2]) / 1_000_000
    }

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
                        let scratch = LampLibrary(rootURL: root)
                        var report = try await PersonalConversion(
                            database: database, library: scratch, dryRun: true, afterStage: afterStage
                        ).compare(scan, exporter: exporter, folder: folder).report
                        if scan.kind == .highlights {
                            report.highlightIdentity = try highlightIdentity()
                            report.passageMedianMS = try? await passageMedian(in: scratch)
                        }
                        return report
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

/// What is at a path, never following a link there. Only an absence reads as
/// nothing: a place that can't be read throws.
enum PathKind {
    case nothing, file, folder, link, other

    init(at url: URL) throws {
        guard let mode = try Self.info(at: url)?.st_mode else { self = .nothing; return }
        self = switch mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .folder
        case S_IFLNK: .link
        default: .other
        }
    }

    static func info(at url: URL) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) != 0 else { return info }
        // No file can have such a path: a name too long, or no folder on the way.
        guard [ENOENT, ENOTDIR, ELOOP, ENAMETOOLONG].contains(errno) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return nil
    }

    /// A file by where it is on the volume, whatever its name's spelling.
    struct Place: Hashable {
        let device: dev_t
        let number: ino_t

        init(_ url: URL) throws {
            guard let info = try PathKind.info(at: url) else { throw CocoaError(.fileReadNoSuchFile) }
            (device, number) = (info.st_dev, info.st_ino)
        }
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
    /// The server the old store last finished a sync with (`UserSettingsSyncManager.lastSyncedSource`), or nil.
    var lastSyncedSource: String?
    /// The server in use, or nil with sync off.
    var activeSource: String?
    var withheldLedger = Set<Key>()
    var afterStage: (ModuleType, URL) async throws -> Void = { _, _ in }
    var hook: (LibraryConversion.Step) throws -> Void = { _ in }
    var keepBackup: (URL) throws -> Void = { _ in }
    typealias Records = [LampExactID: LampSyncEditableModules.ModuleRecord]
    var renameTimes: (Records) async throws -> [LampExactID: Int64] = { _ in [:] }

    // Earlier builds staged copies alongside pictures. Preserve other
    // hidden media and directories.
    func sweepTemporaryPictures(_ scope: LampMediaScope) throws {
        let folder = library.rootURL.appendingPathComponent("Media/\(scope.folder)")
        let manager = FileManager.default
        guard let files = manager.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let file as URL in files {
            try Task.checkCancellation()
            guard LibrarySyncPass.isTemporaryMedia(file),
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try manager.removeItem(at: file)
        }
    }

    static func copyMissingPicture(from source: URL, to target: URL) throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: target.path), files.fileExists(atPath: source.path) else { return }
        try Picture(source: source, destination: target).install()
    }

    /// A picture this conversion puts in the library, so that taking it back
    /// takes nothing else.
    struct Placed: Codable {
        /// Below the library's folder.
        let path: String
        let digest: String
    }

    /// Takes those out again, unless one has become another file since. Its
    /// folder goes with the last picture in it.
    func takeBack(_ pictures: [Placed]) throws {
        for placed in pictures {
            try Task.checkCancellation()
            let place = library.rootURL.appendingPathComponent(placed.path)
            guard try Picture(source: place, destination: place).occupant() == place, try PathKind(at: place) == .file else { continue }
            if try LampSyncContentRevision.digest(forFileAt: place) == placed.digest { try FileManager.default.removeItem(at: place) }
            let folder = place.deletingLastPathComponent()
            if try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty { try FileManager.default.removeItem(at: folder) }
        }
    }

    var damagedPicture: (String, String, Bool) -> Void = { _, _, _ in }
    var uploadedDigest: (String) -> String? = { _ in nil }

    /// The manifest can still own an earlier picture no current row mentions.
    /// After the claim core answers those members from disk. Repair interrupted
    /// copies, but only introduce a new file with bytes agreed at this source.
    /// `placed` are the moved items' own.
    func keepPublishedPictures(
        _ server: LibraryConversion.Server, records: LampSyncFileRecords, placed: Set<PathKind.Place>,
        willPlace: ([Placed]) throws -> Void = { _ in }, takeOut: (URL) throws -> Void
    ) throws {
        var pictures = [Picture](), placed = placed
        for member in server.manifest.members where member.kind == .devotionalMedia {
            try Task.checkCancellation()
            let parts = LampPath.components(member.path)
            guard parts.count == 4, LampExactID.same(parts[1], WritingCollection.id),
                  LampPortableDevotionalMedia.isSafePathComponent(parts[3]),
                  let folder = LampPortableDevotionalMedia.folderURL(
                    rootURL: library.rootURL, scope: .devotional, ownerID: parts[2]
                  ) else { continue }
            let target = folder.appendingPathComponent(parts[3])
            let digest = records.record(member.path, in: server.source)?.uploadedDigest
            let picture = Picture(source: database.documentsURL.appendingPathComponent(member.path),
                                  destination: target, uploadedDigest: digest)
            if try digest != nil || picture.occupant() != nil { pictures.append(picture) }
        }
        try place(pictures, placed: &placed, willPlace: willPlace, takeOut: takeOut)
    }

    /// Puts pictures in the library. What is there and isn't a picture's own
    /// is taken out first, even if nothing can replace it: left, it would go
    /// to a server as a change to the good copy there. One that suits another
    /// item stays, and `check` finds it isn't this one's. `willPlace` is told
    /// of them before any is there.
    private func place(
        _ pictures: [Picture], placed: inout Set<PathKind.Place>,
        willPlace: ([Placed]) throws -> Void, takeOut: (URL) throws -> Void
    ) throws {
        var waiting = [Picture]()
        for picture in pictures {
            try Task.checkCancellation()
            if try picture.isInPlace() { placed.insert(try .init(picture.destination)) } else { waiting.append(picture) }
        }
        let coming = try waiting.compactMap { picture -> Placed? in
            guard try PathKind(at: picture.source) == .file else { return nil }
            guard let path = LampPath.relativePath(of: picture.destination, under: library.rootURL) else { throw Failure.badDestination }
            return Placed(path: path, digest: try picture.uploadedDigest ?? LampSyncContentRevision.digest(forFileAt: picture.source))
        }
        if !coming.isEmpty { try willPlace(coming) }
        for picture in waiting {
            try Task.checkCancellation()
            if let occupant = try picture.occupant() {
                if placed.contains(try .init(occupant)) { continue }
                try takeOut(occupant)
            }
            if try PathKind(at: picture.source) == .file, try picture.install() {
                placed.insert(try .init(picture.destination))
            }
        }
    }

    struct FetchedModule {
        let archive: URL
        let identity: LampFileIdentity
        let digest: String
    }
    var fetchedModules: [LampExactID: FetchedModule] = [:]

    enum Failure: Error { case missingModule, invalidLedger, missingSet, readOnly, badDestination }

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
                guard id.utf8.elementsEqual(bytes) else { throw Failure.missingModule }
                if id.utf8.contains(0) {
                    counts[LampExactID(id)] = try Int64.fetchOne(db, sql: """
                        SELECT changes FROM devotional_collection_changes WHERE module_id = CAST(? AS TEXT)
                        """, arguments: [bytes]) ?? 0
                } else {
                    counts[LampExactID(id)] = try ModuleDatabase.collectionChanges(moduleID: id, in: db)
                }
            }
            changes = counts
            ledger = try PersonalConversion.ledgerRows(db, kinds: Scan.ledgerKinds(kind))
            conflicts = try Self.conflictRows(kind, in: db)
        }

        static func conflictRows(_ kind: ModuleType, in db: Database) throws -> [Conflict] {
            try Row.fetchAll(db, sql: """
                SELECT module_id, entry_key, payload FROM sync_pending_module_conflicts
                WHERE type = ? ORDER BY module_id, entry_key
                """, arguments: [kind.rawValue]).map {
                Conflict(module: LampExactID($0["module_id"]), key: LampExactID($0["entry_key"]), payload: $0["payload"])
            }
        }
    }

    func readOnly<T>(_ file: URL, _ body: (Database) throws -> T) throws -> T {
        var config = Configuration()
        config.readonly = true
        // The app has its own connection to the library's UserData.sqlite.
        // Each of its commits briefly locks out readers, even with no rows
        // changed. Wait, as core's own connections to that file do.
        config.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: file.path, configuration: config)
        return try queue.read(body)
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

    /// What a comparison found different, by the keys the old store has.
    struct Differing {
        var modules = Set<LampExactID>()
        var items: [LampExactID: Set<LampExactID>] = [:]
        var conflicts: [LampExactID: Set<LampExactID>] = [:]
        /// The ledger's keys for the items, where a note's isn't its row's ID.
        var ledger = Set<Key>()
    }

    private struct Cloud {
        let file: URL
        let before: URL
        /// The keys core has the copies under, each with the old store's.
        let keys: [LampExactID: LampExactID]
        var setAside = Set<LampExactID>()
    }

    fileprivate enum Item: Hashable {
        case verse(Int)
        case writing(LampExactID)

        /// What a pending conflict about it is kept under.
        var conflictKey: LampExactID {
            switch self {
            case .verse(let verse): LampExactID(String(verse))
            case .writing(let id): id
            }
        }
    }

    private struct Export {
        let module: Module
        let role: Scan.Role
        let changes: Int64
        let file: URL
        var cloud: Cloud?
        let before: URL
        var renamedAt: Int64?
        var setID: String?
        var pictures: [Picture] = []
        var held: [Key: Held] = [:]
        var mergingVerses = false
        var tiedVerses = Set<Data>()
        var result = Result()
        var differing = Set<Item>()
        /// The keys of every conflict it had to move, and of those that differ.
        var conflicts = Set<LampExactID>()
        var differingConflicts = Set<LampExactID>()

        mutating func differs(_ item: Item, ofConflict: Bool) {
            if ofConflict { differingConflicts.insert(item.conflictKey) } else { differing.insert(item) }
        }

        var owner: String {
            guard role == .collection else { return module.id }
            return module.type == .notes ? LampPersonalModule.notes.id : LampPersonalModule.writing.id
        }
    }

    func compare(
        _ scan: Scan.Report, exporter: ModuleSyncManager, folder: URL, snapshot: Snapshot? = nil,
        willPlace: ([Placed]) throws -> Void = { _ in }, takeOut: (URL) throws -> Void = { _ in }
    ) async throws -> (report: Report, fingerprint: LibraryFingerprint) {
        try Task.checkCancellation()
        let kind = scan.kind
        let backup = folder.appendingPathComponent(kind.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let root = library.rootURL
        var report = Report(kind: kind)
        var exports: [Export] = []
        var records = Records()
        let pending = try snapshot?.conflicts ?? database.read { try Snapshot.conflictRows(kind, in: $0) }
        for (index, owner) in scan.modules.enumerated() {
            try Task.checkCancellation()
            // A rehearsal has no server. Its export would mark the file editable.
            if dryRun, kind != .highlights, owner.role == .readOnly {
                report.modules.append((owner.id, Result(items: owner.items, readOnlySkipped: 1)))
                continue
            }
            guard let role = owner.role, owner.counts[.invalidPath] == nil,
                  owner.counts[.multipleSets] == nil, owner.counts[.noSet] == nil else {
                var result = Result(items: owner.items)
                result.add(.refused)
                report.modules.append((owner.id, result))
                report.differing.modules.insert(LampExactID(owner.id))
                continue
            }
            let changes = try snapshot?.changes[LampExactID(owner.id)] ?? database.devotionalCollectionChanges(moduleID: owner.id)
            guard let module = try database.registry.oldModule(id: owner.id, excluding: []), module.type == kind else {
                throw Failure.missingModule
            }
            let file = backup.appendingPathComponent("\(index).lamp")
            let bytes: Data
            let rejected = dryRun ? [] : owner.rejected
            switch kind {
            case .notes: bytes = try exporter.exportNoteModuleToSQLite(module, excluding: rejected)
            case .devotional: bytes = try exporter.exportDevotionalModuleToSQLite(module, excluding: rejected)
            case .highlights: bytes = try exporter.exportHighlightModuleToSQLite(module)
            default: throw Failure.missingModule
            }
            try Task.checkCancellation()
            try bytes.write(to: file)
            let before = try unpack(file, to: folder.appendingPathComponent("\(kind.rawValue)-\(index).sqlite"))
            let waiting = pending.filter {
                $0.module == LampExactID(module.id) && (dryRun || !owner.conflictsAside.contains($0.key))
            }
            let (cloud, unreadable) = try conflicts(
                module, pending: waiting, backup: snapshot != nil, file: backup.appendingPathComponent("\(index)-cloud.lamp"),
                before: before.appendingPathExtension("cloud")
            )
            try Task.checkCancellation()
            var export = Export(module: module, role: role, changes: changes, file: file, cloud: cloud, before: before)
            export.conflicts = Set(waiting.map(\.key))
            export.differingConflicts = unreadable
            export.result.add(.conflictCopy, unreadable.count)
            export.mergingVerses = !dryRun && role != .readOnly && owner.counts[.differingPairs] != nil
            try inspect(&export, root: root, records: &records)
            // The other copy may be the only one that names a picture.
            // It contributes no held items or change dates.
            if let cloud {
                try readOnly(cloud.before) { try inspectEntries($0, export: &export, root: root, conflict: true) }
            }
            exports.append(export)
        }

        try hook(.exported)
        let dates = try await renameTimes(records)
        if kind == .devotional {
            // The export can also name a picture just in Markdown. Count
            // what the copy leaves behind, including folders with no owner.
            var referenced = Set(exports.flatMap(\.pictures).map {
                LampBookMediaFiles.fileSystemKey($0.source.standardizedFileURL.path)
            })
            if dryRun { referenced.formUnion(scan.readOnlyWritingPictures) }
            let files = LibrarySyncPass.mediaFiles(
                in: database.documentsURL, directory: LampSyncFolderLayout.devotionalMediaDirectory
            )
            report.unreferencedFiles = files.values.filter {
                !referenced.contains(LampBookMediaFiles.fileSystemKey($0.standardizedFileURL.path))
            }.count
        }

        let allRows = try snapshot?.ledger ?? database.read { try Self.ledgerRows($0, kinds: scan.ledger.map(\.kind)) }
        let rows = allRows.filter { !withheldLedger.contains($0.key) }
        try Task.checkCancellation()
        try await join(rows, into: library, backup: backup)
        try hook(.joined)

        // All of them before any module is staged, so that one run finds every
        // item with a bad picture. A later run could only set the kind aside.
        try place(exports.flatMap(\.pictures), placed: &report.placedPictures, willPlace: willPlace, takeOut: takeOut)
        let history = try importHistory(for: exports)
        for index in exports.indices {
            try Task.checkCancellation()
            guard exports[index].result.differences[.refused] == nil else { continue }
            let id = LampExactID(exports[index].module.id)
            exports[index].renamedAt = LampSyncEditableModules.renameTime(dates[id])
            do {
                try await stage(&exports[index], in: library, history: history[id] ?? ImportHistory())
                try hook(.staged(exports[index].module.id))
            } catch LampLibraryError.unsafeModuleIdentifier, LampLibraryError.reservedModuleIdentifier {
                exports[index].result.add(.refused)
            } catch LampLibraryError.invalidPersonalContent("Add devotional content before saving.") {
                exports[index].result.add(.refused)
                exports[index].differing.formUnion(try blankWritings(in: exports[index].before))
            }
        }
        try hook(.personalStaged)
        try await afterStage(kind, root)
        try Task.checkCancellation()
        let staged = try readOnly(root.appendingPathComponent("UserData.sqlite")) {
            try Self.ledgerRows($0, kinds: scan.ledger.map(\.kind))
        }
        var remaining = try Self.ledgerDifferences(rows, staged, exports: exports)
        for var export in exports {
            try Task.checkCancellation()
            let id = export.module.id
            for (key, held) in export.held where remaining.remove(key) != nil {
                export.result.add(.ledger)
                if let item = held.item { export.differing.insert(item) }
            }
            for picture in export.pictures {
                try Task.checkCancellation()
                let check = try picture.check()
                if !check.matches || check.damagedLocal {
                    let path = picture.path(in: database.documentsURL)
                    if check.damagedLocal { damagedPicture(id, path, check.matches) }
                    if !check.matches {
                        export.result.add(.picture)
                        if let item = picture.item { export.differs(item, ofConflict: picture.ofConflict) }
                        export.result.firstPictureMismatch = export.result.firstPictureMismatch ?? path
                    }
                }
            }
            if export.result.differences[.refused] == nil {
                if let cloud = export.cloud {
                    try await compareCopies(cloud, export: &export)
                }
                do {
                    try await compareArchive(&export, in: library)
                } catch LampWebDAVCompatibilityError.missingDevotionalMedia, LampWebDAVCompatibilityError.archiveConversionFailed {
                    // Core refuses to export a writing with a missing picture
                    // or a media list it can't read. Count the refusal
                    // without losing the other modules.
                    export.result.add(.refused)
                }
            }
            // The projection measures these changes even when all the
            // flattened words match. Only a rehearsal can accept them.
            if !dryRun { export.result.refuseLosses() }
            if export.result.losesWords { try name(export, in: &report.differing) }
            if try database.devotionalCollectionChanges(moduleID: id) != export.changes {
                export.result.add(.changedDuringRead)
            }
            report.modules.append((id, export.result))
        }
        report.unassigned.add(.ledger, remaining.count)
        let fingerprint = try readOnly(root.appendingPathComponent("UserData.sqlite")) { db in
            try Self.checkCoverage(db, kind: kind, exports: exports, result: &report.unassigned)
            return try LibraryFingerprint(kind, in: db)
        }
        return (report, fingerprint)
    }

    /// Core refuses the whole file for a writing with nothing in it.
    private func blankWritings(in file: URL) throws -> Set<Item> {
        try readOnly(file) { db in
            Set(try DevotionalEntry.fetchAll(db, sql: "SELECT * FROM devotional_entries").filter {
                !LampLibrary.hasAuthoredContent(LampPersonalWritingFile.writing(from: $0.writingFileRow(moduleID: $0.moduleId)))
            }.map { .writing(LampExactID($0.id)) })
        }
    }

    /// Names what differs in a module by its rows in the old store, or the
    /// whole module if no row there accounts for it.
    private func name(_ export: Export, in differing: inout Differing) throws {
        let id = LampExactID(export.module.id)
        var rows = Set<LampExactID>()
        // A read-only module moves as the server's own file or not at all.
        for item in export.role == .readOnly ? [] : export.differing {
            switch item {
            case .verse(let verse):
                rows.formUnion(try database.read {
                    try ConversionInventory.notes(of: export.module.id, onVerse: verse, in: $0)
                })
                differing.ledger.insert(Key(.note, NoteEntry.panelID(moduleId: export.module.id, verseId: verse)))
            case .writing(let writing):
                // The library can have one the old store doesn't.
                if export.held[Key(.devotional, writing.string)] != nil { rows.insert(writing) }
            }
        }
        // A copy can be of another verse than the conflict it is in. When the
        // store has no conflict under its key, it could be any of them.
        let named = export.differingConflicts.isSubset(of: export.conflicts) ? export.differingConflicts : export.conflicts
        // Setting an item aside takes the conflict about it too.
        let conflicts = export.role == .readOnly ? [] : named.subtracting(export.differing.map(\.conflictKey))
        guard !rows.isEmpty || !conflicts.isEmpty else {
            differing.modules.insert(id)
            return
        }
        if !rows.isEmpty { differing.items[id] = rows }
        if !conflicts.isEmpty { differing.conflicts[id] = conflicts }
    }

    func libraryFingerprint(_ kind: ModuleType) throws -> LibraryFingerprint {
        try readOnly(library.rootURL.appendingPathComponent("UserData.sqlite")) { try LibraryFingerprint(kind, in: $0) }
    }

    // Read in the coverage snapshot and again inside the claim. Tables
    // without revision triggers only expose changes to count or last rowid.
    struct LibraryFingerprint: Equatable {
        private var revisions: [Int64?] = []
        private var tables: [Bounds] = []

        private struct Bounds: Equatable, FetchableRecord, Decodable {
            let count: Int64
            let last: Int64?
        }

        init(_ kind: ModuleType, in db: Database) throws {
            func bounds(_ table: String, kinds: [String] = []) throws -> Bounds {
                let filter = kinds.isEmpty ? "" : " WHERE kind IN (\(kinds.map { _ in "?" }.joined(separator: ",")))"
                return try Bounds.fetchOne(db, sql: "SELECT COUNT(*) AS count, MAX(rowid) AS last FROM \(table)\(filter)",
                                           arguments: StatementArguments(kinds))!
            }
            if kind == .highlights {
                tables = try [bounds("highlights"), bounds("highlight_themes"), bounds("highlight_sets")]
            } else {
                let conflict: LampSyncConflict.Kind = kind == .notes ? .note : .devotional
                revisions = try [conflict.rawValue, "editable_module"].map {
                    try Int64.fetchOne(db, sql: "SELECT revision FROM personal_revisions WHERE kind = ?", arguments: [$0])
                }
                tables = try [bounds("sync_conflicts", kinds: [conflict.rawValue])]
            }
            tables.append(try bounds("personal_sync_ledger", kinds: Scan.ledgerKinds(kind).map(\.rawValue)))
        }
    }

    /// The other copies, and the keys of any that can't be read, or that are
    /// of another item than the conflict is or one with the ID of another's.
    /// Those will never read better, and no one file can hold them all.
    private func conflicts(
        _ module: Module, pending: [Snapshot.Conflict], backup: Bool, file: URL, before: URL
    ) throws -> (cloud: Cloud?, unreadable: Set<LampExactID>) {
        guard !pending.isEmpty else { return (nil, []) }
        if backup {
            try JSONEncoder().encode(pending.map(\.payload)).write(to: file.appendingPathExtension("json"))
        }
        let decoder = JSONDecoder()
        var unreadable = Set<LampExactID>()
        var taken = Set<LampExactID>()
        func read<T: Decodable>(_ type: T.Type, named name: (T) -> (key: String, id: String)) throws -> [T] {
            try pending.compactMap { conflict in
                do {
                    let copy = try decoder.decode(type, from: conflict.payload), (key, id) = name(copy)
                    if LampExactID(key) == conflict.key, taken.insert(LampExactID(id)).inserted { return copy }
                } catch is DecodingError {}
                unreadable.insert(conflict.key)
                return nil
            }
        }
        if module.type == .notes {
            let notes = try read(NoteConflict.self) { (String($0.cloudEntry.verseId), $0.cloudEntry.id) }.map(\.cloudEntry)
            guard !notes.isEmpty else { return (nil, unreadable) }
            try ModuleSyncManager.notesArchive(notes, moduleID: module.id).write(to: file)
        } else {
            let copies = try read(DevotionalConflict.self) { ($0.cloudEntry.id, $0.cloudEntry.id) }.map(\.cloudEntry)
            guard !copies.isEmpty else { return (nil, unreadable) }
            let writings = copies.map { copy in
                var row = DevotionalEntry(from: copy, moduleId: module.id)
                // The app initializer dates a new writing now. Preserve absent dates here.
                row.created = copy.meta.created ?? 0
                row.lastModified = copy.meta.lastModified
                return row
            }
            try ModuleSyncManager.writingsArchive(writings, moduleID: module.id, name: module.name).write(to: file)
        }
        let keys = pending.filter { !unreadable.contains($0.key) }.map { conflict -> (LampExactID, LampExactID) in
            guard module.type == .notes, let verse = Int(conflict.key.string) else { return (conflict.key, conflict.key) }
            return (LampExactID(NoteEntry.panelID(moduleId: module.id, verseId: verse)), conflict.key)
        }
        return (Cloud(file: file, before: try unpack(file, to: before), keys: Dictionary(keys) { first, _ in first }), unreadable)
    }

    private struct ImportHistory {
        var records = LampSyncFileRecords()
        var removedHere: [String: Int64] = [:]
    }

    // Read both tables once, before any planning seeds. Match bytes before
    // handing core a String-keyed dictionary for just this module.
    private func importHistory(for exports: [Export]) throws -> [LampExactID: ImportHistory] {
        var paths: [Data: (id: LampExactID, path: String)] = [:]
        for export in exports where export.role == .editable {
            let module = export.module
            let path = try LampSyncFolderLayout.modulePath(kind: .init(module.type), moduleID: module.id)
            let target = (LampExactID(module.id), path)
            paths[Data(path.utf8)] = target
            if module.type == .devotional, let old = LampSyncFolderLayout.formatThreePath(ofFormatFour: path) {
                paths[Data(old.utf8)] = target
            }
        }
        guard !paths.isEmpty else { return [:] }
        return try database.read { db in
            var history: [LampExactID: ImportHistory] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT source, CAST(path AS BLOB) AS path, uploaded_digest FROM sync_file_records
                """)
            while let row = try rows.next() {
                try Task.checkCancellation()
                let key: Data = row["path"]
                guard let (id, path) = paths[key] else { continue }
                let source: String = row["source"]
                // A format-4 record supersedes the old path at that source.
                if !key.elementsEqual(path.utf8), history[id]?.records.record(path, in: source) != nil { continue }
                history[id, default: .init()].records.sources[source, default: .init()].files[path] =
                    .init(uploadedDigest: row["uploaded_digest"])
            }
            let removals = try Row.fetchCursor(db, sql: """
                SELECT CAST(path AS BLOB) AS path, at FROM sync_pending_manifest_changes WHERE change = 'delete'
                """)
            while let row = try removals.next() {
                try Task.checkCancellation()
                guard let (id, path) = paths[row["path"]] else { continue }
                let stamp: Int64 = row["at"]
                history[id, default: .init()].removedHere[path] = max(stamp, history[id]?.removedHere[path] ?? stamp)
            }
            return history
        }
    }

    // Conflict copies bypass the writer that clears redundant fields.
    // Keep the backup and comparison rows untouched.
    private func writingFileForImport(_ file: URL, unpacked: URL) throws -> URL {
        let ids = try readOnly(unpacked) { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, content_json, footnotes_json FROM devotional_entries WHERE footnotes_json IS NOT NULL
                """)
            var ids: [String] = []
            while let row = try rows.next() {
                try Task.checkCancellation()
                if LampPersonalWritingFile.Row.footnotesRepeatBody(row["footnotes_json"], content: row["content_json"]) {
                    ids.append(row["id"])
                }
            }
            return ids
        }
        guard !ids.isEmpty else { return file }
        let scratch = unpacked.appendingPathExtension("projected")
        let archive = scratch.appendingPathExtension("lamp")
        try FileManager.default.copyItem(at: unpacked, to: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let queue = try DatabaseQueue(path: scratch.path)
        try queue.write { db in
            let clear = try db.makeStatement(sql: "UPDATE devotional_entries SET footnotes_json = NULL WHERE id = ?")
            for id in ids {
                try Task.checkCancellation()
                try clear.execute(arguments: [id])
            }
        }
        try queue.close()
        try LampZlib.compress(fileAt: scratch, to: archive)
        return archive
    }

    private func stage(_ export: inout Export, in library: LampLibrary, history: ImportHistory) async throws {
        let module = export.module
        try Task.checkCancellation()
        if module.type == .highlights {
            guard let set = export.setID else { throw Failure.missingSet }
            _ = try await library.importHighlightSetForSync(
                from: export.file, setID: set, moduleID: module.id, firstConversion: true
            )
        } else if export.role == .readOnly {
            // The phone export is for backup and picture discovery only.
            guard export.cloud == nil, fetchedModules[LampExactID(module.id)] != nil else { throw Failure.readOnly }
            return
        } else if export.role == .editable {
            _ = try await library.createEditableModule(
                kind: module.type == .notes ? .notes : .devotional, name: module.name, description: module.description,
                author: module.author, version: module.version, id: module.id, renamedAt: export.renamedAt
            )
            try Task.checkCancellation()
            try await library.importEditableModule(
                from: export.file, forSync: true, firstConversion: true,
                records: history.records, removedHere: history.removedHere
            )
        } else if module.type == .notes {
            _ = try await library.importNotesForSync(from: export.file, firstConversion: true)
        } else {
            _ = try await library.importWritingsForSync(from: export.file, firstConversion: true)
        }
        if let cloud = export.cloud {
            try Task.checkCancellation()
            let other = module.type == .devotional
                ? try writingFileForImport(cloud.file, unpacked: cloud.before) : cloud.file
            let answer = try await library.setAsideSyncConflicts(from: other)
            export.cloud?.setAside = Set(answer.setAside.map(LampExactID.init))
            export.result.add(.notHeld, answer.notHeld.count)
            export.result.add(.alreadyMatching, answer.alreadyMatching.count)
            export.result.add(.skipped, answer.skippedIDs.count)
        }
    }
}

extension PersonalConversion {
    struct Key: Hashable {
        let kind: LampPersonalItemKind
        let id: LampExactID

        init(_ kind: LampPersonalItemKind, _ id: String) {
            self.kind = kind
            self.id = LampExactID(id)
        }
    }
}

private extension PersonalConversion {
    struct Held {
        let modified: Int?
        var item: Item?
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
        // The server last synced with had this device's copies, whichever is
        // in use now: unless it counts as met, what others deleted there since
        // would be taken for something else, and go back to them.
        //
        // The deletions here are its only while it is in use. The old store
        // doesn't say where it heard of one, and a first pass at a server
        // chosen since, cut off, can have brought some.
        let owner = LampExactID.same(lastSyncedSource, activeSource) ? lastSyncedSource : nil
        if owner == nil, let lastSyncedSource {
            try await library.mergePersonalDeletionLedger(.init(), lastSyncedAt: lastSyncedSource)
        }
        for ledger in batches {
            try Task.checkCancellation()
            try await library.mergePersonalDeletionLedger(ledger, lastSyncedAt: owner)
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
        var uploadedDigest: String?
        var item: Item?
        var ofConflict = false

        /// What has its name in the library, or the name of a folder it goes in.
        func occupant() throws -> URL? {
            let owner = destination.deletingLastPathComponent()
            for folder in [owner.deletingLastPathComponent(), owner] {
                switch try PathKind(at: folder) {
                case .nothing: return nil
                case .folder: continue
                default: return folder
                }
            }
            return try PathKind(at: destination) == .nothing ? nil : destination
        }

        /// Whether the library has it: as agreed with the server, or else as it
        /// is here.
        func isInPlace() throws -> Bool {
            guard try occupant() == destination, try PathKind(at: destination) == .file else { return false }
            let held = try LampSyncContentRevision.digest(forFileAt: destination)
            if let uploadedDigest { return held == uploadedDigest }
            return try PathKind(at: source) == .file && held == LampSyncContentRevision.digest(forFileAt: source)
        }

        /// A crash may leave a private temporary file, never a partial sync
        /// member. It only fills gaps: a library file that arrived since the
        /// flip can be newer than Documents. False if what is here isn't what
        /// the server agreed to, and must never become a local edit.
        @discardableResult func install() throws -> Bool {
            let manager = FileManager.default
            let folder = destination.deletingLastPathComponent()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            // Core fingerprints every regular file below the media folder.
            // Stage in the app's temporary directory on the same volume.
            let temporary = manager.temporaryDirectory.appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? manager.removeItem(at: temporary) }
            try manager.copyItem(at: source, to: temporary)
            if let uploadedDigest, try LampSyncContentRevision.digest(forFileAt: temporary) != uploadedDigest { return false }
            try manager.moveItem(at: temporary, to: destination)
            return true
        }

        func path(in documents: URL) -> String {
            LampPath.relativePath(of: source, under: documents) ?? source.lastPathComponent
        }

        func check() throws -> (matches: Bool, damagedLocal: Bool) {
            let local = try PathKind(at: source) == .file ? LampSyncContentRevision.digest(forFileAt: source) : nil
            let damaged = uploadedDigest != nil && local != nil && local != uploadedDigest
            guard let expected = uploadedDigest ?? local, try PathKind(at: destination) == .file
            else { return (false, damaged) }
            return (try LampSyncContentRevision.digest(forFileAt: destination) == expected, damaged)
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
            if export.mergingVerses {
                let tied = try Int.fetchAll(db, sql: """
                    SELECT verse_id FROM note_entries n
                    WHERE COALESCE(last_modified, 0) = (SELECT MAX(COALESCE(last_modified, 0))
                        FROM note_entries WHERE verse_id = n.verse_id)
                    GROUP BY verse_id HAVING COUNT(*) > 1
                    """)
                export.tiedVerses = Set(tied.map { Data(NoteEntry.panelID(moduleId: module.id, verseId: $0).utf8) })
            }
            try inspectEntries(db, export: &export, root: root, conflict: false)
        }
    }

    /// A picture list or link in the item's own row that names no file.
    private static func isBadReference(_ error: Error) -> Bool {
        error is LampPortableDevotionalMedia.ReferenceError || error is LampPortableDevotionalMedia.MetadataError
            || error is LampSyncFolderLayout.PathError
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
            let item = notes ? Item.verse(verse) : .writing(LampExactID(id))
            if !conflict {
                export.result.items += 1
                if export.role != .readOnly {
                    export.held[Key(notes ? .note : .devotional, id)] = Held(modified: row["last_modified"], item: item)
                }
            }
            let owner = !notes ? id : NoteMedia.isKeptByVerse(module.id) ? NoteMedia.owner(verse)
                : LampLibrary.noteModuleMediaOwnerID(module.id)
            do {
                var names = try LampPortableDevotionalMedia.filenames(in: row["media_json"])
                // Only writings can name a file directly outside the media list.
                if !notes { names += try Scan.linkedPictures(row["content_json"], writingID: owner) }
                for name in Set(names.map(LampExactID.init)).map(\.string) {
                    let path = notes ? try NoteMedia.remotePath(filename: name, moduleId: module.id, verseId: verse)
                        : try LampPortableDevotionalMedia.iOSRemotePath(moduleID: module.id, devotionalID: id, filename: name)
                    guard let folder = LampPortableDevotionalMedia.folderURL(
                        rootURL: root, scope: notes ? .note : .devotional, ownerID: owner
                    ) else { throw LampPortableDevotionalMedia.ReferenceError.unsafeFilename(owner) }
                    export.pictures.append(Picture(source: database.documentsURL.appendingPathComponent(path),
                                                   destination: folder.appendingPathComponent(name),
                                                   uploadedDigest: uploadedDigest(path), item: item, ofConflict: conflict))
                }
            } catch where Self.isBadReference(error) {
                // Count the remaining rows and their pictures, but don't stage the module.
                if export.result.differences[.refused] == nil { export.result.add(.refused) }
                export.differs(item, ofConflict: conflict)
            }
        }
    }

    func unpack(_ file: URL, to destination: URL? = nil) throws -> URL {
        let url = destination ?? file.appendingPathExtension("sqlite")
        try LampZlib.decompress(fileAt: file, to: url, maximumBytes: LampZlib.largestModule)
        return url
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

extension PersonalConversion {
    // An archive only sees rows under its own module or set. Check the
    // other direction too. Reading pendingSyncConflicts would retire rows.
    private static func checkCoverage(_ db: Database, kind: ModuleType, exports: [Export], result: inout Result) throws {
        func ids(_ sql: String, _ arguments: StatementArguments = []) throws -> Set<Data> {
            Set(try Data.fetchAll(db, sql: sql, arguments: arguments))
        }
        let staged = exports.filter { $0.result.differences[.refused] == nil }
        if kind == .highlights {
            let sets = try ids("SELECT CAST(id AS BLOB) FROM highlight_sets")
            let covered = staged.compactMap { $0.setID.map { Data($0.utf8) } }
            result.add(.item, sets.subtracting(covered).count)
            // The document writer can omit a theme it cannot decode. Even
            // when every exported span and theme matched, none may be left.
            let rows = try Int.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM highlights) + (SELECT COUNT(*) FROM highlight_themes)
                """)
            let entries = staged.reduce(0) { $0 + $1.held.count } - covered.count
            result.add(.item, (rows ?? 0) - entries)
            return
        }
        let editable = try ids("SELECT CAST(id AS BLOB) FROM editable_modules WHERE kind = ?", [kind.rawValue])
        let records = staged.filter { $0.role == .editable }.map { Data($0.module.id.utf8) }
        result.add(.item, editable.symmetricDifference(records).count)
        let table = kind == .notes ? "personal_notes" : "personal_devotionals"
        // A noncanonical note key can be invisible even in an exported module.
        let covered = Dictionary(staged.filter { $0.role != .readOnly }.map { (Data($0.owner.utf8), $0.held) },
                                 uniquingKeysWith: { first, _ in first })
        let rows = try Row.fetchCursor(db, sql: "SELECT CAST(module_id AS BLOB), CAST(id AS BLOB) FROM \(table)")
        while let row = try rows.next() {
            try Task.checkCancellation()
            let owner: Data = row[0], id: Data = row[1]
            let key = Key(kind == .notes ? .note : .devotional, String(decoding: id, as: UTF8.self))
            if covered[owner]?[key] == nil || !key.id.string.utf8.elementsEqual(id) { result.add(.item) }
        }
        let conflict: LampSyncConflict.Kind = kind == .notes ? .note : .devotional
        let stashes = try ids("SELECT CAST(id AS BLOB) FROM sync_conflicts WHERE kind = ?", [conflict.rawValue])
        let keys = staged.compactMap(\.cloud).flatMap { $0.keys.keys.map { Data($0.string.utf8) } }
        let ties = Set(staged.flatMap(\.tiedVerses))
        let expected = Set(keys)
        result.add(.conflicts, expected.subtracting(stashes).count + stashes.subtracting(expected).subtracting(ties).count)
    }

    // Match by the phone's pending key, even when another held item could
    // take its place without changing the number of stashes.
    private func compareCopies(_ cloud: Cloud, export: inout Export) async throws {
        let notes = export.module.type == .notes
        let table = notes ? "note_entries" : "devotional_entries"
        let rows = try readOnly(cloud.before) { try Row.fetchAll($0, sql: "SELECT * FROM \(table)") }
        var expected = cloud.keys
        for row in rows {
            try Task.checkCancellation()
            let key = LampExactID(row["id"])
            guard let pending = expected.removeValue(forKey: key) else { continue }
            guard cloud.setAside.contains(key) else {
                export.result.add(.conflictCopy)
                export.differingConflicts.insert(pending)
                continue
            }
            let id = LampSyncConflict.identifier(kind: notes ? .note : .devotional, itemKey: key.string)
            var result = Result()
            do {
                let archive: Data
                var undated = Set<String>()
                switch try await library.syncConflictCopies(id: id) {
                case .note(_, let copy) where notes && LampExactID.same(copy.moduleID, export.owner):
                    archive = try LampPersonalNotesFile.archive([copy], moduleID: export.module.id)
                case .devotional(_, let copy) where !notes && LampExactID.same(copy.moduleID, export.owner):
                    if copy.created == nil { undated.insert("created") }
                    if copy.lastModified == nil { undated.insert("last_modified") }
                    archive = try LampPersonalWritingFile.archive(
                        [copy], moduleID: export.module.id, normalizingMediaIn: library.rootURL
                    )
                default:
                    export.result.add(.conflictCopy)
                    export.differingConflicts.insert(pending)
                    continue
                }
                try await LampSyncScratchFile.with { file in
                    try archive.write(to: file)
                    try readOnly(unpack(file)) { db in
                        guard let copy = try Row.fetchOne(db, sql: "SELECT * FROM \(table)") else {
                            result.add(.item)
                            return
                        }
                        try Self.compare(row, copy, table: table, role: export.role, renamedAt: nil,
                                         undated: undated, result: &result)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where dryRun || Self.isInCopy(error) {
                try Task.checkCancellation()
                export.result.add(.conflictCopy)
                export.result.add(.refused)
                export.differingConflicts.insert(pending)
                continue
            }
            if !dryRun { result.refuseLosses() }
            // Its words are all there, and the backup has how they looked.
            if result.losesWords {
                result.add(.conflictCopy)
                export.differingConflicts.insert(pending)
            }
            export.result.includeDifferences(result)
        }
        export.result.add(.conflictCopy, expected.count)
        export.differingConflicts.formUnion(expected.values)
    }

    /// Whether the copy itself is what couldn't be read. A failure that could
    /// come from the device, such as low space, is never put down to it.
    private static func isInCopy(_ error: Error) -> Bool {
        switch error {
        case is DecodingError, is LampPortableDevotionalMedia.ReferenceError,
             LampWebDAVCompatibilityError.missingDevotionalMedia, LampWebDAVCompatibilityError.archiveConversionFailed: true
        default: false
        }
    }

    private enum RowKey: Comparable {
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
        if module.type != .highlights, export.role == .readOnly {
            guard let fetched = fetchedModules[LampExactID(module.id)],
                  try LampSyncContentRevision.digest(forFileAt: fetched.archive) == fetched.digest else {
                export.result.add(.refused)
                return
            }
            return
        }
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
                    func item(_ row: Row) -> Item? {
                        switch module.type {
                        case _ where table == "module_meta": nil
                        case .notes: .verse(row["verse_id"])
                        case .devotional: .writing(LampExactID(row["id"]))
                        default: nil
                        }
                    }
                    let old: RowCursor
                    if table == "note_entries", export.mergingVerses {
                        // Core reads by verse and ID. The newest row wins,
                        // with the first ID retained on a tie. Compare all
                        // its authored columns under the destination key.
                        let columns = try before.columns(in: table).map {
                            $0.name == "id" ? "? || ':' || verse_id AS id" : $0.name.quotedDatabaseIdentifier
                        }
                        old = try Row.fetchCursor(before, sql: """
                            SELECT \(columns.joined(separator: ",")) FROM (
                                SELECT *, ROW_NUMBER() OVER (
                                    PARTITION BY verse_id ORDER BY COALESCE(last_modified, 0) DESC, id
                                ) AS priority FROM note_entries
                            ) WHERE priority = 1 ORDER BY id
                            """, arguments: [export.owner])
                    } else {
                        old = try Row.fetchCursor(before, sql: sql)
                    }
                    let new = try Row.fetchCursor(after, sql: sql)
                    var a = try old.next(), b = try new.next()
                    while a != nil || b != nil {
                        try Task.checkCancellation()
                        if let left = a, let right = b, key(left) == key(right) {
                            var result = Result()
                            try Self.compare(left, right, table: table, role: export.role, renamedAt: export.renamedAt,
                                             result: &result)
                            if result.losesWords, let item = item(left) { export.differing.insert(item) }
                            export.result.include(result)
                            a = try old.next()
                            b = try new.next()
                        } else {
                            export.result.add(.item)
                            if let left = a, b.map({ key(left) < key($0) }) ?? true {
                                if let item = item(left) { export.differing.insert(item) }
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
        if let media = entry.rebuiltMediaJSON { values["media_json"] = media.databaseValue }
        let repeated = row.footnotesRepeatBody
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
        func hasMarkup(_ value: Any?) -> Bool {
            guard let object = value as? [String: Any] else { return false }
            return ["annotations", "footnote_refs"].contains {
                (object[$0] as? [Any])?.isEmpty == false
            }
        }
        var flattenedFootnotes = false
        if repeated {
            // Core can rebuild the words, but not spans or references on them.
            let notes = decoded(row.footnotesJSON) as? [Any]
            flattenedFootnotes = notes?.contains { note in
                hasMarkup((note as? [String: Any])?["content"] ?? note)
            } == true
            row.footnotesJSON = nil
            if let notes, try !keepsWords(notes, in: nil) || !keepsMarkers(from: entry, to: row) {
                result.lostStructure.insert("footnotes_json")
            }
            if !flattenedFootnotes { result.markdownFootnotes += 1 }
        }
        let summary = decoded(row.summaryJSON)
        let footnotes = decoded(row.footnotesJSON)
        let structuredSummary = summary as? [String: Any]
        let definitions = footnotes as? [Any]
        var richSummary = false
        if let text = summary as? String { row.summaryJSON = try LampPersonalFile.jsonFragment(trimmed(text)) }
        if let text = footnotes as? String { row.footnotesJSON = try LampPersonalFile.jsonFragment(trimmed(text)) }
        if structuredSummary != nil || definitions != nil {
            // Core's plainText reader already trims each text leaf. Count
            // that here, but take the flattened words from core itself.
            let writing = LampPersonalWritingFile.writing(from: row)
            if let object = structuredSummary {
                _ = trimmed(object["text"] as? String)
                richSummary = hasMarkup(object)
                if richSummary { result.richSummary += 1 }
                if !keepsWords(object, in: writing.summary) { result.lostStructure.insert("summary_json") }
                row.summaryJSON = try LampPersonalFile.jsonFragment(writing.summary)
            }
            if let definitions, !definitions.isEmpty {
                for note in definitions {
                    if didTrim { break }
                    let content = (note as? [String: Any])?["content"] ?? note
                    _ = trimmed(content as? String ?? (content as? [String: Any])?["text"] as? String)
                }
                flattenedFootnotes = true
                if !keepsWords(definitions, in: writing.footnotes) { result.lostStructure.insert("footnotes_json") }
            }
            if let definitions {
                row.footnotesJSON = try LampPersonalFile.jsonFragment(writing.footnotes)
                if !definitions.isEmpty, try !keepsMarkers(from: entry, to: row) { result.lostStructure.insert("footnotes_json") }
            }
        }
        if flattenedFootnotes { result.flattenedFootnotes += 1 }
        if didTrim { result.trimmed += 1 }
        values["summary_json"] = row.summaryJSON.databaseValue
        values["footnotes_json"] = row.footnotesJSON.databaseValue

        // Compare the full rebuild, but count only search changes due to
        // lost structure, even when the same writing also lost a wrapper.
        guard didTrim || row.title != entry.title || values["content_json"] != nil
            || structuredSummary != nil || definitions != nil || repeated
        else { return values }
        let search = DevotionalEntry(row: row).searchText
        values["search_text"] = search.databaseValue
        if richSummary || flattenedFootnotes {
            if richSummary { row.summaryJSON = entry.summaryJson }
            if flattenedFootnotes { row.footnotesJSON = entry.footnotesJson }
            if !LampExactID.same(DevotionalEntry(row: row).searchText, search) {
                result.searchTextChanged += 1
            }
        }
        return values
    }

    /// Whether every marker in a writing leads to the same words once its
    /// footnotes are flat, as this app reads both. A flat field has no labels
    /// but those in its words, and runs what is between them together.
    private static func keepsMarkers(from old: DevotionalEntry, to flat: LampPersonalWritingFile.Row) throws -> Bool {
        var labels = Set<String>(), isKnown = true
        func find(in value: Any) {
            switch value {
            case let text as String: labels.formUnion(text.matches(of: /\[\^([^\]]+)\]/).map { String($0.output.1) })
            case let list as [Any]: list.forEach(find)
            case let object as [String: Any]:
                for (key, value) in object {
                    guard key == "footnote_refs", !(value is NSNull) else { find(in: value); continue }
                    guard let refs = value as? [[String: Any]] else { isKnown = false; continue }
                    for ref in refs { if let id = ref["id"] as? String { labels.insert(id) } else { isKnown = false } }
                }
            default: break
            }
        }
        func footnotes(_ entry: DevotionalEntry) -> [DevotionalFootnote]? {
            guard let writing = entry.toDevotional() else { return nil }
            return (writing.authoredMarkdown.map(Devotional.footnotes(definedIn:)) ?? []) + (writing.ownFootnotes ?? [])
        }
        for text in [old.contentJson, old.summaryJson, old.footnotesJson].compactMap({ $0 }) {
            find(in: (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) ?? text)
        }
        guard isKnown, let before = footnotes(old), let after = footnotes(DevotionalEntry(row: flat)) else { return false }
        return labels.allSatisfy { label in
            func words(_ list: [DevotionalFootnote]) -> String? {
                list.first { LampExactID.same($0.id, label) }.map { FootnoteDefinitions.words($0.plainText) }
            }
            return LampExactID.same(words(before), words(after))
        }
    }

    /// Whether text flattened from JSON has all of its words, in order, and
    /// lost only how they looked. A link, a reference, a source or anything
    /// not known here says something the words don't. With no flat text, the
    /// writing's body is already known to have the words.
    static func keepsWords(_ value: Any, in flat: String?) -> Bool {
        var words: [String] = []
        func absent(_ value: Any?) -> Bool { value == nil || value is NSNull || (value as? [Any])?.isEmpty == true }
        func looks(_ mark: [String: Any], _ text: String) -> Bool {
            guard Set(mark.keys).isSubset(of: ["type", "start", "end", "data", "text"]),
                  let type = mark["type"] as? String, ["emphasis", "bold", "italic", "underline"].contains(type)
            else { return false }
            if !absent(mark["text"]) {
                guard let part = mark["text"] as? String, text.range(of: part, options: .literal) != nil else { return false }
            }
            return absent(mark["data"]) || (mark["data"] as? [String: Any]).map { Set($0.keys).isSubset(of: ["style"]) } == true
        }
        func plain(_ value: Any) -> Bool {
            if let text = value as? String {
                words.append(text)
                return true
            }
            guard let object = value as? [String: Any], let text = object["text"] as? String,
                  Set(object.keys).isSubset(of: ["text", "annotations", "footnote_refs"]), absent(object["footnote_refs"])
            else { return false }
            words.append(text)
            return absent(object["annotations"]) || (object["annotations"] as? [[String: Any]])?.allSatisfy { looks($0, text) } == true
        }
        func definition(_ value: Any) -> Bool {
            guard let object = value as? [String: Any], let content = object["content"] else { return plain(value) }
            return Set(object.keys).isSubset(of: ["id", "content"]) && plain(content)
        }
        guard (value as? [Any]).map({ $0.allSatisfy(definition) }) ?? plain(value) else { return false }
        guard let flat else { return value is [Any] }
        var rest = flat[...]
        for text in words.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !text.isEmpty {
            guard let found = rest.range(of: text, options: .literal) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }

    private static func compare(
        _ old: Row, _ new: Row, table: String, role: Scan.Role, renamedAt: Int64?,
        undated: Set<String> = [], result: inout Result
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
            // The writer stamps an absent date with the clock. A real
            // phone date must survive, even if the clock happens to match.
            if undated.contains(name) {
                if lhs != .null && lhs != 0.databaseValue {
                    result.add(.column)
                    result.differingColumns.insert(name)
                }
                continue
            }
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
            if writing, name == "footnotes_json", try sameFootnotes(old, new, projected: lhs) { continue }
            result.add(name.hasSuffix("_json") ? .json : .column)
            result.differingColumns.insert(name)
        }
    }

    // The writer respects blocks. Comparison ignores them, since either
    // copy may omit formatting while retaining the same definitions.
    private static func sameFootnotes(_ old: Row, _ new: Row, projected: DatabaseValue) throws -> Bool {
        func copy(_ row: Row) throws -> LampDevotional {
            let entry = try DevotionalEntry(row: row)
            return LampPersonalWritingFile.writing(from: entry.writingFileRow(moduleID: entry.moduleId))
        }
        func emptyOrRepeated(_ writing: LampDevotional) -> Bool {
            writing.footnotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                || LampDevotionalFootnotes.fieldRepeatsBody(
                    footnotes: writing.footnotes, content: writing.content, contentJSON: nil
                )
        }
        let left = try copy(old), right = try copy(new)
        // A malformed field that failed to decode is still a conversion loss.
        if left.footnotes == nil && projected != .null { return false }
        if right.footnotes == nil && (new["footnotes_json"] as String?) != nil { return false }
        return LampExactID.same(left.footnotes, right.footnotes) || (emptyOrRepeated(left) && emptyOrRepeated(right))
    }

    private static func canonicalJSON(_ text: String) -> Data? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        else { return nil }
        return try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
    }
}

extension LampPersonalWritingFile.Row {
    var footnotesRepeatBody: Bool {
        Self.footnotesRepeatBody(footnotesJSON, content: contentJSON)
    }

    static func footnotesRepeatBody(_ field: String?, content: String) -> Bool {
        guard let field else { return false }
        let body = LampPortableDevotionalContent.plainText(from: content) ?? content
        return LampDevotionalFootnotes.fieldRepeatsBody(
            footnotesJSON: field, content: body,
            contentJSON: LampPortableDevotionalContent.isStructured(content) ? content : nil
        )
    }
}

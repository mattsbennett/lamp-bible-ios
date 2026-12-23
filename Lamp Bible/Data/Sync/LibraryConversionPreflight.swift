//  LibraryConversionPreflight.swift
//  Lamp Bible

import Foundation
import GRDB
import LampCore
import LampModuleKit
import OSLog

/// What would prevent moving each read-only kind out of usermodules.db.
/// No library is opened and no pass is started to answer this.
enum LibraryConversionPreflight {
    static let kinds: [ModuleType] = [.quiz, .plan, .dictionary, .book, .commentary, .translation]

    // Each scene finishes its own splash. Only the first starts the scan,
    // and none waits for it. Sync may already have settled some work.
    static let launchTask: Void = DispatchQueue.global(qos: .utility).async {
        let modules = ModuleDatabase.shared.fileURL
        let settings = UserDatabase.shared.getSyncSettings() ?? .default
        // The app has already started loading its inventory. Observe that
        // snapshot without asking the diagnostic to open the library.
        Task {
            await PhoneLibrary.launchTask.value
            DispatchQueue.global(qos: .utility).async {
                if let run = atLaunch(modules: modules, settings: settings) {
                    Task.detached(priority: .utility) { await run.run() }
                }
            }
        }
    }

    static func capacity(at url: URL) -> Int64? {
        // A URL can keep its first answer. The callers hold theirs until the app closes.
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    struct LogLine: Equatable {
        let publicText: String
        var moduleID: String?
        var path: String?

        private static let logger = Logger()

        func write(level: OSLogType = .default) {
            if let moduleID, let path {
                Self.logger.log(level: level, "\(publicText, privacy: .public) id=\(moduleID, privacy: .private) path=\(path, privacy: .private)")
            } else if let moduleID {
                Self.logger.log(level: level, "\(publicText, privacy: .public) id=\(moduleID, privacy: .private)")
            } else {
                Self.logger.log(level: level, "\(publicText, privacy: .public)")
            }
        }
    }

    @discardableResult
    static func atLaunch(
        modules: URL, settings: SyncSettings, availableBytes: (URL) -> Int64? = capacity(at:),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stdout: (String) -> Void = { print($0) },
        log: (LogLine) -> Void = { $0.write() }
    ) -> PersonalConversionDryRun? {
        let start = DispatchTime.now().uptimeNanoseconds
        var milliseconds: UInt64 { (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        let source = librarySource(for: settings)
        let backend = source == nil ? SyncBackend.none : settings.backend
        var remaining = kinds + PersonalConversionPreflight.kinds
        var claimed: Set<ModuleType> = []

        func logKinds(_ kinds: [ModuleType], unclaimed: (ModuleType, UInt64) -> Void) {
            let elapsed = milliseconds
            for kind in kinds {
                guard claimed.contains(kind) else {
                    unclaimed(kind, elapsed)
                    continue
                }
                let line = "LIBRARY PREFLIGHT \(kind.rawValue) claimed source=\(backend.rawValue) ms=\(elapsed)"
                stdout(line)
                log(LogLine(publicText: line))
            }
        }

        do {
            let database = try ModuleDatabase(readOnlyAt: modules)
            claimed = Set(remaining.filter(database.isClaimed))
            let inputs = try Inputs(database, source: source)
            let reports = try read(database, inputs: inputs, availableBytes: availableBytes(modules), excluding: claimed)
            logKinds(kinds) { kind, elapsed in
                reports.first { $0.kind == kind }?.log(backend: backend, milliseconds: elapsed, stdout: stdout, to: log)
            }
            remaining = PersonalConversionPreflight.kinds
            let personal = try PersonalConversionPreflight.read(database, inputs: inputs, excluding: claimed)
            logKinds(remaining) { kind, elapsed in
                personal.first { $0.kind == kind }?.log(backend: backend, milliseconds: elapsed, stdout: stdout, to: log)
            }
            // XCTest's host shares the app's stores and scratch directory.
            // Only explicit fixture runs should rehearse a conversion there.
            guard environment["XCTestConfigurationFilePath"] == nil else { return nil }
            return PersonalConversionDryRun(database: database, reports: personal)
        } catch {
            // The error and the record source can both contain the endpoint.
            let failure = field(String(describing: type(of: error)))
            logKinds(remaining) { kind, elapsed in
                let line = "LIBRARY PREFLIGHT \(kind.rawValue) readFailed=\(failure) source=\(backend.rawValue) ms=\(elapsed)"
                log(LogLine(publicText: line))
            }
            return nil
        }
    }

    static func librarySource(for settings: SyncSettings) -> String? {
        switch settings.backend {
        case .none: return nil
        case .icloudDrive: return ICloudLibraryStorage.librarySource
        case .webdav:
            guard let address = settings.webdavURL, let url = URL(string: address) else { return nil }
            return WebDAVModuleStorage.sourceIdentifier(baseURL: url, username: settings.webdavUsername)
        }
    }

    // A pass remembers the bundle revision across launches, not the manifest
    // or listing. Only a pass with both can clear an unrecorded remote path.
    struct Server {
        let manifest: LampSyncLibraryManifest
        let listedPaths: Set<LampExactID>
    }

    enum Blocker: String {
        case backendTransition, pendingPublication, pendingManifestChange, hasStoredWork
        case recordedButUnknown, memberWithoutACopy
        case missingAgeGroups, duplicateQuestions
        case missingDuration, missingReadingsJSON, notRebuildable, editableBook, bundledRow
        case idCollision, invalidID, pathMismatch, pendingRevision, tombstoned, listedWithoutRecord, missingOnServer, lowSpace

        var settlesByPass: Bool {
            switch self {
            case .pendingPublication, .pendingManifestChange, .hasStoredWork, .pendingRevision: true
            default: false
            }
        }
    }

    // Bound the encoded field without splitting a scalar or a percent escape.
    private static let fieldCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/"
    )

    static func field(_ value: String) -> String {
        var prefix = ""
        var remaining = 192
        for scalar in value.unicodeScalars {
            remaining -= fieldCharacters.contains(scalar) ? 1 : 3 * scalar.utf8.count
            if remaining < 0 {
                prefix += "..."
                break
            }
            prefix.unicodeScalars.append(scalar)
        }
        return prefix.addingPercentEncoding(withAllowedCharacters: fieldCharacters) ?? "unknown"
    }

    struct ModuleCheck {
        let id: String
        var path: String?
        var blockers: [Blocker] = []
        var missingColumn: String?
        var collisions: [String] = []
        var unexpectedPath: String?
        var leaveOut: Bool { blockers.contains(.bundledRow) }
        var needsRawCopy: Bool {
            blockers.contains {
                switch $0 {
                case .invalidID, .pathMismatch, .editableBook, .idCollision, .missingAgeGroups, .duplicateQuestions,
                     .missingDuration, .missingReadingsJSON, .notRebuildable: true
                default: false
                }
            }
        }
        var editableBook: Bool { blockers.contains(.editableBook) }
        var notSynced = false
        var noRecord = false
        var needsPass = false

        var flags: [String] {
            var flags = blockers.map(\.rawValue)
            if let missingColumn { flags.append("column=\(missingColumn)") }
            if !collisions.isEmpty { flags.append("with=" + collisions.map(field).joined(separator: ",")) }
            if notSynced { flags.append("notSynced") }
            if noRecord { flags.append("noRecord") }
            return flags
        }
    }

    struct Report {
        let kind: ModuleType
        let availableBytes: Int64?
        var common: [Blocker]
        var modules: [ModuleCheck] = []
        var owners: [Row] = []
        var estimatedBytes: Int64 = 0
        var largestBytes: Int64 = 0

        var count: Int { modules.count }
        var neededBytes: Int64 { count == 0 ? 0 : estimatedBytes + 3 * largestBytes + (64 << 20) }
        var blockers: [Blocker] { common + modules.flatMap(\.blockers) }
        var unrecorded: [String] { modules.filter(\.noRecord).map(\.id) }
        var needsPass: [String] { modules.filter(\.needsPass).map(\.id) }
        var editableBooks: [String] { modules.filter(\.editableBook).map(\.id) }
        var notSynced: [String] { modules.filter(\.notSynced).map(\.id) }

        // Complete the local checks with this pass's evidence, without
        // repeating the registry scan and size estimates.
        mutating func checkServer(_ server: Server) {
            for index in modules.indices {
                guard let path = modules[index].path else { continue }
                let listed = server.listedPaths.contains(LampExactID(path))
                if modules[index].noRecord {
                    modules[index].needsPass = false
                    let member = server.manifest.entry(at: path)?.isMember
                    if member == false {
                        modules[index].blockers.append(.tombstoned)
                    } else if member == true || listed {
                        modules[index].blockers.append(.listedWithoutRecord)
                    }
                } else if !listed {
                    modules[index].blockers.append(.missingOnServer)
                }
            }
        }

        func log(backend: SyncBackend, milliseconds: UInt64, stdout: (String) -> Void, to emit: (LogLine) -> Void) {
            let prefix = "LIBRARY PREFLIGHT \(kind.rawValue)"
            let available = availableBytes.map(String.init) ?? "unknown"
            let reasons = Set(blockers)
            func names(_ values: Set<Blocker>) -> String {
                values.isEmpty ? "none" : values.map(\.rawValue).sorted().joined(separator: ",")
            }
            let waiting = needsPass.count
            let settling: Set<Blocker> = backend.usesRemoteStorage ? reasons.filter(\.settlesByPass) : []
            var line = "\(prefix) count=\(count) neededBytes=\(neededBytes) availableBytes=\(available)"
            line += " blockers=\(names(reasons)) source=\(backend.rawValue) ms=\(milliseconds)"
            if kind == .quiz {
                for blocker in [Blocker.missingAgeGroups, .duplicateQuestions] {
                    let count = modules.filter { $0.blockers.contains(blocker) }.count
                    line += " \(blocker.rawValue)=\(count)"
                }
            }
            line += " settlesByPass=\(names(settling))"
            line += " noRecord=\(unrecorded.count) needsPass=\(waiting) editableBooks=\(editableBooks.count)"
            line += " notSynced=\(notSynced.count)"
            // At launch every unrecorded file at an endpoint needs the same
            // check. List those IDs just once, with their other flags below.
            if waiting > 0 { line += " needsPassMeaning=unknownUntilPass" }
            // devicectl captures stdout. Keep module details in Logger only.
            stdout(line)
            emit(LogLine(publicText: line))
            for module in modules {
                let flags = module.flags
                guard !flags.isEmpty else { continue }
                emit(LogLine(publicText: "\(prefix) module " + flags.joined(separator: " "),
                             moduleID: field(module.id), path: module.unexpectedPath.map(field)))
            }
        }
    }

    static func blockers(in db: Database, source: String?, documents: URL) throws -> [Blocker] {
        var common: [Blocker] = []
        // A committed wipe has no journal, and the folders it has yet to
        // remove are beside the ones in use. Before the last claim, those
        // are in Documents. Moved on, recovery would no longer find them.
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_backend_transition)") == true
            || UserDatabase.hasPendingBackendTransition(in: documents)
            || PhoneRoots(documents: documents, library: nil).holdsDiscarded {
            common.append(.backendTransition)
        }
        // Publications have no source column. The pass carries them to
        // the active endpoint. Manifest changes belong to just one.
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_pending_module_publications)") == true {
            common.append(.pendingPublication)
        }
        if let source, try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM sync_pending_manifest_changes WHERE source = ?)
            """, arguments: [source]) == true {
            common.append(.pendingManifestChange)
        }
        return common
    }

    nonisolated private static func installedReadOnlyModules(
        in database: ModuleDatabase, claims: Set<ModuleType>
    ) throws -> [(ModuleType, String, String)] {
        typealias Installed = (ModuleType, String, String)
        let translations: [Installed] = claims.contains(.translation) ? [] : try database
            .getAllTranslations(bundledOnly: false).compactMap { translation -> Installed? in
                guard let filePath = translation.filePath, !filePath.isEmpty else { return nil }
                return (.translation, translation.id, filePath)
            }
        let plans: [Installed] = claims.contains(.plan) ? [] : try database.plans.installedPlanFiles(claims: claims).map {
            (ModuleType.plan, $0.id, $0.filePath)
        }
        // Quizzes use the filename derived from their ID.
        // Inventory needs only IDs. Decoding QuizModule here would fail
        // before preflight could report a legacy NULL age_groups_json.
        let quizzes: [Installed] = claims.contains(.quiz) ? [] : try database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM quiz_modules ORDER BY name")
        }.map { (ModuleType.quiz, $0, "\($0).lamp") }
        // Include editable books so the scan can flag them.
        // Inventory needs no display metadata. A weak legacy column
        // (e.g. a NULL dictionary name) belongs to the preflight report.
        let others = try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, type, file_path FROM modules
                WHERE (is_editable = 0 OR type = 'book') AND file_path != '' AND type != 'translation'
                """).compactMap { row -> Installed? in
                    guard let type = ModuleType(rawValue: row["type"]), !claims.contains(type) else { return nil }
                    return (type, row["id"], row["file_path"])
                }
        }
        return translations + plans + quizzes + others
    }

    struct Inputs {
        let source: String?
        let records: LampSyncFileRecords?
        let common: [Blocker]

        let forConversion: Bool

        init(_ database: ModuleDatabase, source: String?, forConversion: Bool = false) throws {
            self.forConversion = forConversion
            self.source = source
            records = try source.map { try database.libraryRecords(source: $0) }
            var reasons = try database.read { try blockers(in: $0, source: source, documents: database.documentsURL) }
            if forConversion { reasons.removeAll(where: \.settlesByPass) }
            else if let source, LibrarySyncPass.hasStoredWork(librarySource: source, database: database, records: records) {
                reasons.append(.hasStoredWork)
            }
            common = reasons
        }
    }

    static func read(
        _ database: ModuleDatabase, kind requested: ModuleType? = nil, source: String?, availableBytes: Int64?, forConversion: Bool = false
    ) throws -> [Report] {
        try read(database, kind: requested, inputs: Inputs(database, source: source, forConversion: forConversion), availableBytes: availableBytes)
    }

    private static func read(
        _ database: ModuleDatabase, kind requested: ModuleType? = nil, inputs: Inputs, availableBytes: Int64?,
        excluding claimed: Set<ModuleType> = []
    ) throws -> [Report] {
        let selected = kinds.filter { !claimed.contains($0) && (requested == nil || $0 == requested) }
        var installed: [ModuleType: [LampExactID: String]] = [:]
        if !inputs.forConversion {
            for (kind, id, file) in try installedReadOnlyModules(in: database, claims: claimed) where selected.contains(kind) {
                installed[kind, default: [:]][LampExactID(id)] = file
            }
        }
        return try database.read { db in
            let rows = try ConversionInventory.registryOwners(in: db)
            let owners = Dictionary(grouping: rows, by: { LampExactID($0["id"]) })
            return try selected.map { kind in
                var report = Report(kind: kind, availableBytes: availableBytes, common: inputs.common)
                if inputs.forConversion { report.owners = rows }
                for row in rows where (row["type"] as String) == kind.rawValue {
                    let id: String = row["id"]
                    let key = LampExactID(id)
                    var module = ModuleCheck(id: id)
                    // The phone cannot manage an editable book in the library.
                    if kind == .book {
                        if (row["editable"] as Int? ?? 0) != 0 { module.blockers.append(.editableBook) }
                        if let column = try ModuleRebuild.missingBookColumn(id, in: db, schema: "main") {
                            module.missingColumn = column
                            module.blockers.append(.notRebuildable)
                        }
                    }
                    for owner in owners[key] ?? [] where !inputs.forConversion || !(owner["bundled"] as Bool) {
                        let other: String = owner["type"]
                        if other != kind.rawValue, !inputs.forConversion || ConversionInventory.precedes(other, kind) {
                            module.collisions.append(other)
                        }
                    }
                    if !module.collisions.isEmpty { module.blockers.append(.idCollision) }
                    if !LampModuleIdentifier.isValid(id) { module.blockers.append(.invalidID) }
                    if kind == .quiz {
                        if try ModuleRebuild.missingAgeGroups(id, in: db, schema: "main") {
                            module.blockers.append(.missingAgeGroups)
                        }
                        if try ModuleRebuild.duplicateQuestions(id, in: db, schema: "main") {
                            module.blockers.append(.duplicateQuestions)
                        }
                    }
                    if kind == .plan, let column = try ModuleRebuild.missingPlanColumn(id, in: db, schema: "main") {
                        module.blockers.append(column == "duration" ? .missingDuration : .missingReadingsJSON)
                    }
                    if kind == .dictionary, let column = try ModuleRebuild.missingDictionaryColumn(id, in: db, schema: "main") {
                        module.missingColumn = column
                        module.blockers.append(.notRebuildable)
                    }
                    let bytes = inputs.forConversion && (row["bundled"] as Bool) ? 0 : try estimate(db, kind: kind, id: id)
                    report.estimatedBytes += bytes
                    report.largestBytes = max(report.largestBytes, bytes)
                    var file = installed[kind]?[key]
                    if inputs.forConversion {
                        file = row["file_path"]
                        if file == "" { file = nil }
                        if kind == .quiz { file = "\(id).lamp" }
                    }
                    module.notSynced = file == nil
                    checkPath(kind, file: file, source: inputs.source, records: inputs.records, forConversion: inputs.forConversion, module: &module)
                    if kind == .translation {
                        // The pass skips bundled rows. A claim would expose
                        // them as user files, even on the fetch path.
                        if row["bundled"] as Bool {
                            module.blockers.append(.bundledRow)
                        } else if inputs.source == nil || module.noRecord,
                                  try ModuleRebuild.missingTranslationBook(id, in: db, schema: "main") {
                            module.missingColumn = "translation_books"
                            module.blockers.append(.notRebuildable)
                        }
                    }
                    if kind == .commentary, let column = try ModuleRebuild.missingCommentaryColumn(
                        id, in: db, schema: "main", rebuilding: inputs.source == nil || module.noRecord
                    ) {
                        module.missingColumn = column
                        module.blockers.append(.notRebuildable)
                    }
                    report.modules.append(module)
                }
                if let availableBytes, availableBytes < report.neededBytes,
                   !inputs.forConversion || report.modules.contains(where: { !$0.leaveOut }) {
                    report.common.append(.lowSpace)
                }
                return report
            }
        }
    }

    private static func checkPath(
        _ type: ModuleType, file: String?, source: String?, records: LampSyncFileRecords?,
        forConversion: Bool, module: inout ModuleCheck
    ) {
        let kind = LampSyncContentKind(type)
        let expected = try? LampSyncFolderLayout.modulePath(kind: kind, moduleID: module.id)
        // A skipped row becomes a file at the canonical path after a claim.
        guard let recorded = file.map({ "\(kind.folder)/\($0)" }) ?? expected else {
            if forConversion, !module.blockers.contains(.invalidID) { module.blockers.append(.invalidID) }
            return
        }
        module.path = recorded
        if !LampExactID.same(recorded, expected) {
            module.blockers.append(.pathMismatch)
            module.unexpectedPath = recorded
        }
        // The pass uses the stored filename even when it differs from
        // core's. A mismatch can have a pending write of its own.
        guard let source else { return }
        if let record = records?.record(recorded, in: source), !forConversion || record.effectiveRevision != nil {
            if !forConversion, record.pendingRevision != nil { module.blockers.append(.pendingRevision) }
        } else {
            module.noRecord = true
            module.needsPass = true
        }
    }

    /// Estimate from the main payloads. Count on the owner indexes, sample
    /// at most 64 rows per table, and ask SQLite for byte lengths without
    /// pulling the text or overflow pages into memory. Allow 64 KiB for the
    /// schema, 128 bytes per row for keys and small fields, and another copy
    /// of the payload for search indexes, page slack and the packed file.
    private static func estimate(_ db: Database, kind: ModuleType, id: String) throws -> Int64 {
        func size(_ table: String, _ owner: String, _ columns: [String]) throws -> Int64 {
            let rows = "FROM \(table) WHERE \(owner) = ?"
            let count = try Int64.fetchOne(db, sql: "SELECT COUNT(*) \(rows)", arguments: [id]) ?? 0
            guard count > 0 else { return 0 }
            let bytes = columns.map { "COALESCE(octet_length(\($0)), 0)" }.joined(separator: " + ")
            let sample = try Int64.fetchOne(db, sql: """
                SELECT SUM(bytes) FROM (SELECT \(bytes) AS bytes \(rows) LIMIT 64)
                """, arguments: [id]) ?? 0
            return count * (128 + 2 * (sample / min(count, 64)))
        }

        let base: Int64 = 64 << 10
        switch kind {
        case .quiz:
            return try base + size("quiz_questions", "quiz_module_id", ["question_json", "answer_json"])
        case .plan:
            return try base + size("plan_days", "plan_id", ["readings_json"])
        case .dictionary:
            return try base + size("dictionary_entries", "module_id", ["lemma", "senses_json", "metadata_json"])
                + size("dictionary_articles", "module_id", ["blocks_json", "search_text"])
        case .book:
            return try base + size("book_sections", "module_id", ["content_json", "search_text"])
        case .commentary:
            return try base + size("commentary_books", "module_id", ["media_json", "front_matter_json"])
                + size("commentary_units", "module_id", [
                "introduction_json", "translation_json", "commentary_json", "footnotes_json", "search_text", "blocks_json", "footnotes_text"
            ]) + size("commentary_front_matter", "module_id", ["blocks_json", "search_text"])
        case .translation:
            return try base + size("translation_verses", "translation_id", [
                "text", "annotations_json", "footnotes_json", "footnote_refs_json", "poetry_json"
            ]) + size("translation_headings", "translation_id", ["text"])
        case .notes, .devotional, .highlights:
            preconditionFailure("Not a read-only kind")
        }
    }
}

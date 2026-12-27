//  PersonalConversionPreflight.swift
//  Lamp Bible

import Foundation
import GRDB
import LampCore
import LampModuleKit

/// A snapshot of the old store before moving personal content. The installed
/// list is the one already in memory. Never trigger a load from diagnostics.
enum PersonalConversionPreflight {
    static let kinds: [ModuleType] = [.highlights, .notes, .devotional]
    typealias Launch = LibraryConversionPreflight

    /// What a registry row is: the person's own or an installed module. An
    /// installed one can have the ID of the writings.
    static func role(of kind: ModuleType, id: String, editable: Bool) -> Role {
        if kind == .notes, id == LampSyncLocalDeletion.notesCollectionID { return .collection }
        guard editable else { return .readOnly }
        let isWritings = kind == .devotional
            && [WritingCollection.id, LampSyncFolderLayout.FormatThree.writingCollectionID].contains(id)
        return kind == .highlights || isWritings ? .collection : .editable
    }

    static func ledgerKinds(_ kind: ModuleType) -> [LampPersonalItemKind] {
        kind == .highlights ? [.highlightSet, .highlight, .highlightTheme] : [kind == .notes ? .note : .devotional]
    }

    enum Role { case collection, editable, readOnly }

    enum Check: String {
        case invalidID, invalidPath, idCollision, foldedID, pendingRevision, noRecord
        case pathMismatch, deletedNotes, invalidMedia, readOnlyMissingPictures
        case sets, highlights, themes, orphanSets, noSet, multipleSets
        case duplicateVerses, differingPairs, invalidReferences, renamedNotes, renamedLedger, flattenedFootnotes
        case oldCollection, relatedIDs, differentSeriesID, subscriptions, readOnlyRows
        case changeTags, missingPictures, unreferencedFiles, conflicts, orphanConflicts
        case readOnlyNoServerCopy, readOnlyRowsDiffer

        static func fields(_ kind: ModuleType) -> [Check] {
            var fields: [Check] = [.invalidID, .invalidPath, .idCollision, .foldedID, .pendingRevision, .noRecord]
            if kind == .highlights {
                return fields + [.sets, .highlights, .themes, .orphanSets, .noSet, .multipleSets]
            }
            fields.append(.pathMismatch)
            fields += kind == .notes
                ? [.duplicateVerses, .differingPairs, .invalidReferences, .renamedNotes, .renamedLedger, .deletedNotes, .flattenedFootnotes]
                : [.oldCollection, .relatedIDs, .differentSeriesID, .subscriptions, .readOnlyRows]
            fields += [.changeTags, .invalidMedia, .missingPictures]
            if kind == .devotional { fields.append(.readOnlyMissingPictures) }
            fields += [.readOnlyNoServerCopy, .readOnlyRowsDiffer]
            return fields + [.unreferencedFiles, .conflicts, .orphanConflicts]
        }

        func blocks(_ kind: ModuleType, role: Role?) -> Bool {
            switch self {
            case .invalidID, .idCollision, .foldedID: kind != .highlights
            case .invalidPath, .pathMismatch, .pendingRevision, .orphanSets, .readOnlyNoServerCopy, .readOnlyRowsDiffer,
                 .noSet, .multipleSets, .differingPairs, .invalidReferences, .oldCollection, .orphanConflicts:
                true
            case .invalidMedia: kind == .devotional && role != nil
            case .readOnlyMissingPictures: kind == .devotional && role == .readOnly
            case .missingPictures: kind == .devotional && (role == .collection || role == .editable)
            case .conflicts: role == .readOnly
            default: false
            }
        }
    }

    struct Module: Equatable {
        let id: String
        // A conflict or set can survive its owner. Include its flags without
        // counting a nonexistent module in any of the three roles.
        let role: Role?
        var items = 0
        var counts: [Check: Int] = [:]
        var path: String?
        var rejected = Set<LampExactID>()
        var conflictsAside = Set<LampExactID>()
        var orphans = Set<LampExactID>()

        func needsCopy(_ kind: ModuleType) -> Bool {
            counts.keys.contains { check in
                switch check {
                case .differingPairs, .oldCollection, .pendingRevision, .orphanConflicts, .readOnlyNoServerCopy: false
                case .invalidReferences, .missingPictures, .invalidMedia: role == .readOnly
                case .idCollision: true
                default: check.blocks(kind, role: role)
                }
            }
        }

        mutating func add(_ check: Check, _ count: Int = 1) {
            if count > 0 { counts[check, default: 0] += count }
        }
    }

    struct Ledger: Equatable {
        let kind: LampPersonalItemKind
        let rows: Int
        let deletions: Int
    }

    struct Report: Equatable {
        let kind: ModuleType
        var common: [Launch.Blocker] = []
        var installedUnknown = false
        var modules: [Module] = []
        var ledger: [Ledger] = []
        var unreferencedFiles = 0
        // No export covers these paths during a rehearsal.
        var readOnlyWritingPictures = Set<String>()

        func count(_ check: Check) -> Int {
            if check == .unreferencedFiles { return unreferencedFiles }
            return modules.reduce(0) { $0 + ($1.counts[check] ?? 0) }
        }

        // As in the read-only scan, no local record awaits evidence from
        // a pass. It does not by itself establish a blocker.
        var needsPass: Int { count(.noRecord) }

        var blockers: [String] {
            common.map(\.rawValue) + Check.fields(kind).filter { field in
                modules.contains { $0.counts[field] != nil && field.blocks(kind, role: $0.role) }
            }.map(\.rawValue)
        }

        func settlesByPass(_ backend: SyncBackend) -> String {
            guard backend.usesRemoteStorage else { return "none" }
            var names = common.filter(\.settlesByPass).map(\.rawValue)
            for field in [Check.pendingRevision, .noSet] where count(field) > 0 {
                names.append(field.rawValue)
            }
            return names.isEmpty ? "none" : names.sorted().joined(separator: ",")
        }

        func log(backend: SyncBackend, milliseconds: UInt64, stdout: (String) -> Void,
                 to emit: (Launch.LogLine) -> Void) {
            let prefix = "LIBRARY PREFLIGHT \(kind.rawValue)"
            let roles = modules.compactMap(\.role)
            var line = "\(prefix) count=\(roles.count) collections=\(roles.filter { $0 == .collection }.count)"
            line += " editable=\(roles.filter { $0 == .editable }.count) readOnly=\(roles.filter { $0 == .readOnly }.count)"
            line += " items=\(modules.reduce(0) { $0 + $1.items }) blockers=\(blockers.count)"
            line += " installedUnknown=\(installedUnknown ? 1 : 0)"
            for reason in [Launch.Blocker.backendTransition, .pendingPublication, .pendingManifestChange, .hasStoredWork] {
                line += " \(reason.rawValue)=\(common.contains(reason) ? 1 : 0)"
            }
            let fields = Check.fields(kind)
            for field in fields { line += " \(field.rawValue)=\(count(field))" }
            line += " settlesByPass=\(settlesByPass(backend)) needsPass=\(needsPass)"
            for entry in ledger {
                line += " \(entry.kind.rawValue)Ledger=\(entry.rows) \(entry.kind.rawValue)Deletions=\(entry.deletions)"
            }
            line += " source=\(backend.rawValue) ms=\(milliseconds)"
            stdout(line)
            emit(.init(publicText: line))
            for module in modules {
                let flags = fields.filter { module.counts[$0] != nil && ![.sets, .highlights, .themes].contains($0) }
                guard !flags.isEmpty else { continue }
                let detail = flags.map { "\($0.rawValue)=\(module.counts[$0] ?? 0)" }.joined(separator: " ")
                emit(.init(publicText: "\(prefix) module items=\(module.items) \(detail)", moduleID: Launch.field(module.id)))
            }
        }
    }

    static func read(_ database: ModuleDatabase, source: String?) throws -> [Report] {
        try read(database, inputs: Launch.Inputs(database, source: source))
    }

    static func read(
        _ database: ModuleDatabase, inputs: Launch.Inputs, kind requested: ModuleType? = nil,
        excluding claimed: Set<ModuleType> = []
    ) throws -> [Report] {
        let selected = kinds.filter { !claimed.contains($0) && (requested == nil || requested == $0) }
        let installed = database.phone.installedModuleFiles
        return try database.read { db in
            let rows = try ConversionInventory.registryOwners(in: db)
            var owners: [LampExactID: Set<String>] = [:]
            var folded: [String: Set<LampExactID>] = [:]
            func register(_ id: String, _ type: String) {
                let key = LampExactID(id)
                owners[key, default: []].insert(type)
                folded[LampBookMediaFiles.fileSystemKey(id), default: []].insert(key)
            }
            for row in rows where !inputs.forConversion || !(row["bundled"] as Bool) {
                register(row["id"], row["type"])
            }
            for file in installed ?? [] { register(file.module.id, file.module.kind.rawValue) }

            return try selected.map { kind in
                var report = Report(kind: kind, common: inputs.common, installedUnknown: installed == nil)
                var pictures = Pictures(database: database, forConversion: inputs.forConversion)
                var seen = Set<LampExactID>()
                for row in rows where (row["type"] as String) == kind.rawValue {
                    let id: String = row["id"]
                    let key = LampExactID(id)
                    seen.insert(key)
                    let editable = (row["editable"] as Int? ?? 0) != 0
                    let old = kind == .devotional && editable
                        && id == LampSyncFolderLayout.FormatThree.writingCollectionID
                    var module = Module(id: id, role: role(of: kind, id: id, editable: editable))
                    if old { module.add(.oldCollection) }
                    let cannotCreate = inputs.forConversion && module.role == .editable && (
                        !LampLibrary.fitsModuleCreationLength(id) || LampLibrary.isReservedForModuleCreation(id)
                    )
                    if !LampModuleIdentifier.isValid(id) || cannotCreate { module.add(.invalidID) }
                    if owners[key, default: []].count > 1,
                       !inputs.forConversion || owners[key, default: []].contains(where: { ConversionInventory.precedes($0, kind) }) {
                        module.add(.idCollision)
                    }
                    if folded[LampBookMediaFiles.fileSystemKey(id), default: []].count > 1 { module.add(.foldedID) }
                    let content = LampSyncContentKind(kind)
                    let expected = try? LampSyncFolderLayout.modulePath(kind: content, moduleID: id)
                    if expected == nil || id.isEmpty || id.utf8.contains(0) { module.add(.invalidPath) }
                    let file: String = row["file_path"] ?? ""
                    let path = editable || file.isEmpty ? expected : "\(content.folder)/\(file)"
                    module.path = path
                    if kind != .highlights, !editable, let path, !LampExactID.same(path, expected) {
                        module.add(.pathMismatch)
                    }
                    let record = inputs.source.flatMap { source in
                        path.flatMap { inputs.records?.record($0, in: source) }
                    }
                    if !inputs.forConversion, record?.pendingRevision != nil { module.add(.pendingRevision) }
                    if inputs.source != nil, path != nil, record == nil { module.add(.noRecord) }
                    if kind != .highlights, module.role == .readOnly, record?.effectiveRevision == nil {
                        module.add(.readOnlyNoServerCopy)
                    }
                    if kind == .highlights {
                        try highlights(db, &module)
                    } else {
                        if kind == .notes {
                            try notes(db, &module, &pictures)
                        } else {
                            try writings(db, &module, &pictures)
                        }
                        try conflicts(db, kind, &module)
                    }
                    report.modules.append(module)
                }
                let orphanIDs = try (kind == .highlights
                    ? Data.fetchAll(db, sql: "SELECT DISTINCT CAST(module_id AS BLOB) FROM highlight_sets ORDER BY module_id")
                    : Data.fetchAll(db, sql: """
                        SELECT DISTINCT CAST(module_id AS BLOB) FROM sync_pending_module_conflicts WHERE type = ? ORDER BY module_id
                        """, arguments: [kind.rawValue])).map { String(decoding: $0, as: UTF8.self) }
                for id in orphanIDs where !seen.contains(LampExactID(id)) {
                    var module = Module(id: id, role: nil)
                    if kind == .highlights {
                        try highlights(db, &module)
                    } else {
                        try conflicts(db, kind, &module)
                    }
                    report.modules.append(module)
                }
                if kind != .highlights { report.unreferencedFiles = pictures.unreferenced(kind) }
                report.readOnlyWritingPictures = pictures.readOnlyWriting
                for item in ledgerKinds(kind) {
                    let row = try Row.fetchOne(db, sql: """
                        SELECT COUNT(*) AS total, COUNT(deleted_at) AS deletions FROM personal_sync_ledger WHERE kind = ?
                        """, arguments: [item.rawValue])
                    report.ledger.append(Ledger(kind: item, rows: row?["total"] ?? 0, deletions: row?["deletions"] ?? 0))
                }
                return report
            }
        }
    }

    private static func highlights(_ db: Database, _ module: inout Module) throws {
        let sets = try Row.fetchAll(db, sql: """
            SELECT (SELECT COUNT(*) FROM highlights WHERE set_id = s.id) AS marks,
                   (SELECT COUNT(*) FROM highlight_themes WHERE set_id = s.id) AS themes
            FROM highlight_sets s WHERE module_id = CAST(? AS TEXT)
            """, arguments: [Data(module.id.utf8)])
        module.add(.sets, sets.count)
        if module.role == nil { module.add(.orphanSets, sets.count) }
        else if sets.isEmpty { module.add(.noSet) }
        else if sets.count > 1 { module.add(.multipleSets) }
        for set in sets {
            module.add(.highlights, set["marks"])
            module.add(.themes, set["themes"])
            module.items += set["marks"] as Int
        }
    }

    // Compare the stored rows before the phone writer can normalize lists or
    // rebuild references. Import recomputes search_text from content and footnotes.
    static func matchesReadOnlyRows(
        _ database: ModuleDatabase, kind: ModuleType, id: String, server: Database
    ) throws -> Bool {
        let table = kind == .notes ? "note_entries" : "devotional_entries"
        return try database.read { db in
            let local = try Row.fetchCursor(db, sql: """
                SELECT * FROM \(table) WHERE module_id = ? ORDER BY id COLLATE BINARY
                """, arguments: [id])
            let remote = try Row.fetchCursor(server, sql: "SELECT * FROM \(table) ORDER BY id COLLATE BINARY")
            while let row = try local.next() {
                try Task.checkCancellation()
                guard let copy = try remote.next() else { return false }
                for name in row.columnNames where name != "search_text" {
                    let left: DatabaseValue = row[name]
                    let right: DatabaseValue = copy.hasColumn(name) ? copy[name] : .null
                    if case .string(let a) = left.storage, case .string(let b) = right.storage {
                        guard LampExactID.same(a, b) else { return false }
                    } else if left != right { return false }
                }
            }
            return try remote.next() == nil
        }
    }

    private static func notes(_ db: Database, _ module: inout Module, _ pictures: inout Pictures) throws {
        // For each verse subtract identical pairs from all pairs. SQLite
        // groups by bytes, including canonically equivalent spellings.
        let duplicates = try Row.fetchCursor(db, sql: """
            SELECT SUM(n) * (SUM(n) - 1) / 2 - SUM(n * (n - 1) / 2) AS differing FROM (
                SELECT verse_id, COUNT(*) AS n FROM note_entries WHERE module_id = ?
                GROUP BY verse_id, content, title, verse_refs_json, footnotes_json, media_json
            ) GROUP BY verse_id HAVING SUM(n) > 1
            """, arguments: [module.id])
        while let row = try duplicates.next() {
            module.add(.duplicateVerses)
            module.add(.differingPairs, row["differing"])
        }
        let entries = try Row.fetchCursor(db, sql: """
            SELECT CAST(n.id AS BLOB) AS id, verse_id, media_json, record_change_tag, n.last_modified, l.item_key, l.present_since, l.deleted_at,
                   (SELECT COUNT(*) FROM json_each(CASE WHEN json_valid(footnotes_json) THEN footnotes_json END)
                    WHERE CASE WHEN type = 'object' THEN json_type(value, '$.content') END IN ('object', 'array')) AS rich
            FROM note_entries n LEFT JOIN personal_sync_ledger l ON l.kind = 'note' AND l.item_key = n.id
            WHERE module_id = ?
            """, arguments: [module.id])
        while let row = try entries.next() {
            module.items += 1
            let verse: Int = row["verse_id"]
            let ref = LampBibleReferenceFormatter.components(of: verse)
            if !(1...66).contains(ref.book) || ref.chapter < 1 {
                module.add(.invalidReferences)
                module.rejected.insert(row.exactID("id"))
                module.conflictsAside.insert(LampExactID(String(verse)))
            }
            let canonical = NoteEntry.panelID(moduleId: module.id, verseId: verse)
            let entry: LampPersonalDeletionLedger.Entry?
            if row.exactID("id") != LampExactID(canonical) {
                module.add(.renamedNotes)
                if (row["item_key"] as String?) != nil { module.add(.renamedLedger) }
                entry = try LampPersonalLedgerStore.entry(db, .note, canonical)
            } else {
                entry = .init(presentSince: row["present_since"], deletedAt: row["deleted_at"])
            }
            if entry?.isDeleted(itemModified: row["last_modified"]) == true { module.add(.deletedNotes) }
            module.add(.flattenedFootnotes, row["rich"])
            if (row["record_change_tag"] as String?) != nil { module.add(.changeTags) }
            let invalid = module.counts[.invalidMedia]
            try pictures.check(row["media_json"], module: &module) { id, name in
                try NoteMedia.remotePath(filename: name, moduleId: id, verseId: verse)
            }
            if module.counts[.invalidMedia] != invalid {
                module.rejected.insert(row.exactID("id"))
                module.conflictsAside.insert(LampExactID(String(verse)))
            }
        }
    }

    private static func writings(_ db: Database, _ module: inout Module, _ pictures: inout Pictures) throws {
        let entries = try Row.fetchCursor(db, sql: """
            SELECT CAST(id AS BLOB) AS id, media_json, content_json, related_ids != '' AS related,
                   series_id IS NOT NULL AND series_id IS NOT series_name AS different,
                   subscription_id, is_read_only, record_change_tag FROM devotional_entries WHERE module_id = ?
            """, arguments: [module.id])
        while let row = try entries.next() {
            module.items += 1
            let writing = row.exactID("id").string
            if (row["related"] as Bool?) == true { module.add(.relatedIDs) }
            if row["different"] == true { module.add(.differentSeriesID) }
            if (row["subscription_id"] as String?) != nil { module.add(.subscriptions) }
            if (row["is_read_only"] as Int?) == 1 { module.add(.readOnlyRows) }
            if (row["record_change_tag"] as String?) != nil { module.add(.changeTags) }
            let missing: Check = module.role == .readOnly ? .readOnlyMissingPictures : .missingPictures
            let invalid = module.counts[.invalidMedia]
            let before = module.counts[missing]
            try pictures.check(row["media_json"], module: &module, missing: missing,
                           content: pictures.forConversion || module.role == .readOnly ? row["content_json"] : nil, writingID: writing) { id, name in
                try LampPortableDevotionalMedia.iOSRemotePath(moduleID: id, devotionalID: writing, filename: name)
            }
            if module.counts[missing] != before || module.counts[.invalidMedia] != invalid {
                module.rejected.insert(row.exactID("id"))
                module.conflictsAside.insert(row.exactID("id"))
            }
        }
    }

    private static func conflicts(_ db: Database, _ kind: ModuleType, _ module: inout Module) throws {
        // The stored key is a decimal verse for notes and a byte-exact
        // writing ID otherwise. Match within the conflict's own module.
        let held = kind == .notes
            ? """
              SELECT 1 FROM note_entries WHERE module_id = c.module_id
                AND verse_id = CAST(c.entry_key AS INTEGER) AND CAST(verse_id AS TEXT) = c.entry_key
              """
            : "SELECT 1 FROM devotional_entries WHERE module_id = c.module_id AND id = c.entry_key"
        let rows = try Row.fetchCursor(db, sql: """
            SELECT CAST(entry_key AS BLOB) AS entry_key, EXISTS (\(held)) AS held
            FROM sync_pending_module_conflicts c WHERE type = ? AND module_id = CAST(? AS TEXT)
            """, arguments: [kind.rawValue, Data(module.id.utf8)])
        while let row = try rows.next() {
            module.add(.conflicts)
            if !(row["held"] as Bool) {
                module.add(.orphanConflicts)
                module.orphans.insert(row.exactID("entry_key"))
                module.conflictsAside.insert(row.exactID("entry_key"))
            }
        }
    }

    static func linkedPictures(_ content: String, writingID: String) throws -> [String] {
        let markdown = LampPortableDevotionalMedia.plainMarkdown(from: content) ?? content
        return try LampPortableDevotionalMedia.references(in: markdown, devotionalID: writingID).map(\.filename)
    }

    private struct Pictures {
        let database: ModuleDatabase
        let forConversion: Bool
        var referenced = Set<String>()
        var readOnlyWriting = Set<String>()

        mutating func check(_ json: String?, module: inout Module, missing: Check = .missingPictures,
                            content: String? = nil, writingID: String? = nil,
                            path: (String, String) throws -> String) throws {
            var names: [String]
            do {
                names = try LampPortableDevotionalMedia.filenames(in: json)
                if let content, let writingID {
                    names += try PersonalConversionPreflight.linkedPictures(content, writingID: writingID)
                    names = Set(names.map(LampExactID.init)).map(\.string)
                }
            } catch {
                module.add(.invalidMedia)
                return
            }
            for name in names {
                let remotePath: String
                do { remotePath = try path(module.id, name) }
                catch where PersonalConversion.isBadReference(error) {
                    module.add(missing)
                    continue
                }
                let url = database.documentsURL.appendingPathComponent(remotePath)
                if try PathKind(at: url) == .file {
                    referenced.insert(LampBookMediaFiles.fileSystemKey(remotePath))
                    if missing == .readOnlyMissingPictures {
                        readOnlyWriting.insert(LampBookMediaFiles.fileSystemKey(url.standardizedFileURL.path))
                    }
                } else {
                    module.add(missing)
                }
            }
        }

        func unreferenced(_ kind: ModuleType) -> Int {
            let folder = kind == .notes ? LampSyncFolderLayout.noteMediaDirectory : LampSyncFolderLayout.devotionalMediaDirectory
            let files = LibrarySyncPass.mediaFiles(in: database.documentsURL, directory: folder)
            return files.keys.filter { !referenced.contains(LampBookMediaFiles.fileSystemKey($0)) }.count
        }
    }
}

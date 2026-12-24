//
//  WipeLeftovers.swift
//  Lamp Bible
//

import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// The older copies of what a wipe erased: the backups Lamp made in Files as
/// it moved each kind into the library, and on a device with the sync claim
/// the folders the writings' files and the pictures came from. A device
/// opened again since the claim has the old store itself too, until
/// `OldStoreRemoval` takes both.
///
/// They go once everything else has and before the wipe's record does. Until
/// then nothing can be saved and no conversion runs, so all that is here is
/// older than the wipe. What won't go stays: later, the same place can hold a
/// copy of newer notes.
struct WipeLeftovers {
    let database: ModuleDatabase
    let defaults: UserDefaults
    #if DEBUG
    /// For a test to refuse a removal.
    @TaskLocal static var removing: (@Sendable (URL) throws -> Void)?
    #endif

    struct Found: Equatable, Sendable {
        var documents: [URL] = []
        var backups: [URL] = []
        var notMoved: [URL] = []
        /// Whole databases set aside damaged, which hold modules too.
        var databases = 0
        /// Installed modules, which a wipe leaves.
        var modules = 0
        /// Items whose owner can't be told, or that Lamp has no record of
        /// putting there.
        var unplaced = 0
        /// Folders that can't be looked at, so may hold any of these.
        var unlisted = 0

        /// What a wipe removes.
        var going: [URL] { documents + backups + notMoved }
        /// Whether anything that stays can hold some of the person's writing.
        var keepsPersonal: Bool { databases + unplaced + unlisted > 0 }
    }

    /// What stays that the person is told of before a wipe.
    struct Kept: Equatable, Sendable {
        /// Older copies that can hold some of their writing.
        var copies = false
        /// Notes or writing inside modules they installed.
        var installed = false
    }

    // MARK: Finding

    /// What a wipe committing now leaves. An item that can't be read or
    /// placed stays, and is only counted.
    @concurrent func find() async -> Found {
        var found = Found()
        let documents = database.documentsURL
        // Before the sync claim these are the folders in use.
        if database.isSyncClaimed { placeFolders(Self.copies(in: documents), into: &found) }
        func folders(in parent: URL) -> [URL] {
            do {
                if let folders = try Self.folders(in: parent) { return folders }
                found.unplaced += 1
            } catch { found.unlisted += 1 }
            return []
        }
        let parent = database.setAsidePlace
        for folder in folders(in: parent) {
            let name = folder.lastPathComponent
            if PersonalConversionPreflight.kinds.contains(where: { LibraryConversion.isBackup(name, of: $0) }) {
                found.backups.append(folder)
            } else if name.hasPrefix(database.setAsideName) {
                found.databases += 1
            }
        }
        // A copy, or a folder since renamed, is the person's. So is anything
        // here if the list can't be read.
        let listed = (try? LibraryExceptions.load(defaults))?.items ?? []
        for kind in PersonalConversionPreflight.kinds {
            // Each folder here is one kind's.
            for folder in folders(in: parent.appendingPathComponent("\(LibraryConversion.notMovedFolder)/\(kind.rawValue)")) {
                let item = listed.first { $0.kind == kind && $0.folder == folder.lastPathComponent }
                switch item.flatMap({ $0.personal ?? isPersonal(folder, kind: kind) }) {
                case true?: found.notMoved.append(folder)
                case false?: found.modules += 1
                case nil: found.unplaced += 1
                }
            }
        }
        return found
    }

    /// Sorts the old folders with these names. Lamp made none of them after
    /// the claim, and in Files anyone can. An older folder can also be moved
    /// in or renamed to one of the names. Its attributes' date tells of
    /// either: a rename in place leaves every other date alone.
    fileprivate func placeFolders(_ names: [String], into found: inout Found) {
        let claimed = Result { try database.syncClaimDate() }
        for name in names {
            // Taken by a removal cut short, which had judged it already.
            let taken = database.documentsURL.appendingPathComponent(Self.takenPrefix + name)
            if (try? taken.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { found.documents.append(taken) }
            let url = database.documentsURL.appendingPathComponent(name)
            do {
                let values = try url.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey, .attributeModificationDateKey]
                )
                // With the old store gone, so is the date.
                guard let claimed = try claimed.get() else {
                    found.unplaced += 1
                    continue
                }
                if values.isDirectory == true, values.isSymbolicLink != true,
                   let made = values.creationDate, let changed = values.attributeModificationDate,
                   // The claim's time is cut to the millisecond, so one
                   // made in the same millisecond stays.
                   ModuleDatabase.nowMilliseconds(max(made, changed)) < claimed {
                    found.documents.append(url)
                } else { found.unplaced += 1 }
            } catch CocoaError.fileReadNoSuchFile {} catch { found.unlisted += 1 }
        }
    }

    /// Records whose each item is that couldn't be moved, while the old store
    /// can still tell. One nobody can place stays unmarked.
    fileprivate func markOwners(in state: inout LibraryExceptions) throws -> (told: Int, untold: Int) {
        var counts = (told: 0, untold: 0)
        for kind in PersonalConversionPreflight.kinds {
            let parent = database.setAsidePlace.appendingPathComponent("\(LibraryConversion.notMovedFolder)/\(kind.rawValue)")
            for folder in try Self.folders(in: parent) ?? [] {
                for index in state.items.indices
                where state.items[index].kind == kind && state.items[index].folder == folder.lastPathComponent {
                    if state.items[index].personal == nil { state.items[index].personal = isPersonal(folder, kind: kind) }
                    if state.items[index].personal == nil { counts.untold += 1 } else { counts.told += 1 }
                }
            }
        }
        return counts
    }

    fileprivate static let takenPrefix = ".lamp-removing-"

    @concurrent func kept() async -> Kept {
        await Kept(copies: find().keepsPersonal, installed: database.wipeKeepsInstalledEntries())
    }

    fileprivate static func copies(in documents: URL) -> [String] {
        let old = PhoneRoots(documents: documents, library: nil)
        return [
            old.documentStore.rootURL.lastPathComponent, old.reviewStore.directoryURL.lastPathComponent,
            LampSyncFolderLayout.noteMediaDirectory, LampSyncFolderLayout.devotionalMediaDirectory,
            LampSyncFolderLayout.FormatThree.writingMediaDirectory
        ]
    }

    /// Real folders only, since a link there is the person's: nil if the
    /// parent is one. Empty if it isn't there, and throws if it can't be read.
    fileprivate static func folders(in parent: URL) throws -> [URL]? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        do {
            guard try parent.resourceValues(forKeys: keys).isSymbolicLink != true else { return nil }
            return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys)).filter {
                let values = try $0.resourceValues(forKeys: keys)
                return values.isDirectory == true && values.isSymbolicLink != true
            }
        } catch CocoaError.fileReadNoSuchFile { return [] }
    }

    /// Whether an item that couldn't be moved is the person's own rather than
    /// an installed module's, by the rows saved with it. Nil if they don't say.
    private func isPersonal(_ folder: URL, kind: ModuleType) -> Bool? {
        let rows = folder.appendingPathComponent("Rows.sqlite")
        guard FileManager.default.fileExists(atPath: rows.path) else { return nil }
        // A module can't hold highlights.
        if kind == .highlights { return true }
        var config = Configuration()
        config.readonly = true
        let ruled = "SELECT CAST(id AS BLOB) AS id, is_editable FROM modules WHERE type = ?"
        guard let (owners, saved) = try? DatabaseQueue(path: rows.path, configuration: config).read({ db in
            var owners = Set<LampExactID>()
            for table in ["note_entries", "devotional_entries", "sync_pending_module_conflicts"] where try db.tableExists(table) {
                owners.formUnion(try Data.fetchAll(db, sql: "SELECT DISTINCT CAST(module_id AS BLOB) FROM \(table)").map(Self.id))
            }
            return (owners, try db.tableExists("modules") ? Row.fetchAll(db, sql: ruled, arguments: [kind.rawValue]) : [])
        }) else { return nil }
        // An item saved alone has no module beside it. The registry still does.
        let known = saved.isEmpty ? try? database.frozenRead { try Row.fetchAll($0, sql: ruled, arguments: [kind.rawValue]) } : saved
        func isPersonal(_ id: LampExactID, editable: Bool) -> Bool {
            PersonalConversionPreflight.role(of: kind, id: id.string, editable: editable) != .readOnly
        }
        var personal: [LampExactID: Bool] = [:]
        for row in known ?? [] {
            let id = Self.id(row["id"])
            personal[id] = isPersonal(id, editable: (row["is_editable"] as Int? ?? 0) != 0)
        }
        let named = owners.isEmpty && !saved.isEmpty ? Set(personal.keys) : owners
        guard !named.isEmpty else { return nil }
        var answers = Set<Bool>()
        for owner in named {
            // Without its row, only an ID no installed module has will do.
            guard let answer = personal[owner] ?? (isPersonal(owner, editable: false) ? true : nil) else { return nil }
            answers.insert(answer)
        }
        return answers.count == 1 ? answers.first : nil
    }

    private static func id(_ bytes: Data) -> LampExactID { LampExactID(String(decoding: bytes, as: UTF8.self)) }

    // MARK: Removing

    /// Removes them, as far as they will go. False if any is still there, or
    /// may be, where a folder can't be listed.
    @concurrent func remove() async -> Bool {
        let found = await find()
        var stuck = Set<URL>()
        func remove(_ url: URL) throws {
            do {
                #if DEBUG
                try Self.removing?(url)
                #endif
                try FileManager.default.removeItem(at: url)
            } catch {
                stuck.insert(url)
                Logger().error("Wipe leftover kept (\(PhoneLibrary.errorCase(error), privacy: .public))")
                throw error
            }
        }
        for url in found.going { try? remove(url) }
        // Last, as finding the others reads it. The next wipe goes by its date
        // and owners for any of them still there.
        if stuck.isEmpty, found.unlisted == 0 { try? database.removeRetiredStore(remove) }
        Logger().notice("""
            WIPE LEFTOVERS documents=\(found.documents.count) backups=\(found.backups.count) \
            notMoved=\(found.notMoved.count) stuck=\(stuck.count) databases=\(found.databases) \
            modules=\(found.modules) unplaced=\(found.unplaced) unlisted=\(found.unlisted)
            """)
        await unlist(found, keeping: stuck)
        return stuck.isEmpty && found.unlisted == 0
    }

    /// Settings lists these as saved in Files. What must not be fetched or
    /// deleted at a server is kept.
    @MainActor private func unlist(_ found: Found, keeping stuck: Set<URL>) {
        guard var state = try? LibraryExceptions.load(defaults), !state.items.isEmpty || !state.changed.isEmpty else { return }
        let gone = found.notMoved.filter { !stuck.contains($0) }.map(\.pathComponents)
        state.items.removeAll { item in gone.contains { $0.suffix(2) == [item.kind.rawValue, item.folder] } }
        if !found.backups.isEmpty, stuck.isDisjoint(with: found.backups) {
            state.changed.subtract(PersonalConversionPreflight.kinds)
        }
        do { try state.save(defaults) } catch {
            Logger().error("Not moved list kept after a wipe (\(PhoneLibrary.errorCase(error), privacy: .public))")
        }
    }

    // MARK: Asking

    /// What the person is told before a wipe.
    static func warning(leaving backend: SyncBackend, keeping kept: Kept) -> String {
        var text = "This permanently deletes your notes, writing and highlights from this device, "
            + "along with the backups Lamp made of them here. "
        text += backend.usesRemoteStorage
            ? "What’s already on \(backend.displayName) and anything you’ve exported stay."
            : "Anything you’ve exported stays."
        if kept.installed {
            text += "\n\nModules you installed stay, with any notes you added to them."
        }
        if kept.copies {
            text += "\n\nSome older copies hold modules too, or can’t be told apart. "
                + "Those stay in Files, under Lamp, until you delete them."
        }
        return text + "\n\nThis can’t be undone."
    }
}

/// Removes what a device on the library no longer needs: the old store, and
/// the folders in Documents its files came from. Fifty passes, with nothing
/// amiss since the claim, are the proof that the library took it all.
///
/// Every check has to hold, and each step can be repeated after a kill. The
/// old store goes last, as the others are told by it. What the library
/// doesn't hold is copied to Set Aside first, never moved there: that would
/// change the folder's date, which is what says it is Lamp's.
struct OldStoreRemoval {
    let database: ModuleDatabase
    let defaults: UserDefaults
    #if DEBUG
    enum Step: CaseIterable { case copied, listed, removedFolders, removedStore }
    /// For a test to stop where it says.
    @TaskLocal static var reached: (@Sendable (Step) throws -> Void)?
    /// For a test to refuse a copy, or change one before it is read back.
    @TaskLocal static var copying: (@Sendable (URL) throws -> Void)?
    /// For a test to change a folder once its files have been judged.
    @TaskLocal static var taking: (@Sendable (URL) throws -> Void)?
    #endif

    enum Stop: String, Error {
        /// Not proved yet.
        case passes, lastPass, flagged, tally, noFingerprint
        /// The old store isn't as it was at the claim.
        case changed, savedLater
        /// It can't be read now, and may be later.
        case unread
        case switching, library, folder, list, copy, folderChanged, stuck
    }

    enum Store: String { case kept, removed, setAside }

    /// Counts for the log, which names nothing.
    struct Report: Equatable {
        var stop: Stop?
        var error: String?
        var store = Store.kept
        var folders = 0
        var foldersKept = 0
        var files = 0
        var held = 0
        var setAside = 0
        var owners = 0
        var ownersUnknown = 0
        var stuck = 0

        var line: String {
            "LIBRARY OLD STORE stopped=\(stop?.rawValue ?? "none")" + (error.map { " error=\($0)" } ?? "")
                + " store=\(store.rawValue) folders=\(folders) foldersKept=\(foldersKept) files=\(files) held=\(held)"
                + " setAside=\(setAside) owners=\(owners) ownersUnknown=\(ownersUnknown) stuck=\(stuck)"
        }
    }

    private var leftovers: WipeLeftovers { WipeLeftovers(database: database, defaults: defaults) }

    /// The gate keeps out a pass, a conversion, a wipe and a change of server.
    @MainActor @discardableResult
    func atLaunch(
        manager: @autoclosure () -> ModuleSyncManager, schedule: () -> Void,
        log: (LibraryConversionPreflight.LogLine) -> Void = { $0.write() }
    ) async -> Report? {
        guard database.isRetired, await Task.detached(operation: { database.retiredStore != nil }).value else { return nil }
        let report = try? await LibrarySyncPass.withPassGate(manager(), waiting: true, schedule: schedule) { await run() }
        if let report { log(.init(publicText: report.line)) }
        return report
    }

    @concurrent private func run() async -> Report {
        var report = Report()
        do {
            try await remove(&report)
        } catch {
            report.stop = error as? Stop ?? .unread
            if !(error is Stop) { report.error = PhoneLibrary.errorCase(error) }
        }
        return report
    }

    private func remove(_ report: inout Report) async throws {
        let first = try provenFingerprint()
        try requireNoSwitch()
        let isEmptied = try await requireLibrary()
        guard database.retiredStore == .whole else {
            // The database went last time, after everything told by it.
            return try removeStore(&report)
        }
        guard let agreed = try unchangedStore(since: first, isLibraryEmptied: isEmptied) else {
            try database.setAsideRetiredStore()
            report.store = .setAside
            return
        }

        var folders = WipeLeftovers.Found()
        leftovers.placeFolders(OldFolder.allCases.map { $0.name(in: database) }, into: &folders)
        report.folders = folders.documents.count
        report.foldersKept = folders.unplaced
        guard folders.unlisted == 0 else { throw Stop.folder }
        let held = Held(database: database, agreed: agreed)
        var judged: [(folder: URL, entries: [Entry])] = []
        var copied = Set<ModuleType>()
        for url in folders.documents {
            guard let folder = OldFolder.allCases.first(where: { url.lastPathComponent.hasSuffix($0.name(in: database)) })
            else { throw Stop.folder }
            let entries = try reporting(.folder, in: &report) { try Entry.all(in: url) }
            report.files += entries.count
            for entry in entries {
                try Task.checkCancellation()
                if held.contains(entry, in: url, of: folder) {
                    report.held += 1
                    continue
                }
                try reporting(.copy, in: &report) { try setAside(entry, in: url, of: folder) }
                report.setAside += 1
                copied.insert(folder.kind)
            }
            judged.append((url, entries))
        }
        try reach(.copied)
        (report.owners, report.ownersUnknown) = try reporting(.list, in: &report) { try list(copied) }
        try reach(.listed)
        try requireNoSwitch()
        for (folder, entries) in judged { try take(folder, entries, &report) }
        guard report.stuck == 0 else { throw Stop.stuck }
        try reach(.removedFolders)
        try removeStore(&report)
        try reach(.removedStore)
    }

    private func reporting<T>(_ stop: Stop, in report: inout Report, _ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            report.error = PhoneLibrary.errorCase(error)
            throw stop
        }
    }

    #if DEBUG
    private func reach(_ step: Step) throws { try Self.reached?(step) }
    #else
    private enum Step { case copied, listed, removedFolders, removedStore }
    private func reach(_ step: Step) throws {}
    #endif

    // MARK: Checking

    private func provenFingerprint() throws -> Data {
        guard let tally = try? ClaimedPassTally.stored(in: defaults) else { throw Stop.tally }
        guard tally.flags.isEmpty else { throw Stop.flagged }
        guard tally.hasEnoughPassesForGateC else { throw Stop.passes }
        guard tally.lastOutcome == .ok else { throw Stop.lastPass }
        guard let first = tally.fingerprint else { throw Stop.noFingerprint }
        return first
    }

    /// A record that can't be read says a wipe may still have to finish.
    private func requireNoSwitch() throws {
        guard !database.personalWrites.isShut,
              case .success(nil) = Result(catching: { try database.userDatabase.backendTransition() })
        else { throw Stop.switching }
    }

    /// Whether it has no record of any save or deletion, as one that was lost
    /// and made anew at launch has none. Opening it here would make one.
    private func requireLibrary() async throws -> Bool {
        let library = database.phone.library
        guard FileManager.default.fileExists(atPath: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        else { throw Stop.library }
        do {
            _ = try await library.installedModuleFiles()
            _ = try await library.editableModules()
            _ = try await library.highlightSets()
            _ = try database.fileRecords()
            return try await library.personalDeletionLedger().entries.values.allSatisfy(\.isEmpty)
        } catch { throw Stop.library }
    }

    private typealias Agreed = [LampExactID: Set<String>]

    /// The digests a server had agreed to by the claim, by path, from a store
    /// unchanged since. Nil if it is no database, or was never filled.
    private func unchangedStore(since first: Data, isLibraryEmptied: Bool) throws -> Agreed? {
        do {
            guard let now = try database.frozenTablesFingerprint() else {
                if try database.retiredStoreLacksClaims() { throw Stop.changed }
                return nil
            }
            guard now == first else { throw Stop.changed }
            return try database.frozenRead { db in
                // A build from before user.db held it recorded a switch here.
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM sync_backend_transition") == nil else { throw Stop.switching }
                try Self.requireNothingSavedLater(in: db)
                // The library took these in, and only a wipe clears them there.
                if isLibraryEmptied, try Int.fetchOne(db, sql: "SELECT 1 FROM personal_sync_ledger LIMIT 1") != nil { throw Stop.library }
                var agreed = Agreed()
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT CAST(path AS BLOB) AS path, uploaded_digest FROM sync_file_records WHERE typeof(uploaded_digest) = 'text'
                    """)
                while let row = try rows.next() {
                    guard let bytes = row["path"] as Data? else { continue }
                    let path = String(decoding: bytes, as: UTF8.self)
                    agreed[NotesSyncSnapshot.currentPath(path), default: []].insert(row["uploaded_digest"])
                }
                return agreed
            }
        } catch let stop as Stop {
            if stop == .changed || stop == .savedLater { flagTables() }
            throw stop
        } catch let error where Self.mayPass(error) {
            throw error
        } catch {
            // What can't be read as it should be isn't what it was.
            flagTables()
            throw Stop.changed
        }
    }

    private func flagTables() { ClaimedPassTally.recordRepair(\.tablesChanged, defaults: defaults) }

    private static func mayPass(_ error: Error) -> Bool {
        guard let error = error as? GRDB.DatabaseError else { return error is CancellationError || error is CocoaError || error is POSIXError }
        let codes: [GRDB.ResultCode] = [
            .SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_IOERR, .SQLITE_CANTOPEN, .SQLITE_PERM, .SQLITE_AUTH,
            .SQLITE_NOMEM, .SQLITE_FULL, .SQLITE_PROTOCOL, .SQLITE_READONLY, .SQLITE_INTERRUPT, .SQLITE_ABORT
        ]
        return codes.contains(error.resultCode.primaryResultCode)
    }

    /// A build from before the claims knows nothing of them. Put back on a
    /// device for a while, it saves here, where no later build looks.
    private static func requireNothingSavedLater(in db: Database) throws {
        func number(_ value: GRDB.DatabaseValue) throws -> Int64? {
            if value.isNull { return nil }
            guard case .int64(let number) = value.storage else { throw Stop.savedLater }
            return number
        }
        var claims: [ModuleType: Int64] = [:]
        for kind in PersonalConversionPreflight.kinds {
            let value = try GRDB.DatabaseValue.fetchOne(
                db, sql: "SELECT claimed_at FROM library_claims WHERE kind = ?", arguments: [kind.rawValue]
            )
            guard let value, let date = try number(value), date > 0 else { throw Stop.savedLater }
            claims[kind] = date
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT kind, MAX(present_since) AS saved, MAX(deleted_at) AS deleted FROM personal_sync_ledger GROUP BY kind
            """) {
            guard let item = (row["kind"] as String?).flatMap(LampPersonalItemKind.init(rawValue:)), let claimed = claims[ModuleDatabase.owner(of: item)],
                  max(try number(row["saved"]) ?? 0, try number(row["deleted"]) ?? 0) <= claimed
            else { throw Stop.savedLater }
        }
        for (kind, table) in [(ModuleType.notes, "note_entries"), (.devotional, "devotional_entries"), (.highlights, "highlight_sets")] {
            let value = try GRDB.DatabaseValue.fetchOne(db, sql: "SELECT MAX(last_modified) FROM \(table)")
            guard let latest = try value.flatMap(number), let claimed = claims[kind] else { continue }
            // Kept in seconds, unlike the claims.
            guard latest <= (latest < 100_000_000_000 ? claimed / 1_000 : claimed) else { throw Stop.savedLater }
        }
    }

    // MARK: What the library holds

    private enum OldFolder: CaseIterable {
        case documents, reviews, notePictures, writingPictures, olderWritingPictures, bookPictures, commentaryPictures, dictionaryPictures

        func name(in database: ModuleDatabase) -> String {
            let old = PhoneRoots(documents: database.documentsURL, library: nil)
            func cache(_ kind: LampBookMediaFiles.Kind) -> String {
                old.pictures("any", kind: kind, among: []).install.deletingLastPathComponent().lastPathComponent
            }
            return switch self {
            case .documents: old.documentStore.rootURL.lastPathComponent
            case .reviews: old.reviewStore.directoryURL.lastPathComponent
            case .notePictures: LampSyncFolderLayout.noteMediaDirectory
            case .writingPictures: LampSyncFolderLayout.devotionalMediaDirectory
            case .olderWritingPictures: LampSyncFolderLayout.FormatThree.writingMediaDirectory
            case .bookPictures: cache(.book)
            case .commentaryPictures: cache(.commentary)
            case .dictionaryPictures: cache(.dictionary)
            }
        }

        var kind: ModuleType {
            switch self {
            case .documents, .reviews, .writingPictures, .olderWritingPictures: .devotional
            case .notePictures: .notes
            case .bookPictures: .book
            case .commentaryPictures: .commentary
            case .dictionaryPictures: .dictionary
            }
        }

        /// The folders under the library's `Media` that can hold its pictures.
        var media: [String] {
            switch self {
            case .documents, .reviews: []
            case .notePictures: [LampMediaScope.note.folder]
            case .writingPictures, .olderWritingPictures: [LampMediaScope.devotional.folder]
            case .bookPictures: [LampBookMediaFiles.Kind.book.folder, "Modules"]
            case .commentaryPictures: [LampBookMediaFiles.Kind.commentary.folder]
            case .dictionaryPictures: [LampBookMediaFiles.Kind.dictionary.folder]
            }
        }

        /// The path sync knows a document or its marks by, if it can know it.
        func syncPath(_ path: String) -> String? {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            switch self {
            case .documents where parts.count == 2:
                return try? LampWritingWorkspaceLayout.documentPath(folder: parts[0], name: parts[1])
            case .reviews where parts.count == 1:
                return LampSyncFolderLayout.writingReviewDirectory + "/" + path.precomposedStringWithCanonicalMapping
            default: return nil
            }
        }
    }

    /// A file or link in an old folder, by its path there.
    private struct Entry: Equatable {
        let path: String
        /// Nil for a link.
        let identity: LampFileIdentity?

        static func all(in folder: URL, under path: String = "") throws -> [Entry] {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
                .sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }.flatMap { url -> [Entry] in
                    let values = try url.resourceValues(forKeys: keys), name = path + url.lastPathComponent
                    if values.isSymbolicLink == true { return [Entry(path: name, identity: nil)] }
                    if values.isDirectory == true { return try all(in: url, under: name + "/") }
                    return [Entry(path: name, identity: try LampFileIdentity(regularFileAt: url))]
                }
        }
    }

    /// Whether the library has an old file's bytes, or a later version of
    /// them. A file of the same name alone is no proof: the old one can have
    /// been edited in Files, or by an older build. Nor are its dates.
    private final class Held {
        private let database: ModuleDatabase
        private let agreed: Agreed
        private var media: [String: [Int64: [URL]]] = [:]

        init(database: ModuleDatabase, agreed: Agreed) {
            self.database = database
            self.agreed = agreed
        }

        func contains(_ entry: Entry, in folder: URL, of kind: OldFolder) -> Bool {
            guard let identity = entry.identity else { return false }
            let url = folder.appendingPathComponent(entry.path), files = FileManager.default
            let roots = PhoneRoots(documents: database.documentsURL, library: database.phone.library.rootURL)
            switch kind {
            case .documents, .reviews:
                let root = kind == .documents ? roots.documentStore.rootURL : roots.reviewStore.directoryURL
                let now = root.appendingPathComponent(entry.path)
                guard (try? LampFileIdentity(regularFileAt: now)) != nil else { return false }
                if files.contentsEqual(atPath: url.path, andPath: now.path) { return true }
                // Changed there since. The bytes a server agreed to before the
                // claim are what it was changed from.
                guard let path = kind.syncPath(entry.path), let digests = agreed[LampExactID(path)],
                      let digest = try? LampSyncContentRevision.digest(forFileAt: url) else { return false }
                return digests.contains(digest)
            default:
                return kind.media.contains { name in
                    pictures(in: name)[identity.size, default: []].contains { files.contentsEqual(atPath: url.path, andPath: $0.path) }
                }
            }
        }

        /// By size, so only likely ones are compared. One that can't be
        /// listed holds nothing, and the old copy is kept.
        private func pictures(in name: String) -> [Int64: [URL]] {
            if let known = media[name] { return known }
            let folder = database.phone.library.rootURL.appendingPathComponent("Media/\(name)", isDirectory: true)
            var found: [Int64: [URL]] = [:]
            for entry in (try? Entry.all(in: folder)) ?? [] {
                guard let identity = entry.identity else { continue }
                found[identity.size, default: []].append(folder.appendingPathComponent(entry.path))
            }
            media[name] = found
            return found
        }
    }

    // MARK: Setting aside

    static let setAsideFolder = "Older files"

    private func setAside(_ entry: Entry, in folder: URL, of kind: OldFolder) throws {
        let files = FileManager.default
        /// Real folders only, so nothing is written through a link in Files.
        func enter(_ url: URL) throws -> URL {
            if !files.fileExists(atPath: url.path) { try files.createDirectory(at: url, withIntermediateDirectories: false) }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteFileExists) }
            return url
        }
        let source = folder.appendingPathComponent(entry.path)
        let link = entry.identity == nil ? try files.destinationOfSymbolicLink(atPath: source.path) : nil
        let digest = link == nil ? try LampSyncContentRevision.digest(forFileAt: source) : nil
        func matches(_ url: URL) -> Bool {
            if let link { return (try? files.destinationOfSymbolicLink(atPath: url.path)) == link }
            return (try? LampFileIdentity(regularFileAt: url)) != nil
                && (try? LampSyncContentRevision.digest(forFileAt: url)) == digest
        }
        var place = try enter(database.setAsideParent())
        for name in [LibraryConversion.notMovedFolder, kind.kind.rawValue, Self.setAsideFolder] {
            place = try enter(place.appendingPathComponent(name, isDirectory: true))
        }
        let scratch = place.appendingPathComponent(".lamp-copying")
        let parts = [kind.name(in: database)] + entry.path.split(separator: "/").map(String.init)
        for name in parts.dropLast() { place = try enter(place.appendingPathComponent(name, isDirectory: true)) }
        // The same names again after a kill, to find what it had copied.
        let name = parts.last! as NSString
        var target = place.appendingPathComponent(name as String), number = 2
        while (try? files.attributesOfItem(atPath: target.path)) != nil {
            if matches(target) { return }
            let numbered = "\(name.deletingPathExtension) \(number)"
            target = place.appendingPathComponent(name.pathExtension.isEmpty ? numbered : "\(numbered).\(name.pathExtension)")
            number += 1
        }
        if (try? files.attributesOfItem(atPath: scratch.path)) != nil { try files.removeItem(at: scratch) }
        defer { try? files.removeItem(at: scratch) }
        try files.copyItem(at: source, to: scratch)
        #if DEBUG
        try Self.copying?(scratch)
        #endif
        guard matches(scratch) else { throw CocoaError(.fileWriteUnknown) }
        try files.moveItem(at: scratch, to: target)
        guard matches(target) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Settings lists what was set aside, and a wipe goes by whose it is.
    private func list(_ kinds: Set<ModuleType>) throws -> (told: Int, untold: Int) {
        var state = try LibraryExceptions.load(defaults)
        let owners = try leftovers.markOwners(in: &state)
        for kind in kinds.sorted(by: { $0.rawValue < $1.rawValue }) {
            let personal = PersonalConversionPreflight.kinds.contains(kind)
            if let index = state.items.firstIndex(where: { $0.kind == kind && $0.folder == Self.setAsideFolder }) {
                if personal { state.items[index].personal = true }
            } else {
                state.items.append(.init(name: Self.setAsideFolder, kind: kind, folder: Self.setAsideFolder,
                                         personal: personal ? true : nil))
            }
        }
        guard !state.items.isEmpty else { return owners }
        try state.save(defaults)
        // Before anything it answers for goes.
        defaults.synchronize()
        return owners
    }

    // MARK: Removing

    /// Takes the folder out of reach of Files before it goes, so what goes
    /// is what was judged. A kill leaves it for the next launch to judge again.
    private func take(_ folder: URL, _ entries: [Entry], _ report: inout Report) throws {
        let files = FileManager.default
        var taken = folder
        do {
            #if DEBUG
            try Self.taking?(folder)
            #endif
            if !folder.lastPathComponent.hasPrefix(WipeLeftovers.takenPrefix) {
                taken = folder.deletingLastPathComponent().appendingPathComponent(WipeLeftovers.takenPrefix + folder.lastPathComponent)
                try files.moveItem(at: folder, to: taken)
            }
            guard try Entry.all(in: taken) == entries else {
                // Its date is new now, so it stays from here on.
                if taken != folder { try files.moveItem(at: taken, to: folder) }
                throw Stop.folderChanged
            }
            try removeItem(taken)
        } catch let stop as Stop { throw stop } catch {
            report.stuck += 1
            report.error = PhoneLibrary.errorCase(error)
        }
    }

    private func removeStore(_ report: inout Report) throws {
        do { try database.removeRetiredStore(removeItem) } catch {
            report.stuck += 1
            report.error = PhoneLibrary.errorCase(error)
            throw Stop.stuck
        }
        report.store = .removed
    }

    private func removeItem(_ url: URL) throws {
        #if DEBUG
        try WipeLeftovers.removing?(url)
        #endif
        try FileManager.default.removeItem(at: url)
    }
}

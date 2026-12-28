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
        /// An installed module's old pictures, which `OldStoreRemoval` had
        /// begun to take. They hold nothing of the person's, so one that
        /// won't go holds nothing else up.
        var pictures: [URL] = []
        /// Whole databases set aside, some with their pictures, which hold
        /// modules too.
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
        if database.isSyncClaimed {
            let names = Self.copies(in: documents)
            placeFolders(names, into: &found)
            // Once the old store is gone, nothing else would take them.
            found.pictures = OldStoreRemoval.folderNames(in: database).filter { !names.contains($0) }.compactMap(taken)
        }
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
            } else if name.hasPrefix(database.setAsideName) || name == ModuleDatabase.gatheringName {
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
            if let taken = taken(name) { found.documents.append(taken) }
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

    /// The folder as a removal cut short left it, having judged it already.
    private func taken(_ name: String) -> URL? {
        let url = database.documentsURL.appendingPathComponent(Self.takenPrefix + name)
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? url : nil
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

    /// Real folders only. Nil if the parent is a link or a file, which is the
    /// person's and holds none of Lamp's. Empty if it isn't there, and throws
    /// if it can't be read.
    fileprivate static func folders(in parent: URL) throws -> [URL]? {
        switch try PathKind(at: parent) {
        case .nothing: return []
        case .folder:
            return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                .filter { try PathKind(at: $0) == .folder }
        default: return nil
        }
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
        // Only the copies in Files are the person's to look for, but what the
        // move wrote down names their things.
        let job = LibraryConversion(database: database, phone: database.phone, support: LibraryConversion.support(for: database),
                                    exceptionDefaults: defaults)
        do { try await job.eraseNotes(remove) } catch {
            stuck.insert(job.noteURL)
            Logger().error("Staging note kept (\(PhoneLibrary.errorCase(error), privacy: .public))")
        }
        for url in found.going { try? remove(url) }
        let kept = stuck
        for url in found.pictures { try? remove(url) }
        stuck = kept
        // Last, as finding the others reads it. The next wipe goes by its date
        // and owners for any of them still there.
        if stuck.isEmpty, found.unlisted == 0 { try? database.removeRetiredStore(remove) }
        Logger().notice("""
            WIPE LEFTOVERS documents=\(found.documents.count) backups=\(found.backups.count) \
            notMoved=\(found.notMoved.count) pictures=\(found.pictures.count) stuck=\(stuck.count) databases=\(found.databases) \
            modules=\(found.modules) unplaced=\(found.unplaced) unlisted=\(found.unlisted)
            """)
        // One replaced by a pass cut short is listed before its entry goes.
        _ = try? await StandInHolds(database: database, defaults: defaults).settleUp()
        await unlist(found, keeping: stuck)
        return stuck.isEmpty && found.unlisted == 0
    }

    /// Settings lists these as saved in Files. What must not be fetched or
    /// deleted at a server is kept.
    @MainActor private func unlist(_ found: Found, keeping stuck: Set<URL>) {
        guard var state = try? LibraryExceptions.load(defaults),
              !state.items.isEmpty || !state.changed.isEmpty || state.form != nil || state.hasStandIns else { return }
        // Modules stay after a wipe, and the next server can put its own over
        // one, so what says to copy it first stays as long as it does.
        let root = database.phone.library.rootURL
        state.dropStandIns { (try? PathKind(at: LibraryConversion.archive(of: $0.id, in: root))) == .nothing }
        let gone = found.notMoved.filter { !stuck.contains($0) }.map(\.pathComponents)
        state.items.removeAll { item in gone.contains { $0.suffix(2) == [item.kind.rawValue, item.folder] } }
        if !found.backups.isEmpty, stuck.isDisjoint(with: found.backups) {
            state.changed.subtract(PersonalConversionPreflight.kinds)
            state.form = nil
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
/// amiss since the claim, are the proof that the new sync works. They are no
/// proof that every word reached the library, so the person's rows are all
/// kept in Set Aside, needed or not.
///
/// Every check has to hold, and each step can be repeated after a kill. The
/// old store goes last, as the others are told by it. A file the library
/// doesn't hold is copied to Set Aside first, never moved there: that would
/// change the folder's date, which is what says it is Lamp's.
struct OldStoreRemoval {
    let database: ModuleDatabase
    let defaults: UserDefaults
    #if DEBUG
    enum Step: CaseIterable { case keptRows, copied, listed, removedFolders, removedStore }
    /// For a test to stop where it says.
    @TaskLocal static var reached: (@Sendable (Step) throws -> Void)?
    /// For a test to refuse a copy, or change one before it is read back.
    @TaskLocal static var copying: (@Sendable (URL) throws -> Void)?
    /// For a test to change one once it has its name.
    @TaskLocal static var placed: (@Sendable (URL) throws -> Void)?
    /// For a test to change a folder once its files have been judged.
    @TaskLocal static var taking: (@Sendable (URL) throws -> Void)?
    /// For a test to count the old pictures read beside the library's.
    @TaskLocal static var comparing: (@Sendable (URL) -> Void)?
    /// For a test to fail the read of an old picture's date.
    @TaskLocal static var dating: (@Sendable (URL) throws -> Void)?
    #endif

    enum Stop: String, Error {
        /// Not proved yet.
        case passes, lastPass, flagged, tally, noFingerprint
        /// The old store isn't as it was at the claim.
        case changed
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
        /// The person's own from the old store, now in Set Aside.
        var rows = 0
        var folders = 0
        var foldersKept = 0
        var files = 0
        var held = 0
        var setAside = 0
        /// Files that weren't as they had been when first judged, and those
        /// of them the library doesn't hold.
        var judgedAgain = 0
        var setAsideAgain = 0
        /// What of them was different, or of the folder that stopped it.
        var changed: Set<String> = []
        var owners = 0
        var ownersUnknown = 0
        var stuck = 0

        var line: String {
            "LIBRARY OLD STORE stopped=\(stop?.rawValue ?? "none")" + (error.map { " error=\($0)" } ?? "")
                + " store=\(store.rawValue) rows=\(rows) folders=\(folders) foldersKept=\(foldersKept) files=\(files) held=\(held)"
                + " setAside=\(setAside) owners=\(owners) ownersUnknown=\(ownersUnknown) stuck=\(stuck)"
                + " judgedAgain=\(judgedAgain) setAsideAgain=\(setAsideAgain) changed=\(changed.isEmpty ? "none" : changed.sorted().joined(separator: ","))"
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
        if database.retiredStore == .partlyAside { return try setStoreAside(&report) }
        let first = try provenFingerprint()
        try requireNoSwitch()
        try await requireLibrary()
        guard database.retiredStore == .whole else {
            // The database went last time, after everything told by it.
            return try removeStore(&report)
        }
        guard let agreed = try unchangedStore(since: first) else { return try setStoreAside(&report) }
        do { report.rows = try await keepRows() } catch {
            report.error = PhoneLibrary.errorCase(error)
            throw Stop.copy
        }
        try reach(.keptRows)

        var folders = WipeLeftovers.Found()
        leftovers.placeFolders(Self.folderNames(in: database), into: &folders)
        report.folders = folders.documents.count
        report.foldersKept = folders.unplaced
        guard folders.unlisted == 0 else { throw Stop.folder }
        let old = try folders.documents.map { url in
            guard let kind = OldFolder.allCases.first(where: { url.lastPathComponent.hasSuffix($0.name(in: database)) })
            else { throw Stop.folder }
            return (url, kind)
        }
        let held = Held(database: database, agreed: agreed)
        let judged: [Judged]
        do { judged = try judge(old, by: held, &report) } catch let unjudged as Unjudged {
            report.error = PhoneLibrary.errorCase(unjudged.error)
            throw unjudged.stop
        }
        let copied = Set(judged.filter { $0.setAside > 0 }.map(\.kind.kind))
        try reach(.copied)
        (report.owners, report.ownersUnknown) = try reporting(.list, in: &report) { try list(copied) }
        try reach(.listed)
        try requireNoSwitch()
        for folder in judged { try take(folder.url, of: folder.kind, folder.entries, held: held, &report) }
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
    private enum Step { case keptRows, copied, listed, removedFolders, removedStore }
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

    /// Opening one that is missing would make it.
    private func requireLibrary() async throws {
        let library = database.phone.library
        guard FileManager.default.fileExists(atPath: library.rootURL.appendingPathComponent("UserData.sqlite").path)
        else { throw Stop.library }
        do {
            _ = try await library.checkedModuleFiles()
            _ = try await library.editableModules()
            _ = try await library.highlightSets()
            _ = try database.fileRecords()
        } catch { throw Stop.library }
    }

    private typealias Agreed = [LampExactID: Set<String>]

    /// The digests a server had agreed to by the claim, by path, from a store
    /// unchanged since. Nil if it is no database, or was never filled.
    private func unchangedStore(since first: Data) throws -> Agreed? {
        do {
            guard let now = try database.frozenTablesFingerprint() else {
                if try database.retiredStoreLacksClaims() { throw Stop.changed }
                return nil
            }
            guard now == first else { throw Stop.changed }
            return try database.frozenRead { db in
                // A build from before user.db held it recorded a switch here.
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM sync_backend_transition") == nil else { throw Stop.switching }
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
            if stop == .changed { flagTables() }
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

    // MARK: Keeping the rows

    /// Copies every row of the person's to a file of its kind, beside the
    /// backups made as the kinds moved, and reads it back. Which of them the
    /// library lacks can't be told: a row can have no record, or belong to an
    /// installed module the claim left out.
    private func keepRows() async throws -> Int {
        let wiped = try database.userDatabase.lastWipe()
        var rows = 0
        for kind in PersonalConversionPreflight.kinds {
            rows += try await LampSyncScratchFile.with { folder in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let name = "Rows.sqlite"
                guard let stamp = try database.copyRetiredRows(of: kind, wiped: wiped, to: folder.appendingPathComponent(name))
                else { return 0 }
                let kept = try LibraryConversion.saveBackup(folder, kind: kind, in: database).appendingPathComponent(name)
                #if DEBUG
                try Self.copying?(kept)
                #endif
                guard try ConversionInventory.Selection.everything(of: kind).isKept(in: kept, as: stamp)
                else { throw CocoaError(.fileWriteUnknown) }
                return stamp.counts.values.reduce(0, +)
            }
        }
        return rows
    }

    // MARK: What the library holds

    fileprivate static func folderNames(in database: ModuleDatabase) -> [String] { OldFolder.allCases.map { $0.name(in: database) } }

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
            let parts = LampPath.components(path)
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

        /// What is no longer as it was in `other`. Empty when only the
        /// change time is, which an edit isn't needed to move.
        func differences(from other: Entry) -> Set<String> {
            guard let identity, let before = other.identity else { return identity == other.identity ? [] : ["type"] }
            var found = Set<String>()
            if (identity.device, identity.inode) != (before.device, before.inode) { found.insert("file") }
            if identity.size != before.size { found.insert("size") }
            if (identity.modifiedSeconds, identity.modifiedNanoseconds) != (before.modifiedSeconds, before.modifiedNanoseconds) {
                found.insert("modified")
            }
            return found
        }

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

        /// Throws only where the library's pictures can't be listed. Any other
        /// read that fails is no proof, and the old file is kept.
        func contains(_ entry: Entry, in folder: URL, of kind: OldFolder) throws -> Bool {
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
                return try kind.media.contains { name in
                    try pictures(in: name)[identity.size, default: []].contains {
                        #if DEBUG
                        OldStoreRemoval.comparing?(url)
                        #endif
                        return files.contentsEqual(atPath: url.path, andPath: $0.path)
                    }
                }
            }
        }

        /// By size, so only likely ones are compared. A folder that can't be
        /// listed may hold any of them: taken as empty, it would have every
        /// picture set aside.
        private func pictures(in name: String) throws -> [Int64: [URL]] {
            if let known = media[name] { return known }
            let folder = database.phone.library.rootURL.appendingPathComponent("Media/\(name)", isDirectory: true)
            var found: [Int64: [URL]] = [:]
            for entry in try [.folder, .link].contains(PathKind(at: folder)) ? Entry.all(in: folder) : [] {
                guard let identity = entry.identity else { continue }
                found[identity.size, default: []].append(folder.appendingPathComponent(entry.path))
            }
            media[name] = found
            return found
        }
    }

    // MARK: Judging

    private struct Judged {
        let url: URL
        let kind: OldFolder
        let entries: [Entry]
        var setAside = 0
    }

    /// What stopped it, and at what.
    private struct Unjudged: Error {
        let stop: Stop
        let error: Error
    }

    /// Goes through the folders' files, and saves in Set Aside what the
    /// library doesn't hold. A read that fails is no answer, and stops it.
    /// `passing` says what needs none.
    private func judge(
        _ folders: [(url: URL, kind: OldFolder)], by held: Held,
        passing: (Entry, _ folder: URL, OldFolder) throws -> Bool = { _, _, _ in false }, _ report: inout Report
    ) throws -> [Judged] {
        func at<T>(_ stop: Stop, _ body: () throws -> T) throws -> T {
            do { return try body() } catch { throw Unjudged(stop: stop, error: error) }
        }
        return try folders.map { url, kind in
            var folder = Judged(url: url, kind: kind, entries: try at(.folder) { try Entry.all(in: url) })
            report.files += folder.entries.count
            for entry in folder.entries {
                try Task.checkCancellation()
                if try at(.folder, { try passing(entry, url, kind) }) { continue }
                if try at(.library, { try held.contains(entry, in: url, of: kind) }) {
                    report.held += 1
                    continue
                }
                try at(.copy) { try setAside(entry, in: url, of: kind) }
                report.setAside += 1
                folder.setAside += 1
            }
            return folder
        }
    }

    /// Before the sync claim, after which nothing reads the old picture
    /// folders: saves each picture there that the library doesn't hold. The
    /// move finds pictures by their owners, and says nothing of one with
    /// none. `answered` are those it has placed or saved.
    ///
    /// A link is the person's, as elsewhere. Finder's own file is nobody's.
    /// Nor does a picture come back that a wipe left there. One of a module's
    /// is saved whatever its date, as a wipe leaves the modules.
    func setAsidePictures(besides answered: [LampFileIdentity]) throws -> (kinds: Set<ModuleType>, files: Int) {
        let answered = Dictionary(answered.map { ($0.inode, $0) }, uniquingKeysWith: { $1 })
        let folders = try OldFolder.allCases.filter { !$0.media.isEmpty }
            .map { (url: database.documentsURL.appendingPathComponent($0.name(in: database), isDirectory: true), kind: $0) }
            .filter { try PathKind(at: $0.url) == .folder }
        var report = Report()
        do {
            let judged = try judge(folders, by: Held(database: database, agreed: [:]), passing: { entry, folder, kind in
                guard let identity = entry.identity else { return true }
                if answered[identity.inode] == identity || (entry.path as NSString).lastPathComponent == ".DS_Store" { return true }
                guard PersonalConversionPreflight.kinds.contains(kind.kind) else { return false }
                let picture = folder.appendingPathComponent(entry.path)
                #if DEBUG
                try Self.dating?(picture)
                #endif
                return try database.isFromBeforeWipe(picture)
            }, &report)
            return (Set(judged.filter { $0.setAside > 0 }.map(\.kind.kind)), report.setAside)
        } catch let unjudged as Unjudged { throw unjudged.error }
    }

    // MARK: Setting aside

    static let setAsideFolder = "Older files"

    /// Under its old path. Where that can't be had, for whatever reason, it
    /// goes in `Older files` itself under its digest, since the reason would
    /// be there at every try.
    private func setAside(_ entry: Entry, in folder: URL, of kind: OldFolder) throws {
        let files = FileManager.default, source = folder.appendingPathComponent(entry.path)
        if entry.identity != nil { try files.makeReadable(source) }
        let link = entry.identity == nil ? try files.destinationOfSymbolicLink(atPath: source.path) : nil
        let digest = try link.map { LibrarySyncPass.digest(Data($0.utf8)) } ?? LampSyncContentRevision.digest(forFileAt: source)
        func matches(_ url: URL) -> Bool {
            if let link { return (try? files.destinationOfSymbolicLink(atPath: url.path)) == link }
            return (try? LampFileIdentity(regularFileAt: url)) != nil
                && (try? LampSyncContentRevision.digest(forFileAt: url)) == digest
        }
        /// The same names again after a kill, to find what it had copied.
        func target(in place: URL, named name: String) -> (url: URL, isThere: Bool) {
            let name = name as NSString
            var target = place.appendingPathComponent(name as String), number = 2
            while (try? files.attributesOfItem(atPath: target.path)) != nil {
                if matches(target) { return (target, true) }
                let numbered = "\(name.deletingPathExtension) \(number)"
                target = place.appendingPathComponent(name.pathExtension.isEmpty ? numbered : "\(numbered).\(name.pathExtension)")
                number += 1
            }
            return (target, false)
        }
        let place = try database.folder(inSetAside: [LibraryConversion.notMovedFolder, kind.kind.rawValue, Self.setAsideFolder])
        // As the file system splits it: a name can start with a combining
        // mark, which is one `Character` with the `/` before it.
        let parts = [kind.name(in: database)] + LampPath.components(entry.path)
        func oldPlace() -> URL? {
            // So as not to leave folders behind for nothing.
            guard PathKind.fits(parts.reduce(place) { $0.appendingPathComponent($1) }) else { return nil }
            var place = place
            for name in parts.dropLast() {
                place.appendPathComponent(name, isDirectory: true)
                // Real ones only, so nothing is written through a link in Files.
                if (try? PathKind(at: place)) == .folder { continue }
                guard (try? files.createDirectory(at: place, withIntermediateDirectories: false)) != nil else { return nil }
            }
            return place
        }
        let type = (parts.last! as NSString).pathExtension
        let old = oldPlace().map { target(in: $0, named: parts.last!) }
        let short = target(in: place, named: type.isEmpty || type.utf8.count > 16 ? digest : "\(digest).\(type)")
        if old?.isThere == true || short.isThere { return }

        let scratch = place.appendingPathComponent(".lamp-copying")
        defer { try? files.removeItem(at: scratch) }
        func copy() throws {
            if (try? files.attributesOfItem(atPath: scratch.path)) != nil { try files.removeLocked(scratch) }
            try files.copyUnlocked(at: source, to: scratch)
            #if DEBUG
            try Self.copying?(scratch)
            #endif
            guard matches(scratch) else { throw CocoaError(.fileWriteUnknown) }
        }
        func put(at target: URL) throws {
            try files.moveItem(at: scratch, to: target)
            #if DEBUG
            try Self.placed?(target)
            #endif
            guard matches(target) else {
                try? files.removeItem(at: target)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try copy()
        if let old {
            do { return try put(at: old.url) } catch { if try PathKind(at: scratch) == .nothing { try copy() } }
        }
        try put(at: short.url)
    }

    /// Saves a file of an old folder's that the library has no place for,
    /// where `remove` would, so that it finds the copy already there.
    func setAside(_ file: URL) throws -> ModuleType {
        for kind in OldFolder.allCases {
            let folder = database.documentsURL.appendingPathComponent(kind.name(in: database), isDirectory: true)
            guard let path = LampPath.relativePath(of: file, under: folder) else { continue }
            try setAside(Entry(path: path, identity: try LampFileIdentity(regularFileAt: file)), in: folder, of: kind)
            return kind.kind
        }
        throw Stop.folder
    }

    func listOlderFiles(_ kinds: Set<ModuleType>) throws { _ = try list(kinds) }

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
    private func take(
        _ folder: URL, of kind: OldFolder, _ entries: [Entry], held: Held, _ report: inout Report
    ) throws {
        let files = FileManager.default
        var taken = folder
        do {
            #if DEBUG
            try Self.taking?(folder)
            #endif
            let hidden = folder.deletingLastPathComponent().appendingPathComponent(WipeLeftovers.takenPrefix + folder.lastPathComponent)
            // Under a longer name, a path could be too long to read or remove.
            if !folder.lastPathComponent.hasPrefix(WipeLeftovers.takenPrefix),
               entries.allSatisfy({ PathKind.fits(hidden.appendingPathComponent($0.path)) }) {
                try files.moveItem(at: folder, to: hidden)
                taken = hidden
            }
            /// Someone's change. The folder's date is new now, so it stays from here on.
            func giveBack() throws -> Never {
                if taken != folder { try files.moveItem(at: taken, to: folder) }
                throw Stop.folderChanged
            }
            var judged = entries, now = try Entry.all(in: taken), rounds = 0
            while now != judged {
                guard now.map(\.path) == judged.map(\.path) else {
                    report.changed.insert("path")
                    try giveBack()
                }
                // Left where it is, for the next launch to judge.
                guard rounds < Self.rounds else { throw Stop.folderChanged }
                rounds += 1
                var unheld: [Entry] = []
                for (entry, before) in zip(now, judged) where entry != before {
                    let differences = entry.differences(from: before)
                    report.judgedAgain += 1
                    report.changed.formUnion(differences.isEmpty ? ["date"] : differences)
                    if try held.contains(entry, in: taken, of: kind) { continue }
                    guard differences.isEmpty else { try giveBack() }
                    unheld.append(entry)
                }
                // Copied already perhaps, but a date can't say that the bytes
                // are still the same.
                for entry in unheld { try setAside(entry, in: taken, of: kind) }
                if !unheld.isEmpty { _ = try list([kind.kind]) }
                report.setAsideAgain += unheld.count
                #if DEBUG
                try Self.taking?(taken)
                #endif
                judged = now
                now = try Entry.all(in: taken)
            }
            try removeItem(taken)
        } catch let stop as Stop { throw stop } catch {
            report.stuck += 1
            report.error = PhoneLibrary.errorCase(error)
        }
    }

    private static let rounds = 3

    private func setStoreAside(_ report: inout Report) throws {
        try database.setAsideRetiredStore()
        report.store = .setAside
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

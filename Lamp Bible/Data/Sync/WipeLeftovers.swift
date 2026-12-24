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
/// opened again since the claim has the old store itself too.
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
        // Before the sync claim these are the folders in use. Lamp made none
        // of them after it, and in Files anyone can. An older folder can also
        // be moved in or renamed to one of the names. Its attributes' date
        // tells of either: a rename in place leaves every other date alone.
        if database.isSyncClaimed {
            let claimed = Result { try database.syncClaimDate() }
            for name in Self.copies(in: documents) {
                let url = documents.appendingPathComponent(name)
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
                let isLamps = listed.contains { $0.kind == kind && $0.folder == folder.lastPathComponent }
                switch isLamps ? isPersonal(folder, kind: kind) : nil {
                case true?: found.notMoved.append(folder)
                case false?: found.modules += 1
                case nil: found.unplaced += 1
                }
            }
        }
        return found
    }

    @concurrent func kept() async -> Kept {
        await Kept(copies: find().keepsPersonal, installed: database.wipeKeepsInstalledEntries())
    }

    private static func copies(in documents: URL) -> [String] {
        let old = PhoneRoots(documents: documents, library: nil)
        return [
            old.documentStore.rootURL.lastPathComponent, old.reviewStore.directoryURL.lastPathComponent,
            LampSyncFolderLayout.noteMediaDirectory, LampSyncFolderLayout.devotionalMediaDirectory,
            LampSyncFolderLayout.FormatThree.writingMediaDirectory
        ]
    }

    /// Real folders only, since a link there is the person's: nil if the
    /// parent is one. Empty if it isn't there, and throws if it can't be read.
    private static func folders(in parent: URL) throws -> [URL]? {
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

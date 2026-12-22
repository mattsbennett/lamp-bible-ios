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
/// the folders the writings' files and the pictures came from.
///
/// They go once the wipe has committed, and never hold up sync. Their paths
/// are written down before the wipe's own record goes and crossed off as each
/// one does, so a launch tries again with whatever is left. It never looks for
/// more, since by then the same places can hold copies of newer notes.
struct WipeLeftovers {
    /// Paths from the app's documents folder, which moves with an update.
    static let key = "LibrarySync.wipeLeftovers.v1"

    let database: ModuleDatabase
    let defaults: UserDefaults
    #if DEBUG
    /// For a test to refuse a removal.
    @TaskLocal static var removing: (@Sendable (URL) throws -> Void)?
    #endif

    struct Found: Equatable, Sendable {
        var documents: [String] = []
        var backups: [String] = []
        var notMoved: [String] = []
        /// Whole databases set aside damaged, which hold modules too.
        var databases = 0
        /// Read-only modules, which a wipe leaves.
        var modules = 0
        /// Items whose owner can't be told.
        var unplaced = 0

        var paths: [String] { documents + backups + notMoved }
        /// Whether anything that stays can hold some of the person's writing.
        var keepsPersonal: Bool { databases + unplaced > 0 }
    }

    // MARK: Finding

    /// What a wipe committing now leaves. An item that can't be read or
    /// placed stays, and is only counted.
    @concurrent func find() async -> Found {
        var found = Found()
        let files = FileManager.default
        let documents = database.documentsURL
        // Before the sync claim these are the folders in use.
        if database.isSyncClaimed {
            found.documents = Self.copies(in: documents).filter {
                files.fileExists(atPath: documents.appendingPathComponent($0).path)
            }
        }
        for parent in Self.folders(in: documents) where parent == "Set Aside" || parent.hasPrefix("Set Aside ") {
            for name in Self.folders(in: documents.appendingPathComponent(parent)) {
                if PersonalConversionPreflight.kinds.contains(where: { LibraryConversion.isBackup(name, of: $0) }) {
                    found.backups.append("\(parent)/\(name)")
                } else if name.hasPrefix(database.fileURL.lastPathComponent + " ") {
                    found.databases += 1
                }
            }
            for kind in PersonalConversionPreflight.kinds {
                // Each folder here is one kind's.
                let place = "\(parent)/\(LibraryConversion.notMovedFolder)/\(kind.rawValue)"
                for name in Self.folders(in: documents.appendingPathComponent(place)) {
                    switch isPersonal(documents.appendingPathComponent("\(place)/\(name)"), kind: kind) {
                    case true?: found.notMoved.append("\(place)/\(name)")
                    case false?: found.modules += 1
                    case nil: found.unplaced += 1
                    }
                }
            }
        }
        return found
    }

    private static func copies(in documents: URL) -> [String] {
        let old = PhoneRoots(documents: documents, library: nil)
        return [
            old.documentStore.rootURL.lastPathComponent, old.reviewStore.directoryURL.lastPathComponent,
            LampSyncFolderLayout.noteMediaDirectory, LampSyncFolderLayout.devotionalMediaDirectory,
            LampSyncFolderLayout.FormatThree.writingMediaDirectory
        ]
    }

    /// Real folders only: a link there is the person's.
    private static func folders(in parent: URL) -> [String] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard (try? parent.resourceValues(forKeys: keys).isSymbolicLink) != true,
              let entries = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys))
        else { return [] }
        return entries.filter {
            let values = try? $0.resourceValues(forKeys: keys)
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }.map(\.lastPathComponent).sorted()
    }

    /// Whether an item that couldn't be moved is the person's own rather than
    /// a read-only module's, by the rows saved with it. Nil if they don't say.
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
        let known = saved.isEmpty ? try? database.read { try Row.fetchAll($0, sql: ruled, arguments: [kind.rawValue]) } : saved
        var editable: [LampExactID: Bool] = [:]
        for row in known ?? [] { editable[Self.id(row["id"])] = (row["is_editable"] as Int? ?? 0) != 0 }
        let collection = kind == .notes ? LampSyncLocalDeletion.notesCollectionID : WritingCollection.id
        let named = owners.isEmpty && !saved.isEmpty ? Set(editable.keys) : owners
        guard !named.isEmpty else { return nil }
        var answers = Set<Bool>()
        for owner in named {
            if owner == LampExactID(collection) { answers.insert(true) }
            else if let answer = editable[owner] { answers.insert(answer) }
            else { return nil }
        }
        return answers.count == 1 ? answers.first : nil
    }

    private static func id(_ bytes: Data) -> LampExactID { LampExactID(String(decoding: bytes, as: UTF8.self)) }

    // MARK: Remembering

    var remembered: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    /// Writes down what goes. Called with the wipe committed and its record
    /// still there, so a kill in between looks again.
    @MainActor func remember(_ found: Found) {
        Logger().notice("""
            WIPE LEFTOVERS going documents=\(found.documents.count) backups=\(found.backups.count) \
            notMoved=\(found.notMoved.count) staying databases=\(found.databases) modules=\(found.modules) \
            unplaced=\(found.unplaced)
            """)
        let kept = remembered
        let paths = kept + found.paths.filter { !kept.contains($0) }
        if !paths.isEmpty { defaults.set(paths, forKey: Self.key) }
        // Settings lists these as saved in Files. What must not be fetched or
        // deleted at a server is kept.
        guard var state = try? LibraryExceptions.load(defaults), !state.items.isEmpty || !state.changed.isEmpty else { return }
        let going = Set(found.notMoved)
        state.items.removeAll { Self.isListed($0, in: going) }
        if !found.backups.isEmpty { state.changed.subtract(PersonalConversionPreflight.kinds) }
        do { try state.save(defaults) } catch {
            Logger().error("Not moved list kept after a wipe (\(PhoneLibrary.errorCase(error), privacy: .public))")
        }
    }

    private static func isListed(_ item: LibraryExceptions.Item, in paths: Set<String>) -> Bool {
        let end = "/\(LibraryConversion.notMovedFolder)/\(item.kind.rawValue)/\(item.folder)"
        return paths.contains { $0.hasSuffix(end) }
    }

    // MARK: Removing

    /// Removes what is written down, and crosses off what went.
    @concurrent func remove() async {
        let paths = remembered
        guard !paths.isEmpty else { return }
        let live = database.isSyncClaimed ? [] : Set(Self.copies(in: database.documentsURL))
        // A later move that saved the same item again counts on this one.
        let listed = (try? LibraryExceptions.load(defaults).items) ?? []
        var removed = Set<String>(), failed = 0
        for path in paths {
            if live.contains(path) || listed.contains(where: { Self.isListed($0, in: [path]) }) {
                removed.insert(path)
                continue
            }
            let url = database.documentsURL.appendingPathComponent(path)
            do {
                #if DEBUG
                try Self.removing?(url)
                #endif
                try FileManager.default.removeItem(at: url)
                removed.insert(path)
            } catch CocoaError.fileNoSuchFile {
                removed.insert(path)
            } catch {
                failed += 1
                Logger().error("Wipe leftover kept (\(PhoneLibrary.errorCase(error), privacy: .public))")
            }
        }
        // Another wipe can have added to the list meanwhile.
        await crossOff(removed)
        Logger().notice("WIPE LEFTOVERS removed=\(removed.count) left=\(failed)")
    }

    @MainActor private func crossOff(_ paths: Set<String>) {
        let left = remembered.filter { !paths.contains($0) }
        if left.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(left, forKey: Self.key) }
    }

    // MARK: Asking

    /// What the person is told before a wipe.
    static func warning(leaving backend: SyncBackend, keepsPersonal: Bool) -> String {
        var text = "This permanently deletes your notes, writing and highlights from this device, "
            + "along with the backups Lamp made of them here. "
        text += backend.usesRemoteStorage
            ? "What’s already on \(backend.displayName) and anything you’ve exported stay."
            : "Anything you’ve exported stays."
        if keepsPersonal {
            text += "\n\nSome older copies hold modules too, or can’t be told apart. "
                + "Those stay in Files, under Lamp › Set Aside, until you delete them."
        }
        return text + "\n\nThis can’t be undone."
    }
}

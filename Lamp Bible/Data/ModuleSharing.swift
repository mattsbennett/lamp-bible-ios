import Foundation
import GRDB
import LampCore
import LampModuleKit
import UIKit

/// A module from the library made into a `.lamp` someone else can import.
///
/// The phone keeps no file for a module it only reads: its rows are in the
/// phone's own database. So the library's copy is fetched, and the pictures
/// of a book or commentary, which the library keeps beside the module rather
/// than in it, are fetched with it and put back in, as the Mac's export with
/// media does. Both come from the library, never this device's cache, whose
/// pictures can't be shown to be that copy's: what is shared is what a new
/// device would install from the library, and an import here or on a Mac
/// takes it with its pictures.
enum ModuleSharing {
    enum Failure: LocalizedError, Equatable {
        case noLibrary
        case notInLibrary(String)
        case notThisModule(String)

        var errorDescription: String? {
            switch self {
            case .noLibrary:
                "Sharing a module uses your synced library. Set up sync in Settings, then try again."
            case .notInLibrary(let name):
                "\(name) isn't in your library. Sync, then try again. If it still isn't, import its file again while sync is on."
            case .notThisModule(let name):
                "The library's copy of \(name) is a different module. Sync, then try again."
            }
        }
    }

    /// The kinds shared: the modules someone installs, which the phone
    /// holds without a file. A collection of one's own writing is not one.
    static func canShare(_ type: ModuleType) -> Bool {
        [.translation, .dictionary, .commentary, .book].contains(type)
    }

    /// A prepared file, in a folder of its own to remove once it is sent.
    struct Prepared {
        let file: URL
        let folder: URL
        /// The pictures and recordings put back in, for a book or commentary
        /// whose library holds any.
        let media: LampModuleMediaExport?
    }

    /// Prepares `module`, an installed module of a kind `canShare` takes,
    /// from the library at `storage`. Reads this device's database and
    /// files, so never on the main thread.
    @concurrent nonisolated static func prepare(
        moduleID: String, type: ModuleType, name: String, storage: ModuleStorage?
    ) async throws -> Prepared {
        guard let endpoint = libraryEndpoint(for: storage) else { throw Failure.noLibrary }
        let database = ModuleDatabase.shared
        let fileName: String? = type == .translation
            ? try database.getAllTranslations(bundledOnly: false).first { $0.id == moduleID }?.filePath
            : try database.getModule(id: moduleID)?.filePath
        let held = fileName.flatMap { $0.isEmpty ? nil : $0 } ?? "\(moduleID).lamp"
        // Only a file this device's sync took in or sent from this library:
        // after a switch to another server, a file there of the same name
        // may be another module's.
        let records = try database.libraryRecords(source: endpoint.librarySource)
        let recorded = records.sources[endpoint.librarySource]?.files ?? [:]
        guard let path = recordedPath("\(type.libraryFolder)/\(held)", among: Array(recorded.keys)) else {
            throw Failure.notInLibrary(name)
        }
        return try await write(
            moduleID: moduleID, type: type, name: name, libraryPath: path, from: endpoint,
            into: FileManager.default.temporaryDirectory
        )
    }

    /// The path sync recorded for the module this device holds as `path`:
    /// that one, or else the one spelled the same but for case, which a
    /// server that keeps case may hold (`Books/study.LAMP`) while this
    /// device names the file it took in by its own spelling. Nil when there
    /// is none, or more than one and so no telling which.
    nonisolated static func recordedPath(_ path: String, among recorded: [String]) -> String? {
        if recorded.contains(where: { $0.utf8.elementsEqual(path.utf8) }) { return path }
        let spelled = recorded.filter { $0.caseInsensitiveCompare(path) == .orderedSame }
        return spelled.count == 1 ? spelled[0] : nil
    }


    /// Fetches the module at `libraryPath` from `store`, checks that it is
    /// `moduleID` of `type`, and writes it to a new folder in `folder`; a
    /// book or commentary with the pictures the library keeps for it put
    /// in. A copy that carries its media already, as one a phone took in
    /// before a Mac republished it without, goes as it is. The file is
    /// named by the module's ID, which an import of any version takes it
    /// under. A failure, or a cancellation, leaves nothing behind.
    @concurrent nonisolated static func write(
        moduleID: String,
        type: ModuleType,
        name: String,
        libraryPath: String,
        from store: any LampSyncRemoteStore,
        into folder: URL
    ) async throws -> Prepared {
        let fileManager = FileManager.default
        // Named so the launch sweep (`TemporaryFileSweeper`) removes one an
        // app killed while sharing left.
        let scratch = folder.appendingPathComponent("lamp-share-\(UUID().uuidString)", isDirectory: true)
        let output = scratch.appendingPathComponent("out", isDirectory: true)
        try fileManager.createDirectory(at: output, withIntermediateDirectories: true)
        do {
            let downloaded = scratch.appendingPathComponent("library.lamp")
            guard try await store.read(path: libraryPath, into: downloaded) != nil else {
                throw Failure.notInLibrary(name)
            }
            try Task.checkCancellation()

            let unpacked = scratch.appendingPathComponent("module.sqlite")
            try LampZlib.decompress(
                fileAt: downloaded, to: unpacked, maximumBytes: ModuleDocument.maximumExpandedBytes
            )
            let found = try LampPortableModuleInspector.inspect(databaseAt: unpacked)
            guard found.kind == type, found.id.utf8.elementsEqual(moduleID.utf8) else {
                throw Failure.notThisModule(name)
            }
            try Task.checkCancellation()

            let shared = output.appendingPathComponent("\(moduleID).lamp")
            if type == .book || type == .commentary, try !carriesMedia(unpacked) {
                let folders = LampBookMediaFiles.cacheFolders(
                    cacheRootURL: scratch.appendingPathComponent("media", isDirectory: true),
                    moduleID: moduleID, kind: type == .book ? .book : .commentary, otherModulesOfKind: []
                )
                // One the export refuses (a module not in UTF-8, say) goes
                // as the library holds it, without its pictures.
                let paths: [String]
                do {
                    paths = try LampModuleMedia.carriablePaths(databaseAt: unpacked, moduleID: moduleID, kind: type)
                } catch is LampModuleMedia.ExportError {
                    paths = []
                }
                try await fetchMedia(paths, moduleID: moduleID, type: type, from: store, into: folders)
                let count = paths.isEmpty ? LampModuleMediaExport() : try LampModuleMedia.countCarried(
                    databaseAt: unpacked, moduleID: moduleID, kind: type, folders: folders
                )
                try? fileManager.removeItem(at: unpacked)
                // More than an import takes goes as the library holds it.
                if count.files > 0, count.isWithinLimits {
                    let carried = try LampModuleMedia.writeCarryingMedia(moduleAt: downloaded, to: shared) { id, kind in
                        guard id.utf8.elementsEqual(moduleID.utf8), kind == type else {
                            throw Failure.notThisModule(name)
                        }
                        return folders
                    }
                    try? fileManager.removeItem(at: downloaded)
                    try Task.checkCancellation()
                    return Prepared(file: shared, folder: scratch, media: carried)
                }
            }
            try? fileManager.removeItem(at: unpacked)
            try fileManager.moveItem(at: downloaded, to: shared)
            return Prepared(file: shared, folder: scratch, media: nil)
        } catch {
            try? fileManager.removeItem(at: scratch)
            throw error
        }
    }

    /// Fetches the pictures and recordings `paths` names for the module, each
    /// from where the library keeps it, by its exact path, to where
    /// `folders` reads it by core's rules for where each goes
    /// (`installURL`), as a sync pass takes them. Only the files named: one
    /// the library holds beside it that the module doesn't name is never
    /// read. One the library lacks is left out, and counted as missing, as
    /// is a commentary's the library holds only under another spelling.
    nonisolated private static func fetchMedia(
        _ paths: [String], moduleID: String, type: ModuleType, from store: any LampSyncRemoteStore,
        into folders: LampBookMediaFiles.Folders
    ) async throws {
        let ids = LampBookMediaFiles.CommentaryIDs(commentaries: [moduleID], remotePaths: [String]())
        // A commentary's pictures only under their own spelling, as its sync
        // takes them: on a store that ignores case, `plate.jpg` would read
        // as `Plate.jpg`, and another commentary's folder as this one's.
        guard !paths.isEmpty else { return }
        var spelled: Set<[UInt8]>?
        if type == .commentary {
            let top = LampSyncFolderLayout.commentaryMediaDirectory
            let folders = try await store.list(directory: top) ?? []
            spelled = folders.contains(where: { $0.isDirectory && $0.name.utf8.elementsEqual(moduleID.utf8) })
                ? Set((try await store.list(directory: "\(top)/\(moduleID)") ?? [])
                    .filter { !$0.isDirectory }.map { Array($0.name.utf8) })
                : []
        }
        for path in paths {
            try Task.checkCancellation()
            if let spelled, !spelled.contains(Array(path.utf8)) { continue }
            let remote = type == .book
                ? try? LampSyncFolderLayout.bookMediaPath(moduleID: moduleID, path: path)
                : try? LampSyncFolderLayout.commentaryMediaPath(moduleID: moduleID, filename: path)
            guard let remote else { continue }
            let place = type == .book
                ? LampBookMediaFiles.installURL(forRemotePath: remote, folders: { _ in folders })
                : LampBookMediaFiles.installURL(
                    forCommentaryRemotePath: remote, ids: ids, folders: { _, _ in folders }
                )
            guard let place else { continue }
            try FileManager.default.createDirectory(
                at: place.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            // A picture that can't be read (a folder in its place, a copy in
            // conflict) is left out and counted missing; the module still goes.
            do {
                _ = try await store.read(path: remote, into: place)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: place)
            }
        }
    }

    /// Whether the unpacked module carries its media in it still, as one a
    /// phone took in before a Mac republished it without does.
    nonisolated private static func carriesMedia(_ database: URL) throws -> Bool {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: database.path, configuration: configuration)
        defer { try? queue.close() }
        return try queue.read { try $0.tableExists("module_media") }
    }
}

/// Shares a module from wherever its row is, a sheet included: a waiting
/// alert while it is fetched, which cancels it, then the system's share
/// sheet (Messages, AirDrop, Mail), and the file removed once it has gone.
@MainActor
enum ModuleSharePresenter {
    static func share(moduleID: String, type: ModuleType, name: String) {
        guard let presenter = topViewController() else { return }
        let waiting = UIAlertController(title: "Preparing \(name)…", message: nil, preferredStyle: .alert)
        var work: Task<Void, Never>?
        waiting.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in work?.cancel() })
        presenter.present(waiting, animated: true)

        work = Task {
            let result: Result<ModuleSharing.Prepared, Error>
            do {
                let storage = ModuleSyncManager.shared.getStorage()
                result = .success(try await ModuleSharing.prepare(
                    moduleID: moduleID, type: type, name: name, storage: storage
                ))
            } catch {
                result = .failure(error)
            }
            // Cancelled: the alert went with the tap, and the file is unwanted.
            if Task.isCancelled {
                if case .success(let prepared) = result { try? FileManager.default.removeItem(at: prepared.folder) }
                return
            }
            await withCheckedContinuation { done in waiting.dismiss(animated: true) { done.resume() } }
            switch result {
            case .success(let prepared):
                present(prepared, from: presenter)
            case .failure(let error) where error is CancellationError:
                break
            case .failure(let error):
                let alert = UIAlertController(
                    title: "Couldn't Share \(name)", message: error.localizedDescription, preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                presenter.present(alert, animated: true)
            }
        }
    }

    private static func present(_ prepared: ModuleSharing.Prepared, from presenter: UIViewController) {
        let sheet = UIActivityViewController(activityItems: [prepared.file], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: prepared.folder)
        }
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }

    /// The controller on top, so the sheets open over whatever sheet the
    /// row is in.
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first,
              var top = window.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

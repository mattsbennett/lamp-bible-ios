//
//  ICloudModuleStorage.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-30.
//

import CryptoKit
import Foundation
import LampModuleKit

class ICloudModuleStorage: ModuleStorage {
    static let shared = ICloudModuleStorage()

    private let containerIdentifier = "iCloud.com.neus.lamp-bible"
    private let fileManager: FileManager
    private let documentsURLOverride: URL?
    private let defaults: UserDefaults
    private let downloadItem: (URL) throws -> Void

    init(
        documentsURL: URL? = nil,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard,
        downloadItem: ((URL) throws -> Void)? = nil
    ) {
        self.defaults = defaults
        documentsURLOverride = documentsURL
        self.fileManager = fileManager
        self.downloadItem = downloadItem ?? {
            try fileManager.startDownloadingUbiquitousItem(at: $0)
        }
    }

    private static func canonicalModuleFilename(_ name: String) -> String? {
        name.unicodeScalars.first == "." ? filenameForPlaceholder(name) : name
    }

    /// A leading mark in the real name joins the placeholder's dot into
    /// one Character. Strip only the bytes iCloud added.
    static func filenameForPlaceholder(_ name: String) -> String? {
        let suffix = ".icloud"
        guard let file = LampPath.removingPrefix(".", from: name),
              LampPath.hasSuffix(suffix, in: file), file.utf8.count > suffix.utf8.count else { return nil }
        return String(decoding: file.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
    }

    private func placeholderURL(for fileURL: URL) -> URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).icloud")
    }

    private func downloadIfPlaceholder(at fileURL: URL) async throws {
        if fileManager.fileExists(atPath: fileURL.path) { return }
        guard fileManager.fileExists(atPath: placeholderURL(for: fileURL).path) else {
            throw ModuleStorageError.fileNotFound(fileURL.lastPathComponent)
        }
        try downloadItem(fileURL)
        for _ in 0..<60 {
            if fileManager.fileExists(atPath: fileURL.path) { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw ModuleStorageError.notAvailable
    }

    private func ensureNoUnresolvedVersions(at url: URL) throws {
        if NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty == false {
            throw ModuleStorageError.unresolvedVersions
        }
    }

    private func coordinatedRead(at fileURL: URL) throws -> Data {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordinationError) { url in
            result = Result {
                try ensureNoUnresolvedVersions(at: url)
                return try Data(contentsOf: url)
            }
        }
        if let result { return try result.get() }
        throw (coordinationError as Error?) ?? ModuleStorageError.fileCoordinationFailed
    }

    // MARK: - Container Access

    private var containerURL: URL? {
        fileManager.url(forUbiquityContainerIdentifier: containerIdentifier)
    }

    private var documentsURL: URL? {
        if let documentsURLOverride { return documentsURLOverride }
        guard let container = containerURL else { return nil }
        return container.appendingPathComponent("Documents")
    }

    static let identityNotesKey = "ICloudIdentity.notes.v1"

    /// Notes on this device whether iCloud's token stays the same across
    /// launches and updates, as only then can it name an account. Each
    /// install has a folder of its own, where a build number can repeat.
    /// Nothing reads the notes here. They keep part of a digest, never the
    /// token.
    static func noteIdentity(
        _ token: Any? = FileManager.default.ubiquityIdentityToken,
        install: String = Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent,
        in defaults: UserDefaults = .standard
    ) {
        let name = accountName(token) ?? (token == nil ? "none" : "unreadable")
        var notes = defaults.array(forKey: identityNotesKey) as? [[String: String]] ?? []
        if let last = notes.last, last["token"] == name, last["install"] == install {
            notes[notes.count - 1]["launches"] = String((Int(last["launches"] ?? "") ?? 0) + 1)
        } else {
            notes.append(["token": name, "install": install, "launches": "1", "since": Date().formatted(.iso8601)])
        }
        defaults.set(Array(notes.suffix(20)), forKey: identityNotesKey)
    }

    /// Part of a digest of iCloud's token, never the token: enough to tell
    /// one account from the next. Nil signed out, or where it can't be read.
    private static func accountName(_ token: Any?) -> String? {
        let bytes = token.flatMap { token in
            token as? Data ?? (try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false))
        }
        return bytes.map { SHA256.hash(data: $0).prefix(8).map { String(format: "%02x", $0) }.joined() }
    }

    /// The account last synced with, to tell it from another.
    static let syncedAccountKey = "ICloudIdentity.synced.v1"

    /// Makes Lamp's folder in iCloud Drive where it isn't there, as iCloud
    /// Drive is chosen in Settings. A pass that finds it missing doesn't: the
    /// same account's can be on its way back. Choosing iCloud Drive again is
    /// how the person says it isn't.
    func makeLibraryFolder() throws { _ = try libraryEndpoint()?.makingRoot() }

    /// Inspect existing iCloud content without creating directories or files.
    func probeExistingContent() -> ICloudContentState {
        guard fileManager.ubiquityIdentityToken != nil else {
            return .unavailable
        }
        guard let documentsURL else {
            return .unavailable
        }
        return Self.inspectExistingContent(
            documentsURL: documentsURL,
            fileManager: fileManager
        )
    }

    static func inspectExistingContent(
        documentsURL: URL,
        fileManager: FileManager = .default
    ) -> ICloudContentState {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: documentsURL.path, isDirectory: &isDirectory) else {
            return .empty
        }
        guard isDirectory.boolValue else {
            return .unavailable
        }

        let userSettingsNames = [
            "user-settings.db",
            ".user-settings.db.icloud"
        ]
        let userDataURL = documentsURL.appendingPathComponent("UserData")
        if userSettingsNames.contains(where: {
            fileManager.fileExists(atPath: userDataURL.appendingPathComponent($0).path)
        }) {
            return .hasContent
        }

        let moduleDirectories = [
            "Translations",
            "Dictionaries",
            "Commentaries",
            // Writing's folder by both names: before bundle format 4 and after.
            "Devotionals",
            "Writing",
            "Notes",
            "Plans",
            "Highlights",
            "Quizzes"
        ]

        for directoryName in moduleDirectories {
            let directoryURL = documentsURL.appendingPathComponent(directoryName)
            guard fileManager.fileExists(atPath: directoryURL.path) else {
                continue
            }

            let contents: [URL]
            do {
                contents = try fileManager.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: []
                )
            } catch {
                return .unavailable
            }

            if contents.contains(where: isMeaningfulModuleFile) {
                return .hasContent
            }
        }

        return .empty
    }

    private static func isMeaningfulModuleFile(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return false
        }

        // A hidden module still counts as existing content, even though
        // only a placeholder is listed under another name.
        let name = url.lastPathComponent.lowercased()
        let fileName = canonicalModuleFilename(name) ?? name
        return LampPath.hasSuffix(".json", in: fileName)
            || LampPath.hasSuffix(".db", in: fileName)
            || LampPath.hasSuffix(".db.zlib", in: fileName)
            || LampPath.hasSuffix(".lamp", in: fileName)
    }

    func directoryURL(for type: ModuleType) -> URL? {
        guard let docs = documentsURL else { return nil }
        return docs.appendingPathComponent(directoryName(for: type))
    }

    // MARK: - Availability Check

    func isAvailable() async -> Bool {
        guard fileManager.ubiquityIdentityToken != nil else { return false }
        guard let container = containerURL else { return false }
        return fileManager.fileExists(atPath: container.path)
    }

    // MARK: - Directory Management

    // MARK: - List Module Files

    // MARK: - Read Module File

    // MARK: - Write Module File

    // MARK: - Delete Module File

    // MARK: - File Hash

    // MARK: - Modification Date

    // MARK: - Sync Status

    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus {
        guard let dirURL = directoryURL(for: type) else {
            return .notAvailable
        }

        let fileURL = dirURL.appendingPathComponent(fileName)

        guard fileManager.fileExists(atPath: fileURL.path) else {
            return .notAvailable
        }

        var url = fileURL
        try? url.removeAllCachedResourceValues()

        do {
            let resourceValues = try url.resourceValues(forKeys: [
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey
            ])

            if resourceValues.ubiquitousItemIsUploaded == true {
                return .synced
            } else if resourceValues.ubiquitousItemIsUploading == true {
                return .syncing
            } else {
                return .notSynced
            }
        } catch {
            return .notAvailable
        }
    }

    // MARK: - Change Token

    // MARK: - Generic File Access

    func readFile(path: String) async throws -> Data {
        guard let docsURL = documentsURL else {
            throw ModuleStorageError.notAvailable
        }

        let fileURL = docsURL.appendingPathComponent(path)

        try await downloadIfPlaceholder(at: fileURL)

        return try coordinatedRead(at: fileURL)
    }

    /// Placeholders are listed under their real name and downloaded here, so a
    /// caller that reads what it lists never races the download.
    func listFiles(path: String) async throws -> [StoredFileListing] {
        guard let docsURL = documentsURL else {
            throw ModuleStorageError.notAvailable
        }

        let directoryURL = docsURL.appendingPathComponent(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return [] }

        let contents = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: []
        )

        var listings: [StoredFileListing] = []
        var listedNames = Set<String>()
        for itemURL in contents {
            guard try itemURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  let fileName = Self.canonicalModuleFilename(itemURL.lastPathComponent),
                  listedNames.insert(fileName).inserted else { continue }

            let fileURL = directoryURL.appendingPathComponent(fileName)
            try await downloadIfPlaceholder(at: fileURL)
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            listings.append(StoredFileListing(
                name: fileName,
                modificationDate: values?.contentModificationDate,
                size: values?.fileSize.map(Int64.init)
            ))
        }
        return listings
    }

}

// MARK: - Design B

extension ICloudModuleStorage {
    /// This storage's iCloud Documents as a library endpoint, or nil while
    /// iCloud is unavailable. Resolving the container can block, so call it
    /// off the main thread.
    func libraryEndpoint() -> ICloudLibraryStorage? {
        documentsURL.map {
            ICloudLibraryStorage(
                store: LampSyncDirectoryStore(root: $0), account: Self.accountName(fileManager.ubiquityIdentityToken),
                defaults: defaults
            )
        }
    }
}

/// iCloud Drive for the library pass: core's folder store over the app's
/// iCloud Documents. Evicted files, coordinated access and unresolved
/// versions are handled there, the same on the phone and the Mac.
struct ICloudLibraryStorage: LibraryEndpoint, LampSyncVersionedStore, LampSyncRootedStore {
    private(set) var store: LampSyncDirectoryStore
    /// The account signed in, and where the one last synced with is kept.
    var account: String?
    var defaults = UserDefaults.standard

    /// The same whether or not the container can be reached now, so what
    /// was recorded here is still found while signed out.
    static let librarySource = "icloud:iCloud.com.neus.lamp-bible"
    var librarySource: String { Self.librarySource }

    /// Signed out of iCloud Drive and in again, the container can be without
    /// its Documents for a time. Core asks for this where the phone has synced
    /// here before, so a pass then stops and doesn't start a new library.
    ///
    /// Signed in to another account it hasn't synced there: that account's is
    /// made, as in any first sync. Apple gives each account a token of its
    /// own, and nothing that tells a folder deleted from one on its way back,
    /// so where the account is the same or isn't known, the pass stops.
    func requiringRoot() -> Self {
        var storage = self
        if isAnotherAccount, let made = try? store.makingRoot() {
            storage.store = made
        } else {
            storage.store = store.requiringRoot()
        }
        storage.noteAccount()
        return storage
    }

    func makingRoot() throws -> Self {
        var storage = self
        storage.store = try store.makingRoot()
        storage.noteAccount()
        return storage
    }

    private var isAnotherAccount: Bool {
        guard let account, let last = defaults.string(forKey: ICloudModuleStorage.syncedAccountKey) else { return false }
        return account != last
    }

    /// Only with its folder there: a missing one is still the last account's
    /// to bring back.
    private func noteAccount() {
        guard let account, FileManager.default.fileExists(atPath: store.root.path) else { return }
        defaults.set(account, forKey: ICloudModuleStorage.syncedAccountKey)
    }

    /// Core speaks of a folder and its disk. Here it's iCloud's, and choosing
    /// it again is done in Settings.
    static func inThisAppsWords(_ error: any Error) -> any Error {
        if case LampSyncDirectoryStore.StoreError.missingRoot = error { return FolderMissing() }
        return error
    }

    struct FolderMissing: LocalizedError {
        var errorDescription: String? {
            "Lamp’s folder in iCloud Drive can’t be found. iCloud may still be bringing it back, so sync again later. If it was deleted, switch to Local Only in Settings and then back to iCloud Drive, tapping Migrate both times. That sends your library there."
        }
    }

    // MARK: Remote store

    /// Installed only on the pass's copy, to confirm comparison seeds
    /// against the same listing core planned from.
    var onListing: (@Sendable ([LampSyncRemoteEntry]) -> Void)? = nil

    func list(directory: String) async throws -> [LampSyncRemoteEntry]? {
        let items = try await store.list(directory: directory)
        if let items { onListing?(items) }
        return items
    }
    func read(path: String) async throws -> LampSyncRemoteFile? { try await store.read(path: path) }
    func read(path: String, into url: URL) async throws -> LampSyncDownloadedFile? {
        try await store.read(path: path, into: url)
    }
    func revision(path: String) async throws -> String? { try await store.revision(path: path) }
    func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
        try await store.write(data, to: path, condition: condition)
    }
    func write(fileAt url: URL, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
        try await store.write(fileAt: url, to: path, condition: condition)
    }
    func delete(path: String, condition: LampSyncWriteCondition) async throws {
        try await store.delete(path: path, condition: condition)
    }

    // MARK: Versions iCloud kept beside a file instead of refusing a write

    func readWithVersions(
        path: String, into destination: URL
    ) async throws -> (current: LampSyncDownloadedFile?, versions: [LampSyncDownloadedFile]) {
        try await store.readWithVersions(path: path, into: destination)
    }
    func resolveVersions(
        of path: String, writing data: Data, ifRevision revision: String, resolving versions: Set<String>
    ) async throws -> String {
        try await store.resolveVersions(of: path, writing: data, ifRevision: revision, resolving: versions)
    }
    func hasVersions(path: String) async throws -> Bool { try await store.hasVersions(path: path) }

    // MARK: Module storage, as the importers read it

    func isAvailable() async -> Bool { FileManager.default.fileExists(atPath: store.root.path) }

    func readFile(path: String) async throws -> Data {
        guard let file = try await store.read(path: path) else { throw ModuleStorageError.fileNotFound(path) }
        return file.data
    }
    /// Dated by the copy read: core copies the file out under coordination,
    /// and a copy keeps its source's date. The listing's date was taken
    /// before, of a file that may since have changed, or was a placeholder
    /// with no date of its own.
    func readDatedFile(path: String, listed: Date?) async throws -> DatedFile {
        // In a scratch folder of the launch sweep's naming, dated now: the
        // copy inside keeps its source's older date, which the sweep would
        // take for a leftover while it's being read.
        let staging = LampSyncScratchFile.url()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let scratch = staging.appendingPathComponent("file")
        guard let file = try await store.read(path: path, into: scratch),
              let date = try file.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { throw ModuleStorageError.fileNotFound(path) }
        return DatedFile(data: try Data(contentsOf: file.url), modifiedAt: date)
    }

    func listFiles(path: String) async throws -> [StoredFileListing] {
        (try await store.list(directory: path) ?? [])
            .filter { !$0.isDirectory }
            .map { entry in
                // Core's folder listing leaves dates and sizes out. Read off a
                // file that's here, so the deck pull needn't fetch an unchanged
                // video to learn it's unchanged; an evicted one has only its
                // placeholder, and is fetched as before.
                let values = entry.modifiedAt == nil
                    ? try? store.root.appendingPathComponent(entry.path)
                        .resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
                    : nil
                let here = values?.isRegularFile == true
                return StoredFileListing(
                    name: entry.name,
                    modificationDate: entry.modifiedAt ?? (here ? values?.contentModificationDate : nil),
                    size: entry.size ?? (here ? values?.fileSize.map(Int64.init) : nil)
                )
            }
    }
    func directoryURL(for type: ModuleType) -> URL? {
        store.root.appendingPathComponent(directoryName(for: type), isDirectory: true)
    }
    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus { .notAvailable }
}

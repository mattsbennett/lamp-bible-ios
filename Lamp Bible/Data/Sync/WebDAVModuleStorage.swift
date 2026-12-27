//
//  WebDAVModuleStorage.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-17.
//

import Foundation
import LampCore
import LampModuleKit

// MARK: - WebDAV Server

/// A server's address and its sign-in, kept as one: what was tested is what
/// is shown and switched to.
struct WebDAVServer: Equatable {
    var url = ""
    var username = ""
    /// Empty for none.
    var password = ""

    var signInName: String? { username.isEmpty ? nil : username }

    var storage: WebDAVModuleStorage? {
        URL(string: url).map {
            WebDAVModuleStorage(baseURL: $0, username: signInName, password: password.isEmpty ? nil : password)
        }
    }
}

/// How a change of provider ended, where it didn't throw.
enum BackendSwitch: Equatable {
    /// Switched already, as another window can have done. Nothing here changed.
    case alreadyInUse
    case localOnly
    /// The first pass at the new provider, which may not have synced.
    case firstPass(LibrarySyncPass.Outcome)
    /// Switched, and then the first pass there failed, with why.
    case firstPassFailed(String)
}

/// What the last screen of a switch says, all of it fixed as the switch
/// ended. Another window can have switched or wiped since.
struct SwitchEnding {
    /// Nil where it threw: the provider wasn't changed, or its wipe is
    /// unfinished.
    var how: BackendSwitch?
    var result = MigrationResult()
    /// How far the move to the new sync had got, where one is due.
    var move: MoveProgress?
    /// Whether this switch's wipe left older copies it meant to remove.
    var copiesLeft = false
    /// Whether sync is off until a wipe has finished, as the error says.
    var wipeUnfinished = false
}

// MARK: - WebDAV Module Storage

/// ModuleStorage implementation for WebDAV servers (Nextcloud, ownCloud, etc.)
class WebDAVModuleStorage: ModuleStorage, LampSyncRemoteStore {
    private let client: WebDAVClient
    let syncSourceIdentifier: String

    /// Initialize with WebDAV client
    /// - Parameters:
    ///   - baseURL: The WebDAV server base URL (module folders are created directly here)
    ///   - username: Username for authentication
    ///   - password: Password for authentication
    init(baseURL: URL, username: String?, password: String?) {
        self.client = WebDAVClient(baseURL: baseURL, username: username, password: password)
        self.syncSourceIdentifier = Self.sourceIdentifier(baseURL: baseURL, username: username)
    }

    static func sourceIdentifier(baseURL: URL, username: String?) -> String {
        "webdav:\(baseURL.absoluteString)|\(username ?? "")"
    }

    // MARK: - ModuleStorage Protocol

    func isAvailable() async -> Bool {
        do {
            return try await client.testConnection()
        } catch {
            print("[WebDAV] Connection test failed: \(error)")
            return false
        }
    }

    func directoryURL(for type: ModuleType) -> URL? {
        return client.baseURL
            .appendingPathComponent(directoryName(for: type))
    }

    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus {
        let filePath = "\(directoryName(for: type))/\(fileName)"

        do {
            let exists = try await client.exists(filePath)
            return exists ? .synced : .notSynced
        } catch {
            return .notAvailable
        }
    }

    // MARK: - Change Token

    // MARK: - Generic File Access

    func readFile(path: String) async throws -> Data {
        do {
            return try await client.download(path)
        } catch WebDAVError.notFound {
            throw ModuleStorageError.fileNotFound(path)
        } catch {
            throw error
        }
    }

    func read(path: String) async throws -> LampSyncRemoteFile? {
        try await client.read(path: path)
    }

    /// Straight to disk. The archive is the whole library, and holding its
    /// body in memory beside the decoded entries is what iOS stopped the app
    /// for, three times in ten minutes.
    func read(path: String, into url: URL) async throws -> LampSyncDownloadedFile? {
        try await client.read(path: path, into: url)
    }

    /// The start of a file, by a ranged GET: enough to tell a Mac's archive
    /// from a phone's without downloading a library to learn it.
    func readPrefix(path: String, count: Int) async throws -> LampSyncRemoteFile? {
        try await client.readPrefix(path: path, count: count)
    }

    func list(directory: String) async throws -> [LampSyncRemoteEntry]? {
        try await client.list(directory: directory)
    }

    func listFiles(path: String) async throws -> [StoredFileListing] {
        guard let entries = try await client.list(directory: path) else { return [] }
        return entries
            .filter { !$0.isDirectory }
            .map { StoredFileListing(name: $0.name, modificationDate: $0.modifiedAt, size: $0.size) }
    }

    func revision(path: String) async throws -> String? {
        try await client.revision(path: path)
    }

    func write(
        _ data: Data,
        to path: String,
        condition: LampSyncWriteCondition
    ) async throws -> String? {
        try await ensureParentDirectories(for: path)
        return try await inCoreTerms { try await client.write(data, to: path, condition: condition) }
    }

    /// Core decides what a refused write means (`LampSyncConditionalWrite
    /// .isRefusal`): another device wrote first, so re-read and try again.
    /// The client reports a refusal in its own error type, which core does not
    /// know, and a settings bundle update met with one failed outright
    /// instead of retrying. So a refusal leaves this store in core's terms.
    private func inCoreTerms<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch WebDAVError.preconditionFailed {
            throw LampWebDAVStorage.StorageError.preconditionFailed
        }
    }

    /// Reaps a tombstoned file, only while it is still the copy that was
    /// deleted: one put back since is a refusal, and stays.
    func delete(path: String, condition: LampSyncWriteCondition) async throws {
        try await inCoreTerms { try await client.delete(path: path, condition: condition) }
    }

    /// Sent from disk, for the same reason.
    func write(
        fileAt url: URL,
        to path: String,
        condition: LampSyncWriteCondition
    ) async throws -> String? {
        try await ensureParentDirectories(for: path)
        return try await inCoreTerms { try await client.write(fileAt: url, to: path, condition: condition) }
    }

    private func ensureParentDirectories(for path: String) async throws {
        _ = try await LampSyncRemoteDirectories.prepareParents(for: path) { directory in
            do {
                try await client.createDirectory(directory)
            } catch WebDAVError.httpError(405, _) {
                // Directory exists on servers that reject a repeated MKCOL.
            } catch WebDAVError.conflict {
                // Continue to the write; some servers report this for an
                // existing directory, and the write checks the actual result.
            } catch {
                // A directory may already exist even if MKCOL is unsupported.
                print("[WebDAV] Could not create directory \(directory): \(error)")
            }
        }
    }

    // MARK: - Helpers

    /// Extract module ID from filename (remove extension)
}

// MARK: - Keychain Helper

/// A WebDAV password and the server it was given for
/// (`LampSyncAccount.server(at:)`), kept in one Keychain item so that neither
/// can be mistaken for another's.
struct KeptWebDAVPassword: Equatable {
    var password: String
    /// Empty where the address had none, and nil for one kept before Lamp
    /// noted servers: that one is for the address saved beside it.
    var server: String?

    /// The password, if the server at the address saved in settings is the
    /// one it's for.
    func password(forSavedAddress address: String) -> String? {
        guard let here = LampSyncAccount.server(at: address) else { return nil }
        return (server ?? here) == here ? password : nil
    }
}

/// The WebDAV password in the Keychain. A test gives a service of its own.
struct WebDAVKeychain {
    var service = "com.lampbible.webdav"

    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "webdav_password",
        ]
    }

    /// Keeps the password while `saveAddress` saves the address it's for, and
    /// puts back the one that was here if the address can't be saved.
    func save(
        _ password: String, forServerAt address: String?, insteadOf savedAddress: String?,
        saveAddress: () throws -> Void
    ) throws {
        let previous = read()
        try save(password, forServerAt: address)
        do { try saveAddress() } catch {
            // One that named no server was for the address saved beside it.
            try? write(previous?.password ?? "", for: previous?.server ?? Self.server(at: savedAddress))
            throw error
        }
    }

    /// An empty password is none: the stored one is removed.
    func save(_ password: String, forServerAt address: String?) throws {
        try write(password, for: Self.server(at: address))
    }

    private static func server(at address: String?) -> String { address.flatMap(LampSyncAccount.server) ?? "" }

    private func write(_ password: String, for server: String) throws {
        guard !password.isEmpty else {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.deleteFailed(status)
            }
            return
        }
        // In place, so that the last password stays where this one can't be stored.
        let value: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrGeneric as String: Data(server.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.saveFailed(status) }
    }

    func read() -> KeptWebDAVPassword? {
        let query = item.merging([
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { $1 }
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let found = result as? [String: Any],
              let password = (found[kSecValueData as String] as? Data).flatMap({ String(data: $0, encoding: .utf8) })
        else { return nil }
        let server = (found[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }
        return KeptWebDAVPassword(password: password, server: server)
    }
}

enum KeychainError: Error, LocalizedError {
    case saveFailed(OSStatus)
    case deleteFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .saveFailed(let status):
            return "Failed to save to Keychain: \(status)"
        case .deleteFailed(let status):
            return "Failed to delete from Keychain: \(status)"
        }
    }
}

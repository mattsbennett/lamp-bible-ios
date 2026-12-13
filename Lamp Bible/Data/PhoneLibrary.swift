import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Installed files only. Bundled modules stay in BundledModuleDatabase.
final class PhoneLibrary: Sendable {
    static let shared = PhoneLibrary()

    let library: LampLibrary
    // Packing on this actor must never queue a reader behind the conversion.
    let conversionLibrary: LampLibrary
    private let capacity: Int

    init(rootURL: URL? = nil, capacity: Int = 24) {
        precondition(capacity > 0)
        let library = LampLibrary(rootURL: rootURL, bundledModulesArchiveURL: nil)
        self.library = library
        conversionLibrary = LampLibrary(rootURL: library.rootURL, bundledModulesArchiveURL: nil)
        self.capacity = capacity
    }

    private struct Location: Sendable {
        let kind: LampModuleKind
        let archive: URL
        let database: URL
        let identity: LampFileIdentity
    }

    private struct Reader: Sendable {
        let id: String
        let queue: DatabaseQueue
    }

    private struct Listing: Sendable {
        var files: [LampInstalledModuleFile] = []
        var locations: [String: Location] = [:]
        // Least recently used first. Opening a queue never locks the file list.
        let readers = OSAllocatedUnfairLock(initialState: [Reader]())
    }

    private let state = OSAllocatedUnfairLock(initialState: (generation: 0, listing: Listing()))

    var installedModuleFiles: [LampInstalledModuleFile] {
        state.withLock { $0.listing.files }
    }

    /// Refresh after installs and removals. Resolve URLs here so existing
    /// synchronous readers need neither an actor hop nor a blocking wait.
    func load() async throws {
        let generation = state.withLock {
            $0.generation += 1
            return $0.generation
        }
        var listing = Listing()
        listing.files = try await library.installedModuleFiles()
        for file in listing.files {
            let module = file.module
            // TODO: Use installedDatabaseURL(moduleID:) when core exposes it.
            // moduleRecord also reads metadata and hashes the archive.
            guard let record = try await library.moduleRecord(kind: module.kind, id: module.id),
                  case .installed(let archive?, let database) = record.storage else {
                throw LampLibraryError.moduleNotFound(module.id)
            }
            listing.locations[module.id] = Location(
                kind: module.kind, archive: archive.url, database: database.url,
                identity: try LampFileIdentity(url: database.url)
            )
        }
        // A later load may already have seen a removal or replacement.
        state.withLock { [listing] in
            if $0.generation == generation { $0.listing = listing }
        }
    }

    #if DEBUG
    static var readAllowed: Bool { !Thread.isMainThread }

    var cachedModuleIDs: [String] {
        state.withLock { $0.listing.readers }.withLock { $0.map(\.id) }
    }
    #endif

    func read<T>(moduleID: String, kind: LampModuleKind, _ body: (Database) throws -> T) throws -> T {
        #if DEBUG
        precondition(Self.readAllowed, "Read installed modules off the main thread")
        #endif
        let listing = state.withLock { $0.listing }
        guard let location = listing.locations[moduleID], location.kind == kind else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        let queue = try listing.readers.withLock { readers in
            // SQLite can still read an unlinked file. Refuse it even before
            // the next load, including a replacement under the same ID.
            guard (try? LampFileIdentity(url: location.database)) == location.identity,
                  FileManager.default.fileExists(atPath: location.archive.path) else {
                readers.removeAll { $0.id == moduleID }
                throw LampLibraryError.moduleNotFound(moduleID)
            }
            if let index = readers.firstIndex(where: { $0.id == moduleID }) {
                let hit = readers.remove(at: index)
                readers.append(hit)
                return hit.queue
            }
            var configuration = Configuration()
            configuration.readonly = true
            let queue = try DatabaseQueue(path: location.database.path, configuration: configuration)
            if readers.count == capacity { readers.removeFirst() }
            readers.append(Reader(id: moduleID, queue: queue))
            return queue
        }
        return try queue.read(body)
    }
}

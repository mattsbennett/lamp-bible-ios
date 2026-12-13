import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Installed files only. Bundled modules stay in BundledModuleDatabase.
final class PhoneLibrary: Sendable {
    static let shared = PhoneLibrary()
    private static let logger = Logger()

    let library: LampLibrary
    // Packing on this actor must never queue a reader behind the conversion.
    let conversionLibrary: LampLibrary
    private let capacity: Int
    private let isMainThread: @Sendable () -> Bool

    init(rootURL: URL? = nil, capacity: Int = 24,
         isMainThread: @escaping @Sendable () -> Bool = { Thread.isMainThread }) {
        precondition(capacity > 0)
        let library = LampLibrary(rootURL: rootURL, bundledModulesArchiveURL: nil)
        self.library = library
        conversionLibrary = LampLibrary(rootURL: library.rootURL, bundledModulesArchiveURL: nil)
        self.capacity = capacity
        self.isMainThread = isMainThread
    }

    private struct Location: Sendable {
        let kind: LampModuleKind
        let archive: URL
        let database: URL

        func identity() throws -> LampFileIdentity {
            _ = try LampFileIdentity(regularFileAt: archive)
            return try LampFileIdentity(regularFileAt: database)
        }
    }

    private struct Reader: Sendable {
        let id: LampExactID
        // The identity belongs to the open connection, not the launch snapshot.
        let identity: LampFileIdentity
        let queue: DatabaseQueue
    }

    private struct Listing: Sendable {
        var files: [LampInstalledModuleFile] = []
        var locations: [LampExactID: Location] = [:]
        // Least recently used first.
        let readers = OSAllocatedUnfairLock(initialState: [Reader]())

        init(files: [LampInstalledModuleFile]) {
            for file in files {
                let location = Location(kind: file.module.kind, archive: file.fileURL,
                                        database: PhoneLibrary.databaseURL(for: file))
                do {
                    _ = try location.identity()
                    self.files.append(file)
                    locations[LampExactID(file.module.id)] = location
                } catch {
                    let reason = PhoneLibrary.errorCase(error)
                    PhoneLibrary.logger.error("Skipped installed module: \(reason, privacy: .public)")
                }
            }
        }
    }

    // Synchronous first readers can occupy the cooperative pool. Give the
    // work they wait for its own dispatch executor, including the actor hop.
    private final class Loader: TaskExecutor {
        static let shared = Loader()
        private let queue = DispatchQueue(label: "PhoneLibrary.load", qos: .utility)

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            queue.async {
                job.runSynchronously(on: self.asUnownedTaskExecutor())
            }
        }
    }

    private struct State {
        var started = 0
        var published = 0
        var listing: Listing?
        var pending = 0
        var firstLoad: DispatchGroup?
        var failure: Error?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var installedModuleFiles: [LampInstalledModuleFile] {
        state.withLock { $0.listing?.files ?? [] }
    }

    // A read can beat the launch job to the first load. Join it either way.
    static let launchTask: Void = DispatchQueue.global(qos: .utility).async {
        do {
            _ = try shared.loadedListing()
        } catch {
            logger.error("PhoneLibrary launch failed: \(errorCase(error), privacy: .public)")
        }
    }

    // Never interpolate an error description, associated value or file URL.
    static func errorCase(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return "POSIX \(ns.code)" }
        if ns.domain == NSCocoaErrorDomain { return "Cocoa \(ns.code)" }
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum, let label = mirror.children.first?.label {
            return "\(type(of: error)).\(label)"
        }
        return "\(type(of: error)) code \(ns.code)"
    }

    // TODO: Use core's installedDatabaseURL(moduleID:) when it is available.
    static func databaseURL(for file: LampInstalledModuleFile) -> URL {
        file.fileURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Databases", isDirectory: true)
            .appendingPathComponent(file.fileURL.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("sqlite")
    }

    /// Refresh after installs and removals. Only a successful refresh can
    /// supersede an earlier one. Keep serving the last snapshot during I/O.
    func load() async throws {
        try await load { [library] in try await library.installedModuleFiles() }
    }

    func load(files: @escaping @Sendable () async throws -> [LampInstalledModuleFile]) async throws {
        let task = state.withLock { startLoad(&$0, files: files) }
        try await task.value
    }

    private func startLoad(
        _ state: inout State, files: @escaping @Sendable () async throws -> [LampInstalledModuleFile]
    ) -> Task<Void, Error> {
        state.started += 1
        let generation = state.started
        state.pending += 1
        if state.listing == nil, state.firstLoad == nil {
            state.firstLoad = DispatchGroup()
            state.firstLoad?.enter()
        }
        return Task.detached(executorPreference: Loader.shared, priority: .utility) { [self] in
            let result: Result<Listing, Error>
            do {
                result = .success(Listing(files: try await files()))
            } catch {
                result = .failure(error)
            }
            self.state.withLock { current in
                current.pending -= 1
                switch result {
                case .success(let listing) where generation > current.published:
                    current.published = generation
                    current.listing = listing
                    current.failure = nil
                case .failure(let error) where current.listing == nil:
                    current.failure = error
                default: break
                }
                if current.listing != nil || current.pending == 0 {
                    current.firstLoad?.leave()
                    current.firstLoad = nil
                }
            }
            _ = try result.get()
        }
    }

    private func loadedListing() throws -> Listing {
        if let listing = state.withLock({ $0.listing }) { return listing }
        let wait = state.withLock { current -> DispatchGroup? in
            if current.listing == nil, current.firstLoad == nil {
                _ = startLoad(&current) { [library] in try await library.installedModuleFiles() }
            }
            return current.firstLoad
        }
        wait?.wait()
        return try state.withLock {
            if let listing = $0.listing { return listing }
            throw $0.failure!
        }
    }

    #if DEBUG
    var cachedModuleIDs: [String] {
        state.withLock { $0.listing?.readers }?.withLock { $0.map(\.id.string) } ?? []
    }
    #endif

    enum ReadError: Error { case mainThread }

    /// Each module uses one serial connection. Nested reads of the same
    /// module are not reentrant. The first read may wait for the listing.
    func read<T>(moduleID: String, kind: LampModuleKind, _ body: (Database) throws -> T) throws -> T {
        guard !isMainThread() else { throw ReadError.mainThread }
        let listing = try loadedListing()
        let id = LampExactID(moduleID)
        guard let location = listing.locations[id], location.kind == kind else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        let queue = try reader(for: id, at: location, in: listing)
        return try queue.read(body)
    }

    private func reader(for id: LampExactID, at location: Location, in listing: Listing) throws -> DatabaseQueue {
        while true {
            let identity: LampFileIdentity
            do {
                identity = try location.identity()
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == ENOENT {
                listing.readers.withLock { $0.removeAll { $0.id == id } }
                throw LampLibraryError.moduleNotFound(id.string)
            }
            let existing = listing.readers.withLock { readers -> Reader? in
                guard let index = readers.firstIndex(where: { $0.id == id }) else { return nil }
                let hit = readers.remove(at: index)
                readers.append(hit)
                return hit
            }
            if let existing, existing.identity == identity { return existing.queue }

            var configuration = Configuration()
            configuration.readonly = true
            let queue = try DatabaseQueue(path: location.database.path, configuration: configuration)
            // An install can rename the file while SQLite is opening it.
            guard try location.identity() == identity else { continue }
            let winner = listing.readers.withLock { readers -> DatabaseQueue? in
                if let index = readers.firstIndex(where: { $0.id == id }) {
                    let current = readers[index]
                    if current.identity == identity { return current.queue }
                    // A competing replacement won. Check which file is live again.
                    guard current.queue === existing?.queue else { return nil }
                    readers.remove(at: index)
                }
                if readers.count == capacity { readers.removeFirst() }
                readers.append(Reader(id: id, identity: identity, queue: queue))
                return queue
            }
            if let winner { return winner }
        }
    }
}

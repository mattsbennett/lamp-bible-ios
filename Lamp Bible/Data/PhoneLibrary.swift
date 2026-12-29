// Off main, the wait for the first listing has no timeout. If enumeration
// stalls, as many concurrent text reads as cores can starve the cooperative pool.
import Foundation
import GRDB
import LampCore
import LampModuleKit
import os

/// Core's erase removes the picture folders of the rows it erases, whoever
/// put the pictures there. One run with a folder `spared` leaves whatever is
/// in it, as if there were nothing there to remove.
final class PictureSparingFileManager: FileManager, @unchecked Sendable {
    @TaskLocal static var spared: URL?

    override func removeItem(at url: URL) throws {
        if let spared = Self.spared, LampPath.relativePath(of: url, under: spared) != nil { throw CocoaError(.fileNoSuchFile) }
        try super.removeItem(at: url)
    }
}

/// Installed files and editable notes and writing modules. Bundled modules stay in BundledModuleDatabase.
final class PhoneLibrary: Sendable {
    static let shared = PhoneLibrary()
    private static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "PhoneLibrary")

    let library: LampLibrary
    /// Whether `library` takes a rescued or recovered writing's files to its
    /// new ID: only once sync is claimed, since before that the documents and
    /// marks aren't in the library's folder.
    let movesWritingFiles: Bool
    let planMetadata: PlanMetaDataCache
    // Packing on this actor must never queue a reader behind the conversion.
    let conversionLibrary: LampLibrary
    private let probe: @Sendable (String) throws -> Bool
    private let capacity: Int
    typealias NotesLoad = @Sendable () async throws -> [LampEditableModule]
    private let loadNotes: NotesLoad
    private let onNotesWait: @Sendable () -> Void
    private let isMainThread: @Sendable () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void
    private static let summaryBackoff = Duration.seconds(60)
    typealias Preparation = @Sendable (Database, String) throws -> Void
    private let preparations: [LampModuleKind: Preparation]

    init(rootURL: URL? = nil, fileManager: FileManager = .default, capacity: Int = 24,
         probe: @escaping @Sendable (LampLibrary, String) throws -> Bool = {
             try $0.installedDatabaseExists(moduleID: $1)
         },
         preparations: [LampModuleKind: Preparation] = [
             .translation: { try TranslationViews.install(in: $0, moduleID: $1) }
         ],
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
             try await Task.sleep(until: $0, clock: .continuous)
         },
         loadNotes: NotesLoad? = nil,
         onNotesWait: @escaping @Sendable () -> Void = {},
         isMainThread: @escaping @Sendable () -> Bool = { Thread.isMainThread }) {
        precondition(capacity > 0)
        conversionLibrary = LampLibrary(rootURL: rootURL, bundledModulesArchiveURL: nil, fileManager: PictureSparingFileManager())
        let root = conversionLibrary.rootURL
        // Decided once, so a claim made in this run counts from the next launch.
        movesWritingFiles = LibraryRecordsMove.isMarked(libraryAt: root, isApp: rootURL == nil)
        let library = LampLibrary(
            rootURL: root, bundledModulesArchiveURL: nil, fileManager: fileManager, movesWritingFiles: movesWritingFiles
        )
        self.library = library
        planMetadata = rootURL == nil ? .shared : PlanMetaDataCache()
        self.probe = { try probe(library, $0) }
        self.capacity = capacity
        self.preparations = preparations
        self.now = now
        self.sleepUntil = sleepUntil
        self.loadNotes = loadNotes ?? { try await library.editableModules(kind: .notes) }
        self.onNotesWait = onNotesWait
        self.isMainThread = isMainThread
    }

    /// An earlier build noted here which files had gone with a recovered
    /// writing. Core tells by their bytes.
    @concurrent func removeTakenAlongNote() async {
        try? FileManager.default.removeItem(at: library.rootURL.appendingPathComponent(".lamp-files-taken-along.jsonl"))
    }

    private struct Location: Sendable {
        let kind: LampModuleKind
        let archive: URL
        let database: URL
        let listedIdentity: LampFileIdentity
        var retrySummaryAfter: ContinuousClock.Instant?
        let opening = OSAllocatedUnfairLock()

        init(file: LampInstalledModuleFile, library: LampLibrary) throws {
            kind = file.module.kind
            archive = file.fileURL
            guard let url = library.installedDatabaseURL(moduleID: file.module.id) else {
                throw LampLibraryError.moduleNotFound(file.module.id)
            }
            database = url
            _ = try LampFileIdentity(regularFileAt: archive)
            listedIdentity = try LampFileIdentity(regularFileAt: database)
        }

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
        var translations: [LampExactID: TranslationSummary] = [:]
        var incompleteWriting = false
        var otherKinds: Set<LampExactID> = []
        var unavailable: Set<LampExactID> = []
        var nextRetry: ContinuousClock.Instant?
        var locations: [LampExactID: Location] = [:]
        // Least recently used first.
        let readers = OSAllocatedUnfairLock(initialState: [Reader]())

        init(files: [LampInstalledModuleFile], phone: PhoneLibrary, previous: Listing?) {
            let library = phone.library
            let modules = library.rootURL.appendingPathComponent("Modules", isDirectory: true).standardizedFileURL.path
            var catalogTime = Duration.zero
            for file in files {
                let id = LampExactID(file.module.id)
                guard file.fileURL.isFileURL,
                      file.fileURL.deletingLastPathComponent().standardizedFileURL.path == modules else {
                    if file.module.kind == .translation { unavailable.insert(id) }
                    if file.module.kind == .devotional { incompleteWriting = true }
                    PhoneLibrary.logger.error("Skipped installed module outside Modules")
                    continue
                }
                if file.module.kind != .translation { otherKinds.insert(id) }
                do {
                    var location = try Location(file: file, library: library)
                    if location.kind == .translation {
                        // Reuse successes and unexpired failures only for the
                        // same file. A replacement gets a fresh attempt at once.
                        if let old = previous?.locations[id], old.listedIdentity == location.listedIdentity {
                            translations[id] = previous?.translations[id]
                            if let retry = old.retrySummaryAfter, retry > phone.now() {
                                location.retrySummaryAfter = retry
                            }
                        }
                        if translations[id] == nil, location.retrySummaryAfter == nil {
                            catalogTime += ContinuousClock().measure {
                                translations[id] = phone.loadSummary(for: id, at: location)
                            }
                            if translations[id] == nil {
                                location.retrySummaryAfter = phone.now() + summaryBackoff
                            }
                        }
                        if location.retrySummaryAfter != nil { unavailable.insert(id) }
                    }
                    self.files.append(file)
                    locations[id] = location
                } catch {
                    // A file disappearing between enumeration and stat is
                    // also an incomplete catalog, not proof of removal.
                    if file.module.kind == .translation { unavailable.insert(id) }
                    if file.module.kind == .devotional { incompleteWriting = true }
                    let reason = PhoneLibrary.errorCase(error)
                    PhoneLibrary.logger.error("Skipped installed module: \(reason, privacy: .public)")
                }
            }
            // Keep the redraw path constant time, even when a stat failed.
            nextRetry = unavailable.map { locations[$0]?.retrySummaryAfter ?? (phone.now() + summaryBackoff) }.min()
            if catalogTime > .zero {
                let count = translations.count
                let ms = catalogTime.components.seconds * 1000 + catalogTime.components.attoseconds / 1_000_000_000_000_000
                PhoneLibrary.logger.log("TRANSLATION CATALOG count=\(count, privacy: .public) ms=\(ms, privacy: .public)")
            }
        }
    }

    // Synchronous first readers can occupy the cooperative pool. Give the
    // work they wait for its own dispatch executor, including the actor hop.
    private final class Loader: TaskExecutor {
        static let shared = Loader()
        private let queue = DispatchQueue(label: "PhoneLibrary.load", qos: .userInitiated)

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
        var firstEditableLoad: [ModuleType: DispatchGroup] = [:]
        var notesGeneration = 0
        var notesPublished = 0
        var notes: [LampEditableModule]?
        var writingGeneration = 0
        var writingPublished = 0
        var writing: [LampEditableModule]?
        // Readers keep the memo belonging to their snapshot. A late probe
        // can never put its result into the next generation.
        var absence = OSAllocatedUnfairLock(initialState: [LampExactID: Bool]())
        var pending = 0
        var awaitingTranslations = false
        // Enumeration can fail before there is a listing, or invalidate one.
        var retryEnumerationAfter: ContinuousClock.Instant?
        var retryWritingAfter: ContinuousClock.Instant?
        var retryTask: Task<Void, Never>?
        var firstLoad: DispatchGroup?
        var failure: Error?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var editableWriting: [LampEditableModule]? { state.withLock { $0.writing } }

    @discardableResult
    @concurrent func refreshEditableWriting() async throws -> Bool {
        let generation = state.withLock {
            $0.writingGeneration += 1
            return $0.writingGeneration
        }
        let modules: [LampEditableModule]
        do {
            modules = try await library.editableModules(kind: .devotional)
        } catch {
            // A failed refresh after a change cannot prove a saved choice is gone.
            state.withLock {
                guard generation > $0.writingPublished else { return }
                $0.writingPublished = generation
                $0.writing = nil
            }
            throw error
        }
        return state.withLock {
            guard generation > $0.writingPublished else { return false }
            $0.writingPublished = generation
            let previous = $0.writing
            $0.writing = modules
            return previous != modules
                || previous?.elementsEqual(modules, by: { LampExactID.same($0.id, $1.id) }) != true
        }
    }

    // Read only under the notes claim. A late pass must not publish a
    // listing from before a hand edit over the listing that followed it.
    var editableNotes: [LampEditableModule]? { state.withLock { $0.notes } }

    // Synchronous registry readers share one attempt. As for installed
    // files, run it outside the cooperative pool the readers may occupy.
    func loadEditableNotesIfNeeded(onChange: @escaping @MainActor @Sendable () -> Void) throws {
        try loadEditableIfNeeded(.notes, onChange: onChange)
    }

    func loadEditableIfNeeded(_ kind: ModuleType, onChange: @escaping @MainActor @Sendable () -> Void) throws {
        let writing = kind == .devotional
        let missing: ReadError = writing ? .writingNotLoaded : .notesNotLoaded
        @Sendable func loaded(_ state: State) -> Bool { writing ? state.writing != nil : state.notes != nil }
        guard !state.withLock({ loaded($0) }) else { return }
        guard !isMainThread() else { throw missing }
        let wait = state.withLock { current -> DispatchGroup? in
            guard !loaded(current) else { return nil }
            if let pending = current.firstEditableLoad[kind] { return pending }
            let pending = DispatchGroup()
            pending.enter()
            current.firstEditableLoad[kind] = pending
            Task.detached(executorPreference: Loader.shared, priority: .userInitiated) { [self] in
                let changed: Bool
                do {
                    changed = try await (writing ? refreshEditableWriting() : refreshEditableNotes())
                } catch {
                    Self.logger.error("Could not list editable modules: \(Self.errorCase(error), privacy: .public)")
                    changed = false
                }
                state.withLock { $0.firstEditableLoad[kind] = nil }
                pending.leave()
                if changed { await onChange() }
            }
            return pending
        }
        if let wait {
            if !writing { onNotesWait() }
            wait.wait()
        }
        guard state.withLock({ loaded($0) }) else { throw missing }
    }

    /// The IDs of `kinds`' editable modules, waited for as above. No list of
    /// them is published: one from before the claim could outlast it.
    func editableIDs(of kinds: Set<ModuleType>) throws -> [String] {
        guard !isMainThread() else { throw ReadError.mainThread }
        let answer = OSAllocatedUnfairLock<Result<[String], Error>?>(initialState: nil)
        let done = DispatchGroup()
        done.enter()
        Task.detached(executorPreference: Loader.shared, priority: .userInitiated) { [library] in
            let read: Result<[String], Error>
            do {
                read = .success(try await library.editableModules().filter { kinds.contains($0.kind) }.map(\.id))
            } catch { read = .failure(error) }
            answer.withLock { $0 = read }
            done.leave()
        }
        done.wait()
        return try answer.withLock { $0 }?.get() ?? []
    }

    @discardableResult
    @concurrent func refreshEditableNotes() async throws -> Bool {
        try await refreshEditableNotes(load: loadNotes)
    }

    @discardableResult
    @concurrent func refreshEditableNotes(load: @Sendable () async throws -> [LampEditableModule]) async throws -> Bool {
        let generation = state.withLock {
            $0.notesGeneration += 1
            return $0.notesGeneration
        }
        let modules = try await load()
        return state.withLock {
            // Only a successful newer load supersedes this one, even if
            // that load found no changes. The first empty list is a change.
            guard generation > $0.notesPublished else { return false }
            $0.notesPublished = generation
            let previous = $0.notes
            $0.notes = modules
            return previous != modules
                || previous?.elementsEqual(modules, by: { LampExactID.same($0.id, $1.id) }) != true
        }
    }

    /// Nil until the first successful load or after a failed refresh
    /// following an install. Sync should use installedModules().
    var installedModuleFiles: [LampInstalledModuleFile]? {
        state.withLock { $0.listing?.files }
    }

    /// Like installedModuleFiles, never starts or waits for a load.
    func summary(moduleID: String, kind: LampModuleKind) -> TranslationSummary? {
        guard kind == .translation else { return nil }
        return state.withLock { $0.listing?.translations[LampExactID(moduleID)] }
    }

    struct TranslationCatalog: Sendable {
        let rows: [LampExactID: TranslationSummary]
        let unavailable: Set<LampExactID>?
        fileprivate let otherKinds: Set<LampExactID>
        fileprivate let probe: @Sendable (String) throws -> Bool
        fileprivate let absence: OSAllocatedUnfairLock<[LampExactID: Bool]>
        fileprivate let firstLoad: DispatchGroup?

        enum Entry {
            case readable(TranslationSummary), unreadable, absent, unknown
        }

        func entry(_ id: LampExactID) -> Entry {
            if let row = rows[id] { return .readable(row) }
            if unavailable?.contains(id) == true { return .unreadable }
            return provesAbsence(id) ? .absent : .unknown
        }

        /// A database omitted from the inventory may still exist. Only a
        /// different listed kind or a definitive miss proves absence.
        private func provesAbsence(_ id: LampExactID) -> Bool {
            if otherKinds.contains(id) { return true }
            return absence.withLock { memo in
                if let known = memo[id] { return known }
                let absent = (try? probe(id.string)) == false
                memo[id] = absent
                return absent
            }
        }

        /// Join only the attempt this snapshot saw, including a failed
        /// attempt. Do not start a second enumeration after an error.
        func waitForFirstListing() {
            firstLoad?.wait()
        }
    }

    /// Taking the snapshot never waits for the listing or probes a file.
    func translationCatalog() -> TranslationCatalog {
        state.withLock { current in
            if current.listing?.unavailable.isEmpty != true {
                current.awaitingTranslations = true
                requestCatalog(&current)
            }
            return TranslationCatalog(
                rows: current.listing?.translations ?? [:], unavailable: current.listing?.unavailable,
                otherKinds: current.listing?.otherKinds ?? [], probe: probe, absence: current.absence,
                firstLoad: current.firstLoad
            )
        }
    }

    /// Has files found missing looked for again. A sync installs a module
    /// before it lists the library.
    func forgetAbsences() {
        state.withLock { $0.absence = .init(initialState: [:]) }
    }

    /// Coalesce redraws into one retry. A failed retry alone doesn't request
    /// another one, but a reader joining a load can still ask for one.
    private func requestCatalog(_ current: inout State) {
        guard current.pending == 0 else { return }
        let deadline = current.retryEnumerationAfter ?? current.listing?.nextRetry
        guard let deadline, deadline > now() else {
            if deadline != nil { current.awaitingTranslations = false }
            _ = startLoad(&current) { [library] in try await library.checkedModuleFiles() }
            return
        }
        guard current.retryTask == nil else { return }
        current.retryTask = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            guard let self else { return }
            state.withLock { current in
                guard !Task.isCancelled else { return }
                current.retryTask = nil
                if current.listing?.unavailable.isEmpty == true {
                    current.awaitingTranslations = false
                } else {
                    self.requestCatalog(&current)
                }
            }
        }
    }

    private func loadSummary(for id: LampExactID, at location: Location) -> TranslationSummary? {
        do {
            // Listing the library must not evict any active readers.
            guard let queue = try openConnection(for: id, at: location, identity: location.listedIdentity) else {
                throw LampLibraryError.moduleNotFound(id.string)
            }
            return try queue.read { try TranslationSummary.read(in: $0, moduleID: id.string) }
        } catch {
            Self.logger.error("Translation summary unavailable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    func installedWriting() throws -> [LampInstalledModuleFile] {
        let listing = try loadedListing(retryingIncompleteWriting: true)
        guard !listing.incompleteWriting else { throw ReadError.writingNotLoaded }
        return listing.files.filter { $0.module.kind == .devotional }
    }

    func installedModules() throws -> [LampInstalledModuleFile] {
        try loadedListing().files
    }

    static let launchTask = Task {
        do {
            try await shared.load()
        } catch {
            logger.error("PhoneLibrary launch failed: \(errorCase(error), privacy: .public)")
        }
    }

    /// Let the listing finish and publish even if the splash stops waiting.
    /// A task group would still have to join the stalled task.value waiter.
    @discardableResult
    static func waitForLaunch(
        _ listing: Task<Void, Never> = launchTask,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Bool {
        let start = ContinuousClock.now
        let finished = await waitForTask(listing, timeout: .seconds(1), sleep: sleep)
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        logger.log("TRANSLATION CATALOG launch wait ms=\(ms, privacy: .public) finished=\(finished, privacy: .public)")
        return finished
    }

    /// Both launch waits leave the work running if the timer wins.
    static func waitForTask(
        _ task: Task<Void, Never>, timeout: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) async -> Bool {
        let (results, signal) = AsyncStream<Bool>.makeStream()
        Task {
            await task.value
            signal.yield(true)
        }
        let timer = Task {
            try await sleep(timeout)
            signal.yield(false)
        }
        var iterator = results.makeAsyncIterator()
        let finished = await iterator.next() ?? false
        timer.cancel()
        signal.finish()
        return finished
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

    /// Core keys by ID alone. Never remove a different kind, especially
    /// a plan: core also records a deselection when it removes one.
    ///
    /// `queuingForSync` has core queue the removal first, and keep a module
    /// whose removal can't be queued. Only once sync is claimed: before that
    /// the old store records it.
    @concurrent func remove(moduleID: String, kind: LampModuleKind, queuingForSync: Bool) async throws {
        guard let module = try installedModules().first(where: {
            $0.module.kind == kind && LampExactID.same($0.module.id, moduleID)
        })?.module else { throw LampLibraryError.moduleNotFound(moduleID) }
        // Whatever happens below, the module may have gone.
        defer { if kind == .translation { planMetadata.invalidate(translationID: moduleID) } }
        let published = state.withLock { $0.published }
        let database = library.installedDatabaseURL(moduleID: module.id)
        do {
            if queuingForSync { try await library.removeQueuingForSync(module) }
            else { try await library.remove(moduleID: moduleID) }
        } catch {
            // It may have been made editable since it was listed.
            await refreshAfterChange()
            if case LampLibraryError.moduleNotFound = error { throw error }
            try settle(error, removing: module, from: database, queued: queuingForSync)
        }
        // Core applies deletions after finishInstalling. Drop just this
        // entry instead of listing every module again per deletion. If
        // another load overlapped the removal, get a fresh inventory.
        let id = LampExactID(moduleID)
        let removed = state.withLock { current in
            current.absence = .init(initialState: [:])
            guard current.published == published, current.pending == 0,
                  current.listing?.locations[id]?.kind == kind else { return false }
            current.listing?.files.removeAll { LampExactID($0.module.id) == id && $0.module.kind == kind }
            current.listing?.locations[id] = nil
            current.listing?.otherKinds.remove(id)
            current.listing?.translations[id] = nil
            current.listing?.unavailable.remove(id)
            if kind == .translation { announceTranslations() }
            current.listing?.readers.withLock { $0.removeAll { $0.id == id } }
            return true
        }
        if !removed { await refreshAfterChange() }
    }

    /// Core removes the database, then the archive, so an error can leave the
    /// module gone, which is a deletion that worked. Throws what to say of any
    /// other. Asks for the file itself: a list leaves out a module it can't
    /// read. `queued` is whether core was to queue it, not the caller.
    private func settle(
        _ error: Error, removing module: LampInstalledModule, from database: URL?, queued byCore: Bool
    ) throws {
        // Nil where it can't be told.
        let stays: Bool?
        do {
            stays = try database.map { try FileManager.default.attributesOfItem(atPath: $0.path) }.map { _ in true }
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { stays = false } catch { stays = nil }
        guard byCore else {
            guard stays == false else { throw error }
            Self.logger.error("Module removed, but not all its files: \(Self.errorCase(error), privacy: .public)")
            return
        }
        let queue = try? LampSyncRemovedModules.read(fromLibraryAt: library.rootURL)
        // Nil for one core never queues, having no path of its own to delete.
        let path = (try? LampSyncFolderLayout.modulePath(kind: .init(module.kind), moduleID: module.id))
            .flatMap { LampSyncLocalDeletion.target(of: $0).isAllowed ? $0 : nil }
        let queued = path.map { queue?.removedAt[$0] != nil }
        switch stays {
        case true?: throw queue == nil ? RemovalRefused() : error
        case nil: throw queued == true ? RemovalUnfinished() : error
        case false?:
            Self.logger.error("Module removed, but not all its files: \(Self.errorCase(error), privacy: .public)")
            if queued == false { Notice.deletionNotRecorded() }
        }
    }

    /// The install already committed. Leave the next reader able to retry
    /// a failed refresh instead of reporting that the import failed.
    ///
    /// `before` is `translationFiles` from before a pass. Screens hear of a
    /// translation whose file differs since, and of a change to the list, in
    /// one notice, once what they'll read again is here.
    func refreshAfterChange(since before: [LampExactID: LampFileIdentity]? = nil) async {
        let published = state.withLock { $0.published }
        var relisted = false
        do {
            relisted = try await load(announcing: before == nil)
        } catch {
            state.withLock {
                if $0.published == published {
                    $0.absence = .init(initialState: [:])
                    $0.listing = nil
                    $0.failure = error
                }
            }
            Self.logger.error("PhoneLibrary refresh failed: \(Self.errorCase(error), privacy: .public)")
        }
        guard let before else { return }
        let now = translationFiles ?? [:]
        let changed = Set(before.keys).union(now.keys).filter { before[$0] != now[$0] }
        guard relisted || !changed.isEmpty else { return }
        planMetadata.invalidate(translationID: !relisted && changed.count == 1 ? changed.first?.string : nil)
    }

    /// Each installed translation's file, as last listed. Nil before then.
    var translationFiles: [LampExactID: LampFileIdentity]? {
        state.withLock { $0.listing?.locations.filter { $0.value.kind == .translation }.mapValues(\.listedIdentity) }
    }

    /// Refresh after installs and removals. Only a successful refresh can
    /// supersede an earlier one. Keep serving the last snapshot during I/O.
    /// Returns whether this load changed the list of translations.
    @discardableResult
    func load(announcing: Bool = true) async throws -> Bool {
        try await load(announcing: announcing) { [library] in try await library.checkedModuleFiles() }
    }

    @discardableResult
    func load(
        announcing: Bool = true, files: @escaping @Sendable () async throws -> [LampInstalledModuleFile]
    ) async throws -> Bool {
        let task = state.withLock { startLoad(&$0, announcing: announcing, files: files) }
        return try await task.value
    }

    /// Posted with this library as its object: readers treat any object
    /// that isn't a translation ID as "reload", and a test can tell its own
    /// library's announcements from a leftover one's.
    private func announceTranslations() {
        DispatchQueue.main.async { [self] in
            NotificationCenter.default.post(name: .translationsDidChange, object: self)
        }
    }

    private func startLoad(
        _ state: inout State, announcing: Bool = true,
        files: @escaping @Sendable () async throws -> [LampInstalledModuleFile]
    ) -> Task<Bool, Error> {
        state.retryTask?.cancel()
        state.retryTask = nil
        state.absence = .init(initialState: [:])
        state.started += 1
        let generation = state.started
        state.pending += 1
        if state.listing == nil, state.firstLoad == nil {
            state.firstLoad = DispatchGroup()
            state.firstLoad?.enter()
        }
        return Task.detached(executorPreference: Loader.shared, priority: .userInitiated) { [self] in
            let result: Result<Listing, Error>
            do {
                let files = try await files()
                let previous = self.state.withLock { $0.listing }
                result = .success(Listing(files: files, phone: self, previous: previous))
            } catch {
                result = .failure(error)
            }
            let relisted = self.state.withLock { current in
                var relisted = false
                current.pending -= 1
                switch result {
                case .success(let listing) where generation > current.published:
                    if let previous = current.listing {
                        let survivors = previous.readers.withLock { readers in
                            readers.filter { reader in
                                guard let next = listing.locations[reader.id] else { return false }
                                return previous.locations[reader.id]?.kind == next.kind
                            }
                        }
                        listing.readers.withLock { $0 = survivors }
                    }
                    // A persistently unreadable file must not drive a loop
                    // of notifications and retries. Signal new answers only.
                    relisted = current.listing?.translations.keys != listing.translations.keys ||
                        current.listing?.unavailable != listing.unavailable
                    if relisted, announcing { announceTranslations() }
                    current.absence = .init(initialState: [:])
                    current.published = generation
                    current.listing = listing
                    current.retryEnumerationAfter = nil
                    if !listing.incompleteWriting { current.retryWritingAfter = nil }
                    if listing.unavailable.isEmpty { current.awaitingTranslations = false }
                    current.failure = nil
                case .failure(let error) where generation > current.published:
                    if current.listing == nil { current.failure = error }
                    current.retryEnumerationAfter = now() + Self.summaryBackoff
                default: break
                }
                if current.listing != nil || current.pending == 0 {
                    current.firstLoad?.leave()
                    current.firstLoad = nil
                }
                if current.awaitingTranslations { requestCatalog(&current) }
                return relisted
            }
            _ = try result.get()
            return relisted
        }
    }

    private func loadedListing(retryingIncompleteWriting: Bool = false) throws -> Listing {
        guard !isMainThread() else { throw ReadError.mainThread }
        if let listing = state.withLock({ $0.listing }), !retryingIncompleteWriting || !listing.incompleteWriting {
            return listing
        }
        let wait = state.withLock { current -> DispatchGroup? in
            if let listing = current.listing {
                guard retryingIncompleteWriting, listing.incompleteWriting else { return nil }
                // Join one fresh enumeration. Other kinds can still use this listing.
                if let pending = current.firstLoad { return pending }
                let start = now()
                if let retry = current.retryWritingAfter, retry > start { return nil }
                current.retryWritingAfter = start + Self.summaryBackoff
                current.firstLoad = DispatchGroup()
                current.firstLoad?.enter()
            } else if let pending = current.firstLoad {
                return pending
            }
            _ = startLoad(&current) { [library] in try await library.checkedModuleFiles() }
            return current.firstLoad
        }
        wait?.wait()
        return try state.withLock {
            if let listing = $0.listing { return listing }
            throw $0.failure!
        }
    }

    #if DEBUG
    private let opens = OSAllocatedUnfairLock(initialState: 0)
    var loadCount: Int { state.withLock { $0.started } }
    var openCount: Int { opens.withLock { $0 } }
    let afterOpen = OSAllocatedUnfairLock(initialState: Optional<@Sendable () throws -> Void>.none)

    var cachedModuleIDs: [String] {
        state.withLock { $0.listing?.readers }?.withLock { $0.map(\.id.string) } ?? []
    }
    #endif

    enum ReadError: LocalizedError {
        case mainThread, unresolved, notesNotLoaded, writingNotLoaded

        var errorDescription: String? {
            switch self {
            case .mainThread: "Lamp couldn’t open the library here. Please try again."
            case .unresolved: "Lamp can’t read this translation yet. Please try again in a moment."
            case .writingNotLoaded: "Lamp hasn’t loaded your writing modules yet. Please try again in a moment."
            case .notesNotLoaded: "Lamp hasn’t loaded your notes modules yet. Please try again in a moment."
            }
        }
    }

    /// A list or search can still show the other files. Direct lookups
    /// and conversion checks must keep reporting read failures.
    func readForListing<T>(
        moduleID: String, kind: LampModuleKind, _ body: (Database) throws -> T,
        ifUnavailable: () throws -> T
    ) throws -> T {
        let listing = try loadedListing()
        try Task.checkCancellation()
        do {
            let value = try read(moduleID: moduleID, kind: kind, in: listing, body)
            try Task.checkCancellation()
            return value
        } catch LampLibraryError.moduleNotFound {
            // Sync can remove a file after the listing was published.
        } catch {
            if error is CancellationError || error is ReadError { throw error }
            let reason = Self.errorCase(error)
            Self.logger.error("Skipped installed \(kind.rawValue, privacy: .public) \(moduleID, privacy: .private): \(reason, privacy: .public)")
        }
        try Task.checkCancellation()
        return try ifUnavailable()
    }

    /// Each module uses one serial connection. Nested reads of the same
    /// module are not reentrant. The first read may wait for the listing.
    func read<T>(moduleID: String, kind: LampModuleKind, _ body: (Database) throws -> T) throws -> T {
        try read(moduleID: moduleID, kind: kind, in: loadedListing(), body)
    }

    private func read<T>(
        moduleID: String, kind: LampModuleKind, in listing: Listing, _ body: (Database) throws -> T
    ) throws -> T {
        let id = LampExactID(moduleID)
        guard let location = listing.locations[id], location.kind == kind else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        let queue = try reader(for: id, at: location, in: listing).queue
        return try queue.read(body)
    }

    private func reader(for id: LampExactID, at location: Location, in listing: Listing) throws -> Reader {
        // Serialize misses per module without holding the LRU lock over I/O.
        try location.opening.withLock {
            do {
                return try openReader(for: id, at: location, in: listing)
            } catch {
                let ns = error as NSError
                guard (ns.domain == NSPOSIXErrorDomain && ns.code == ENOENT)
                        || (error as? GRDB.DatabaseError)?.resultCode == .SQLITE_CANTOPEN else { throw error }
                listing.readers.withLock { $0.removeAll { $0.id == id } }
                throw LampLibraryError.moduleNotFound(id.string)
            }
        }
    }

    private func openReader(for id: LampExactID, at location: Location, in listing: Listing) throws -> Reader {
        while true {
            let identity = try location.identity()
            let cached = listing.readers.withLock { readers -> Reader? in
                guard let index = readers.firstIndex(where: { $0.id == id }) else { return nil }
                let hit = readers.remove(at: index)
                guard hit.identity == identity else { return nil }
                readers.append(hit)
                return hit
            }
            if let cached { return cached }

            guard let queue = try openConnection(for: id, at: location, identity: identity) else { continue }
            let reader = Reader(id: id, identity: identity, queue: queue)
            listing.readers.withLock { readers in
                if readers.count == capacity { readers.removeFirst() }
                readers.append(reader)
            }
            return reader
        }
    }

    /// Pin short reads to this open file. An index build must open the
    /// same version on its own queue, or abandon the attempt on replacement.
    func translationSource(_ moduleID: String) throws -> InstalledTranslationSource {
        let listing = try loadedListing()
        let id = LampExactID(moduleID)
        guard let location = listing.locations[id], location.kind == .translation else {
            throw LampLibraryError.moduleNotFound(moduleID)
        }
        let reader = try reader(for: id, at: location, in: listing)
        return InstalledTranslationSource(queue: reader.queue, identity: reader.identity) { [self] in
            guard let queue = try openConnection(for: id, at: location, identity: reader.identity) else {
                throw LampLibraryError.moduleNotFound(moduleID)
            }
            return queue
        }
    }

    private func openConnection(
        for id: LampExactID, at location: Location, identity: LampFileIdentity
    ) throws -> DatabaseQueue? {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: location.database.path, configuration: configuration)
        #if DEBUG
        opens.withLock { $0 += 1 }
        let hook = afterOpen.withLock { $0 }
        try hook?()
        #endif
        // An install can rename the file while SQLite is opening it.
        guard try location.identity() == identity else { return nil }
        if let prepare = preparations[location.kind] {
            try queue.inDatabase { try prepare($0, id.string) }
        }
        // Metadata can predate even the listing's stat. Check once per open.
        // Legacy files without module_format need a fresh listing after replacement.
        let matches = try queue.read { db in
            guard try db.tableExists("module_format") else { return identity == location.listedIdentity }
            let type = try String.fetchOne(db, sql: "SELECT module_type FROM module_format LIMIT 1")
            return type.flatMap(LampModuleKind.init(schemaValue:)) == location.kind
        }
        guard matches else { throw LampLibraryError.moduleNotFound(id.string) }
        return queue
    }
}

// MARK: - Listing the library

extension LampLibrary {
    /// The library's files, for everything in the app that lists them. Core
    /// leaves out a module it can't read, without a word, and a claim, a move
    /// or a deletion would take it as gone: so if there is an archive of none
    /// of them, this looks once more. One that can't be read twice is taken as
    /// damaged. It stops nothing, and isn't looked for twice again until it,
    /// its database, or what else is missing changes.
    func checkedModuleFiles() throws -> [LampInstalledModuleFile] {
        try checked({ $0.fileURL.lastPathComponent }) { try installedModuleFiles() }
    }

    /// The modules likewise, with any whose archive has gone.
    func checkedModules() throws -> [LampInstalledModule] {
        try checked({ LibraryConversion.archive(of: $0.id, in: rootURL).lastPathComponent }) { try installedModules() }
    }

    private func checked<Module>(_ archive: (Module) -> String, list: () throws -> [Module]) throws -> [Module] {
        let first = try list(), known = Unlisted.known.withLock { $0[rootURL.path] ?? [:] }
        var left = try unlisted(by: first.map(archive))
        guard !left.allSatisfy({ known[$0.key] == $0.value }) else {
            if left != known { remember(left) }
            return first
        }
        #if DEBUG
        try Unlisted.tell(.again, rootURL)
        #endif
        var modules = try list()
        // The second time it can be another that can't be read.
        let missed = try unlisted(by: modules.map(archive))
        modules += first.filter { missed[archive($0)] != nil }
        left = try unlisted(by: modules.map(archive))
        remember(left)
        if !left.allSatisfy({ known[$0.key] == $0.value }) {
            // An install or a removal cut short leaves one with no database.
            let alone = left.values.filter { $0.database == .nothing }.count
            let line = "Library can't list every file: withoutDatabase=\(alone) unreadable=\(left.count - alone)"
            LibraryConversionPreflight.LogLine(publicText: line).write(level: .error)
            #if DEBUG
            try Unlisted.tell(.left(line), rootURL)
            #endif
        }
        return modules
    }

    /// The archives, by name, that aren't in `archives`. Core lists one only
    /// where its storage key puts it, so its name is that key.
    private func unlisted(by archives: [String]) throws -> [String: Unlisted] {
        let folder = rootURL.appendingPathComponent("Modules")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { !$0.hasPrefix(".") && ($0 as NSString).pathExtension == "lamp" }
        return Dictionary(uniqueKeysWithValues: Set(names).subtracting(archives).map { name in
            let database = "Databases/" + (name as NSString).deletingPathExtension + ".sqlite"
            return (name, Unlisted(archive: .init(at: folder.appendingPathComponent(name)),
                                   database: .init(at: rootURL.appendingPathComponent(database))))
        })
    }

    private func remember(_ left: [String: Unlisted]) {
        Unlisted.known.withLock { $0[rootURL.path] = left.isEmpty ? nil : left }
    }

    /// An archive of no module listed, as it was when it was last looked for.
    struct Unlisted: Equatable, Sendable {
        enum File: Equatable, Sendable {
            case nothing, unreadable, there(LampFileIdentity)

            init(at url: URL) {
                do { self = try PathKind(at: url) == .nothing ? .nothing : .there(LampFileIdentity(regularFileAt: url)) }
                catch { self = .unreadable }
            }
        }
        let archive, database: File

        /// By the library's place, as two of these can read one.
        fileprivate static let known = OSAllocatedUnfairLock(initialState: [String: [String: Unlisted]]())

        #if DEBUG
        enum Step: Equatable { case again, left(String) }
        /// By place too, since a load runs in a task of its own.
        static let watch = OSAllocatedUnfairLock(initialState: [String: @Sendable (Step) throws -> Void]())

        fileprivate static func tell(_ step: Step, _ root: URL) throws { try watch.withLock { $0[root.path] }?(step) }
        #endif
    }
}

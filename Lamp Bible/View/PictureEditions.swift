import Combine
import LampCore
import LampModuleKit
import SwiftUI

extension LampPictureEdition {
    /// Whether the dictionary is here as the app's own copy alone. It reads
    /// the library, so it is never asked on the main thread.
    ///
    /// Never until sync is claimed, the last step of the move to the library:
    /// before that, pictures aren't read from where the library puts them.
    func isOffered(in database: ModuleDatabase, bundle: BundledModuleDatabase = .shared) throws -> Bool {
        guard database.isSyncClaimed else { return false }
        var installed = try database.phone.installedModules().filter { $0.module.kind == .dictionary }.map(\.module.id)
        // The list leaves out a file that can't be read, which has the ID all
        // the same.
        let library = database.phone.library, file = LibraryConversion.archive(of: moduleID, in: library.rootURL)
        if library.installedDatabaseURL(moduleID: moduleID) != nil || FileManager.default.fileExists(atPath: file.path) {
            installed.append(moduleID)
        }
        return isOffered(bundledDictionaryIDs: bundle.lexicons().map(\.moduleId), installedDictionaryIDs: installed)
    }

    @concurrent func checkOffered(in database: ModuleDatabase, bundle: BundledModuleDatabase = .shared) async throws -> Bool {
        try isOffered(in: database, bundle: bundle)
    }
}

extension ModuleSyncManager {
    /// Installs a picture edition, and says what became of its pictures. Nil,
    /// with nothing changed, if the dictionary has come another way. It waits for a pass under way,
    /// which can be the one bringing it. `begin` is called once there is
    /// nothing left to wait for, and until then cancelling the task leaves
    /// everything as it was. `since` is the door's count from when the reader
    /// asked: nothing is installed if a wipe has come since.
    @MainActor func installPictures(
        of edition: LampPictureEdition, from file: URL, since: Int,
        bundle: BundledModuleDatabase = .shared, begin: () -> Void
    ) async throws -> LampModuleMediaReport? {
        let ticket = UUID()
        return try await withTaskCancellationHandler {
            try await LibrarySyncPass.withPassGate(self, waiting: true, ticket: ticket, schedule: {
                Task { await scheduleLibraryPass() }
            }) {
                try Task.checkCancellation()
                try database.personalWrites.check(since: since, holdingGate: true)
                begin()
                guard try await edition.checkOffered(in: database, bundle: bundle) else { return nil }
                let installed = try await database.phone.library.installReporting(pictureEdition: edition, from: file)
                await database.phone.refreshAfterChange()
                return installed?.media
            }
        } onCancel: {
            Task { @MainActor in LibrarySyncPass.stopWaiting(ticket) }
        }
    }
}

/// One picture edition's download, from the reader's tap to its install. Kept
/// outside the views, so leaving the article doesn't stop it. It gives way to
/// the dictionary coming by sync or from the reader's own file meanwhile.
///
/// It lasts as long as the app runs. Suspended, the app keeps the download
/// only while the connection holds; one that drops ends it as a failure.
@MainActor @Observable
final class PictureEditionDownload {
    enum State: Equatable {
        case offered
        case downloading(Double)
        /// For a sync pass, which the install never runs beside.
        case waiting
        case installing
        case installed
        case failed(String)
    }

    let edition: LampPictureEdition
    private(set) var state = State.offered
    @ObservationIgnored private var task: Task<State, Never>?
    /// Which download the ticks of progress belong to. A cancelled one can
    /// still have some to come.
    @ObservationIgnored private var attempt = 0
    /// It came another way, and what is on screen may not know.
    @ObservationIgnored private var isUnannounced = false

    typealias Install = (_ file: URL, _ since: Int, _ begin: () -> Void) async throws -> LampModuleMediaReport?
    private let isOffered: () async throws -> Bool
    private let isHere: () -> Bool
    private let fetch: OfferedModuleDownload.Fetch
    private let install: Install
    private let endedNow: () -> Int
    private let changed: @MainActor () -> Void
    private let askForPass: () async -> Void

    private static let shared = LampPictureEdition.all.map { PictureEditionDownload($0) }

    static func of(_ edition: LampPictureEdition) -> PictureEditionDownload {
        shared.first { $0.edition == edition } ?? PictureEditionDownload(edition)
    }

    /// `fetch` is given no storefront to ask about: these are offered in
    /// every country.
    init(
        _ edition: LampPictureEdition, manager: @escaping () -> ModuleSyncManager = { .shared },
        bundle: @escaping () -> BundledModuleDatabase = { .shared },
        fetch: @escaping OfferedModuleDownload.Fetch = { try await LampModuleDownload().fetch($0, progress: $1) },
        install: Install? = nil,
        changed: @escaping @MainActor () -> Void = PictureEditionDownload.announce,
        askForPass: (() async -> Void)? = nil
    ) {
        self.edition = edition
        isOffered = { try await edition.checkOffered(in: manager().database, bundle: bundle()) }
        // The list as last read, which the main thread never waits for.
        isHere = {
            manager().database.phone.installedModuleFiles?.contains {
                $0.module.kind == .dictionary && LampExactID.same($0.module.id, edition.moduleID)
            } == true
        }
        self.fetch = fetch
        self.install = install ?? {
            try await manager().installPictures(of: edition, from: $0, since: $1, bundle: bundle(), begin: $2)
        }
        endedNow = { manager().database.personalWrites.count }
        self.changed = changed
        self.askForPass = askForPass ?? { await manager().scheduleLibraryPass() }
    }

    /// As a pass says it of the dictionaries it changed.
    static func announce() {
        NotificationCenter.default.post(
            name: .libraryModulesDidChange, object: nil,
            userInfo: [LibraryModulesChange.typesKey: Set([ModuleType.dictionary])]
        )
    }

    /// Starts it, or joins the one under way. The value is how it ended.
    @discardableResult func start() -> Task<State, Never> {
        if let task { return task }
        state = .downloading(0)
        attempt += 1
        isUnannounced = false
        let since = endedNow()
        let watch = NotificationCenter.default.publisher(for: .libraryModulesDidChange)
            .merge(with: NotificationCenter.default.publisher(for: .personalDataWiped))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notice in
                MainActor.assumeIsolated {
                    guard let self, self.stopIfOver(since: since) else { return }
                    // Word of something else tells an open article nothing of
                    // a file the reader opened, which is listed without any.
                    if self.isHere(), !DictionariesView.shouldRefresh(for: notice) { self.isUnannounced = true }
                }
            }
        let task = Task { [attempt] in
            let end = await run(attempt, since: since)
            watch.cancel()
            state = end
            self.task = nil
            if isUnannounced { changed() }
            return end
        }
        self.task = task
        return task
    }

    /// Nothing is left behind. An install already begun is let finish.
    func cancel() {
        switch state {
        case .downloading, .waiting: task?.cancel()
        default: break
        }
    }

    /// The installed copy has been removed since, so the offer stands again.
    func isOfferedAgain() {
        if state == .installed { state = .offered }
    }

    /// Whether there is nothing left to download for: the dictionary has come
    /// another way, or a wipe has. Stops it then.
    private func stopIfOver(since: Int) -> Bool {
        guard isHere() || endedNow() != since else { return false }
        cancel()
        return true
    }

    private func run(_ attempt: Int, since: Int) async -> State {
        do {
            // It may have come since it was offered.
            guard try await isOffered() else {
                isUnannounced = true
                return .offered
            }
            try Task.checkCancellation()
            let outcome = try await fetch(edition.download) { [weak self] fraction in
                Task { @MainActor in self?.received(fraction, of: attempt, since: since) }
            }
            defer { if case .ready(let file) = outcome { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard case .ready(let file) = outcome else { return .failed(Self.message(for: outcome)) }
            state = .waiting
            guard let pictures = try await install(file, since, { state = .installing }) else {
                isUnannounced = true
                return .offered
            }
            changed()
            sayLeftOut(of: pictures)
            await askForPass()
            return .installed
        } catch is CancellationError {
            return .offered
        } catch PersonalWriteEnded.wiped {
            return .offered
        } catch {
            print("PictureEditionDownload: \(edition.moduleID) not installed: \(PhoneLibrary.errorCase(error))")
            return .failed(Self.message(for: error))
        }
    }

    /// The offer goes once the pictures are in, so any left out are said over
    /// whatever screen is up.
    private func sayLeftOut(of pictures: LampModuleMediaReport) {
        let count = pictures.files.count { if case .leftAlone = $0.outcome { true } else { false } }
        guard count > 0 else { return }
        Notice.say("Added the pictures to “\(edition.download.name)”",
                   "\(count.formatted()) of them couldn’t be put in place.")
    }

    private func received(_ fraction: Double, of attempt: Int, since: Int) {
        guard attempt == self.attempt, case .downloading(let shown) = state,
              Int(fraction * 100) > Int(shown * 100) else { return }
        // A file the reader opened themselves is listed without a notice.
        if stopIfOver(since: since) { isUnannounced = isHere() } else { state = .downloading(fraction) }
    }

    static func message(for outcome: LampModuleDownload.Outcome) -> String {
        switch outcome {
        case .ready: ""
        case .offline: "You’re offline. Connect to the internet, then try again."
        case .damaged: "The download didn’t arrive whole. Try again."
        case .notOfferedHere, .regionUnknown, .tryLater: later
        }
    }

    /// The device's files refuse for want of space, as a rule. Lamp's own
    /// errors say something else is wrong.
    static func message(for error: Error) -> String {
        switch error {
        case LampLibraryError.insufficientSpace: OfferedModuleDownload.notSaved(on: UIDevice.current.kindName)
        case is LampLibraryError, is PhoneLibrary.ReadError, is PersonalWriteEnded: later
        default: OfferedModuleDownload.notSaved(on: UIDevice.current.kindName)
        }
    }

    private static let later = "The pictures aren’t available right now. Try again later."
}

/// The offer of a dictionary's pictures, at the head of its articles, and how
/// the download is going.
struct PictureEditionRow: View {
    let download: PictureEditionDownload
    @Environment(\.locale) private var locale

    private var edition: LampPictureEdition { download.edition }
    private var name: String { edition.download.name }
    private static let identifier = "lamp.dictionary.pictures"

    var body: some View {
        ZStack(alignment: .leading) {
            switch download.state {
            case .offered:
                let (pictures, size) = Self.summary(of: edition, locale: locale)
                row {
                    Text("\(pictures) · \(size)")
                        .accessibilityLabel("\(name): \(pictures), \(size)")
                } control: { start }
            case .failed(let message):
                row {
                    Text("\(Image(systemName: "exclamationmark.triangle")) \(message)")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("\(name): \(message)")
                        .accessibilityIdentifier(Self.identifier + ".failure")
                } control: { start }
            case .downloading(let fraction):
                row {
                    ProgressView(value: fraction) { Text("Downloading pictures…") }
                        .frame(maxWidth: 280)
                        .accessibilityLabel("Downloading pictures, \(name)")
                        .accessibilityIdentifier(Self.identifier + ".progress")
                } control: { cancel }
            case .waiting:
                row {
                    Text("Waiting to add the pictures…")
                        .accessibilityLabel("Waiting to add the pictures, \(name)")
                } control: { cancel }
            // Until the article is read again from the installed copy.
            case .installing, .installed:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Adding the pictures…")
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Adding the pictures, \(name)")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.disabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Self.identifier)
    }

    /// "153 pictures" and "64 MB download", in the reader's digits.
    static func summary(of edition: LampPictureEdition, locale: Locale) -> (pictures: String, size: String) {
        let megabytes = Int((Double(edition.download.size) / 1_000_000).rounded())
        let number = IntegerFormatStyle<Int>.number.locale(locale)
        return ("\(edition.pictureCount.formatted(number)) pictures", "\(megabytes.formatted(number)) MB download")
    }

    private var start: some View {
        button("Download Pictures") { download.start() }
            .accessibilityLabel("Download Pictures, \(name)")
            .accessibilityIdentifier(Self.identifier + ".download")
    }

    private var cancel: some View {
        button("Cancel") { download.cancel() }
            .accessibilityLabel("Cancel, \(name) pictures")
            .accessibilityIdentifier(Self.identifier + ".cancel")
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.medium).multilineTextAlignment(.leading)
                .foregroundStyle(Color.accentColor)
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
    }

    /// Side by side where both fit on a line, as beside each other on a wide
    /// page, and otherwise one above the other.
    private func row(@ViewBuilder _ words: () -> some View, @ViewBuilder control: () -> some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                words()
                control()
            }
            VStack(alignment: .leading, spacing: 0) {
                words()
                control()
            }
        }
    }
}

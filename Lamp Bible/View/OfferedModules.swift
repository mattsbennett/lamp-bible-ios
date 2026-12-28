import Combine
import LampCore
import LampModuleKit
import StoreKit
import SwiftUI

/// The App Store country this device buys in, which decides what may be
/// offered; nil when the store can't say.
enum AppStorefront {
    static func countryCode() async -> String? {
        #if DEBUG && targetEnvironment(simulator)
        // The simulator's store has no country of its own to test with.
        if let code = UserDefaults.standard.string(forKey: "lamp-storefront") { return code }
        #endif
        return await Storefront.current?.countryCode
    }

    /// The code if it is one as StoreKit gives them, "USA". Any other says
    /// no more than none at all.
    static func known(_ code: String?) -> String? {
        code?.wholeMatch(of: /[A-Z]{3}/) == nil ? nil : code
    }
}

/// One offered module's download, from the reader's tap to its install. Kept
/// outside the views, so leaving Bibles doesn't stop it. It gives way to the
/// module arriving by sync or from the reader's own file meanwhile.
@MainActor @Observable
final class OfferedModuleDownload {
    enum State: Equatable {
        case offered
        case downloading(Double)
        case installing
        case installed
        case failed(String)
    }

    let module: LampOfferedModule
    private(set) var state = State.offered
    private var task: Task<State, Never>?

    typealias Fetch = (LampOfferedModule, @escaping @Sendable (Double) -> Void) async throws -> LampModuleDownload.Outcome
    /// Which download the ticks of progress belong to. A cancelled one can
    /// still have some to come.
    private var attempt = 0

    private let storefront: () async -> String?
    private let isHeld: () throws -> Bool
    private let fetch: Fetch
    /// False when it had come another way, and nothing was installed.
    typealias Install = (_ file: URL, _ since: Int, _ isHeld: () throws -> Bool) async throws -> Bool
    private let install: Install
    private let endedNow: () -> Int
    private let downloaded: () async -> Void
    private let asked: () -> Void

    /// Whether it is here can't be told yet, so it isn't put over one that
    /// may be.
    private struct CannotTell: Error {}

    private static let shared = LampOfferedModule.all.map { OfferedModuleDownload($0) }

    static func of(_ module: LampOfferedModule) -> OfferedModuleDownload {
        shared.first { $0.module == module } ?? OfferedModuleDownload(module)
    }

    /// `endedNow`: what this device has ended (`PersonalWriteDoor.count`).
    init(
        _ module: LampOfferedModule,
        storefront: @escaping () async -> String? = AppStorefront.countryCode,
        isHeld: (() throws -> Bool)? = nil,
        fetch: @escaping Fetch = { try await LampModuleDownload().fetch($0, progress: $1) },
        install: @escaping Install = { try await ModuleSyncManager.shared.installOffered(from: $0, since: $1, isHeld: $2) },
        endedNow: @escaping () -> Int = { ModuleDatabase.shared.personalWrites.count },
        downloaded: (() async -> Void)? = nil,
        asked: (() -> Void)? = nil
    ) {
        self.module = module
        self.storefront = storefront
        let isHeld = isHeld ?? { try Self.isHeld(module) }
        self.isHeld = { do { return try isHeld() } catch { throw CannotTell() } }
        self.fetch = fetch
        self.install = install
        self.endedNow = endedNow
        self.downloaded = downloaded ?? { await Self.downloaded(module) }
        self.asked = asked ?? { OfferedModuleQuestion.shared.answer(.download(module)) }
    }

    /// Throws while the library can't say.
    nonisolated static func isHeld(_ module: LampOfferedModule, in database: TranslationDatabase = .shared) throws -> Bool {
        try database.resolvedID(module.id) != nil
    }

    var isUnderWay: Bool { task != nil }

    /// Starts it, or joins the one under way. The value is how it ended.
    /// Asked for here, it needs no question, in this window or another.
    @discardableResult func start() -> Task<State, Never> {
        asked()
        if let task { return task }
        state = .downloading(0)
        attempt += 1
        // Heard from before the first look at whether it is here.
        let watch = NotificationCenter.default.publisher(for: .translationsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.stopIfHeld() } }
        // A wipe can come before the install, which began here.
        let since = endedNow()
        let task = Task { [attempt] in
            let end = await run(attempt, since: since)
            watch.cancel()
            state = end
            self.task = nil
            return end
        }
        self.task = task
        return task
    }

    /// Nothing is left behind. An install already begun is let finish.
    func cancel() {
        if case .downloading = state { task?.cancel() }
    }

    /// It came another way, so there is nothing left to download.
    private func stopIfHeld() {
        if (try? isHeld()) == true { cancel() }
    }

    private func run(_ attempt: Int, since: Int) async -> State {
        do {
            // It may have come by sync since it was offered.
            guard try !isHeld() else { return .offered }
            let storefront = AppStorefront.known(await storefront())
            try Task.checkCancellation()
            guard module.isOffered(inStorefront: storefront) else {
                return .failed(Self.message(for: storefront == nil ? .regionUnknown : .notOfferedHere, module: module))
            }
            let outcome = try await fetch(module) { [weak self] fraction in
                Task { @MainActor in self?.received(fraction, of: attempt) }
            }
            defer { if case .ready(let file) = outcome { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard case .ready(let file) = outcome else {
                return .failed(Self.message(for: outcome, module: module))
            }
            state = .installing
            guard try await install(file, since, isHeld) else { return .offered }
            await downloaded()
            return .installed
        } catch is CancellationError {
            return .offered
        } catch is CannotTell {
            return .failed(Self.message(for: .tryLater, module: module))
        } catch let error as ModuleDatabase.KindNotReady {
            return .failed(error.localizedDescription)
        } catch {
            print("OfferedModuleDownload: \(module.id) not installed: \(type(of: error))")
            return .failed(Self.notSaved(on: UIDevice.current.kindName))
        }
    }

    private func received(_ fraction: Double, of attempt: Int) {
        guard attempt == self.attempt, case .downloading(let shown) = state, fraction > shown else { return }
        state = .downloading(fraction)
    }

    static func notSaved(on device: String) -> String {
        "Lamp couldn’t save the download. Check that this \(device) has free space, then try again."
    }

    static func message(for outcome: LampModuleDownload.Outcome, module: LampOfferedModule) -> String {
        switch outcome {
        case .ready: ""
        case .offline: "You’re offline. Connect to the internet, then try again."
        case .notOfferedHere: "Lamp doesn’t offer the \(module.name) in your country."
        case .regionUnknown: "Lamp couldn’t tell which country you’re in, so it can’t offer this download."
        case .damaged: "The download didn’t arrive whole. Try again."
        case .tryLater: "The download isn’t available right now. Try again later."
        }
    }

    /// Shown again if the reader had hidden it: they have asked for it now.
    private static func downloaded(_ module: LampOfferedModule) async {
        await Task.detached {
            try? UserDatabase.shared.updateSettingsIfChanged { settings in show(module, in: &settings) }
        }.value
    }

    nonisolated static func show(_ module: LampOfferedModule, in settings: inout UserSettings) {
        let aliases = Dictionary(uniqueKeysWithValues: LampTranslationID.equivalents(of: module.id).map { ($0, module.id) })
        ModuleSettingsView.VisibilityEdit(
            field: \.hiddenTranslations, installed: [], id: module.id, hide: false, aliases: aliases
        ).apply(to: &settings)
    }
}

extension LampOfferedModule {
    /// "10 MB".
    var sizeName: String { "\(Int((Double(size) / 1_000_000).rounded())) MB" }
}

/// An offered module in Bibles, under the translations already here.
struct OfferedModuleRow: View {
    let download: OfferedModuleDownload

    private var module: LampOfferedModule { download.module }
    private var identifier: String { "lamp.bibles.offer." + module.id }

    var body: some View {
        switch download.state {
        case .offered, .installed: offer(nil)
        case .failed(let message): offer(message)
        case .downloading(let fraction):
            HStack {
                words {
                    ProgressView(value: fraction) {
                        Text("Downloading…").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier(identifier + ".progress")
                }
                Spacer()
                Button("Cancel") { download.cancel() }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(identifier + ".cancel")
            }
        case .installing:
            HStack {
                words { Text("Installing…").font(.subheadline).foregroundStyle(.secondary) }
                Spacer()
                ProgressView()
            }
        }
    }

    private func offer(_ failure: String?) -> some View {
        Button { download.start() } label: {
            HStack {
                words {
                    Text("Free download · \(module.sizeName)").font(.subheadline).foregroundStyle(.secondary)
                    if let failure {
                        // Not a `Label`, which a list gives a wide column for its icon.
                        Text("\(Image(systemName: "exclamationmark.triangle")) \(failure)")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityIdentifier(identifier + ".failure")
                    }
                }
                Spacer()
                Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Download \(module.name)")
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func words(@ViewBuilder _ status: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(module.abbreviation).font(.headline)
            Text(module.name)
            status()
        }
    }
}

/// What a reader who had chosen an offered module is told, once, when it
/// isn't here: that it can be downloaded, or that it isn't offered.
enum OfferedModulePrompt: Equatable {
    case download(LampOfferedModule)
    case notOffered(LampOfferedModule)

    var module: LampOfferedModule {
        switch self { case .download(let module), .notOffered(let module): module }
    }

    /// `window`: what the window's reader was on. That counts for nothing
    /// once the reader has hidden the module, though the saved default does.
    /// With no storefront known it waits until there is one.
    static func due(
        settings: UserSettings, window: [String], storefront: String?,
        defaults: UserDefaults = .standard, database: TranslationDatabase = .shared
    ) -> Self? {
        let hidden = Array(LampModuleSelection.identifiers(in: settings.hiddenTranslations))
        guard let storefront = AppStorefront.known(storefront),
              let module = LampOfferedModule.all.first(where: {
                  $0.isHeld(among: [settings.readerTranslationId] + ($0.isHeld(among: hidden) ? [] : window))
              }),
              !defaults.bool(forKey: answeredKey(module)), !database.mayHold(module) else { return nil }
        return module.isOffered(inStorefront: storefront) ? .download(module) : .notOffered(module)
    }

    func isAnswered(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Self.answeredKey(module))
    }

    func answered(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: Self.answeredKey(module))
    }

    private static func answeredKey(_ module: LampOfferedModule) -> String { "offeredModuleAnswered." + module.id }
}

/// The one prompt up in all the app's windows, and the window it is up in.
@MainActor @Observable
final class OfferedModuleQuestion {
    static let shared = OfferedModuleQuestion()

    private(set) var prompt: OfferedModulePrompt?
    private(set) var window: UUID?

    /// Asks in `window` what is due there, once nothing covers it and no
    /// other window is asking. Until then it looks again each `pause`, as
    /// long as something is due. Never over the download it would offer, nor
    /// once it has been answered, which can be while this looks.
    func ask(
        in window: UUID, isCovered: () -> Bool, pause: Duration = .seconds(1),
        defaults: UserDefaults = .standard, database: TranslationDatabase = .shared,
        isUnderWay: @MainActor (LampOfferedModule) -> Bool = { OfferedModuleDownload.of($0).isUnderWay },
        due: () async -> OfferedModulePrompt?
    ) async {
        while self.window != window, let due = await due(), !Task.isCancelled {
            if self.window == nil, !isCovered(), !due.isAnswered(in: defaults), !isUnderWay(due.module),
               !database.mayHold(due.module) {
                self.window = window
                prompt = due
                return
            }
            try? await Task.sleep(for: pause)
        }
    }

    /// For every window, and for good.
    func answer(_ prompt: OfferedModulePrompt, in defaults: UserDefaults = .standard) {
        prompt.answered(in: defaults)
        close()
    }

    /// Still to be answered, here or in another window.
    func leave(_ window: UUID) {
        if self.window == window { close() }
    }

    /// It has come another way, so there is nothing to ask.
    func closeIfHeld(in database: TranslationDatabase = .shared) {
        if let prompt, database.holds(prompt.module) { close() }
    }

    private func close() {
        prompt = nil
        window = nil
    }
}

private struct OfferedModulePrompts: ViewModifier {
    @SceneStorage("readerTranslationId") private var shown = ""
    @SceneStorage("readerWaitingTranslationId") private var waiting = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var question = OfferedModuleQuestion.shared
    @State private var window = UUID()
    @State private var presentations = PresentationProbe.Place()
    @State private var toast: LampToast?

    private var prompt: OfferedModulePrompt? { question.window == window ? question.prompt : nil }

    func body(content: Content) -> some View {
        content
            .background { PresentationProbe(place: presentations).accessibilityHidden(true) }
            .task(id: scenePhase) {
                guard scenePhase == .active, let storefront = await AppStorefront.countryCode() else { return }
                await question.ask(in: window, isCovered: {
                    presentations.isCovered || TopAlert.isUp || SyncCoordinator.shared.libraryMoveOffered
                }) {
                    let window = [waiting, shown]
                    return await Task.detached {
                        OfferedModulePrompt.due(settings: UserDatabase.shared.getSettings(), window: window, storefront: storefront)
                    }.value
                }
            }
            .onChange(of: scenePhase) { if scenePhase == .background { question.leave(window) } }
            .onDisappear { question.leave(window) }
            .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in question.closeIfHeld() }
            .alert(
                title, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { question.leave(window) } }), presenting: prompt
            ) { prompt in
                switch prompt {
                case .download(let module):
                    Button("Download") {
                        question.answer(prompt)
                        download(module)
                    }
                    Button("Not Now", role: .cancel) { question.answer(prompt) }
                case .notOffered:
                    Button("OK", role: .cancel) { question.answer(prompt) }
                }
            } message: { prompt in
                Text(Self.message(prompt))
            }
            .lampToast($toast)
    }

    private var title: String {
        switch prompt {
        case .download(let module): "Download the \(module.name)?"
        case .notOffered(let module): "The \(module.name) Isn’t Available"
        case nil: ""
        }
    }

    static func message(_ prompt: OfferedModulePrompt) -> String {
        switch prompt {
        case .download(let module):
            "It’s now a free \(module.sizeName) download instead of part of the app. Until you have it, Lamp opens the Berean Standard Bible. You can also download it later from Bibles."
        case .notOffered(let module):
            "Lamp doesn’t offer the \(module.name) in your country. The American Standard Version, its 1901 revision, comes with Lamp: choose it in Bibles."
        }
    }

    private func download(_ module: LampOfferedModule) {
        Task {
            switch await OfferedModuleDownload.of(module).start().value {
            case .installed:
                toast = LampToast(title: "\(module.name) Downloaded")
            case .failed(let message):
                toast = LampToast(title: "\(module.name) Not Downloaded", message: message,
                                  systemImage: "exclamationmark.circle.fill", isError: true, seconds: 8)
            default: break
            }
        }
    }
}

/// Whether a sheet, an alert or a cover is over the window this is in,
/// whichever screen put it there.
private struct PresentationProbe: UIViewRepresentable {
    final class Place {
        weak var view: UIView?

        /// Covered, too, while it is in no window.
        @MainActor var isCovered: Bool {
            func presents(_ controller: UIViewController) -> Bool {
                controller.presentedViewController != nil || controller.children.contains(where: presents)
            }
            return view?.window?.rootViewController.map(presents) ?? true
        }
    }

    let place: Place

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        place.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { place.view = view }
}

extension View {
    func offeringChosenModules() -> some View { modifier(OfferedModulePrompts()) }
}

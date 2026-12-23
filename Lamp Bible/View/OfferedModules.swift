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
}

/// One offered module's download, from the reader's tap to its install. Kept
/// outside the views, so leaving Bibles doesn't stop it.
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
    private let storefront: () async -> String?
    private let isHeld: () -> Bool
    private let fetch: Fetch
    private let install: (URL) async throws -> Void

    private static let shared = LampOfferedModule.all.map { OfferedModuleDownload($0) }

    static func of(_ module: LampOfferedModule) -> OfferedModuleDownload {
        shared.first { $0.module == module } ?? OfferedModuleDownload(module)
    }

    init(
        _ module: LampOfferedModule,
        storefront: @escaping () async -> String? = AppStorefront.countryCode,
        isHeld: (() -> Bool)? = nil,
        fetch: @escaping Fetch = { try await LampModuleDownload().fetch($0, progress: $1) },
        install: ((URL) async throws -> Void)? = nil
    ) {
        self.module = module
        self.storefront = storefront
        self.isHeld = isHeld ?? { TranslationDatabase.shared.mayHold(module) }
        self.fetch = fetch
        self.install = install ?? { try await Self.install(module, from: $0) }
    }

    /// Starts it, or joins the one under way. The value is how it ended.
    @discardableResult func start() -> Task<State, Never> {
        if let task { return task }
        state = .downloading(0)
        let task = Task {
            let end = await run()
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

    private func run() async -> State {
        // It may have come by sync since it was offered.
        guard !isHeld() else { return .installed }
        do {
            let storefront = await storefront()
            guard module.isOffered(inStorefront: storefront) else {
                return .failed(Self.message(for: storefront == nil ? .regionUnknown : .notOfferedHere, module: module))
            }
            let outcome = try await fetch(module) { [weak self] fraction in
                Task { @MainActor in self?.received(fraction) }
            }
            guard case .ready(let file) = outcome else {
                return .failed(Self.message(for: outcome, module: module))
            }
            defer { try? FileManager.default.removeItem(at: file) }
            try Task.checkCancellation()
            state = .installing
            do { try await install(file) } catch {
                // Copying it on to the synced library can fail with it installed here.
                guard isHeld() else { throw error }
            }
            return .installed
        } catch is CancellationError {
            return .offered
        } catch {
            print("OfferedModuleDownload: \(module.id) not installed: \(type(of: error))")
            return .failed("The \(module.name) couldn’t be saved on this device.")
        }
    }

    private func received(_ fraction: Double) {
        if case .downloading(let shown) = state, fraction > shown { state = .downloading(fraction) }
    }

    static func message(for outcome: LampModuleDownload.Outcome, module: LampOfferedModule) -> String {
        switch outcome {
        case .ready: ""
        case .offline: "Connect to the internet to download it."
        case .notOfferedHere: "Lamp doesn’t offer the \(module.name) in your country or region."
        case .regionUnknown: "Lamp couldn’t tell which country or region you’re in, so nothing was downloaded."
        case .damaged: "The download arrived damaged, so it wasn’t installed."
        case .tryLater: "The download isn’t available right now, so try again later."
        }
    }

    /// Shown again if the reader had hidden it: they have asked for it now.
    /// Nor are they asked about it after deleting it themself.
    private static func install(_ module: LampOfferedModule, from file: URL) async throws {
        try await ModuleSyncManager.shared.importModuleFromFile(url: file, moduleType: .translation)
        OfferedModulePrompt.download(module).answered()
        try? UserDatabase.shared.updateSettingsIfChanged { settings in show(module, in: &settings) }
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

    /// `chosen`: the saved default, and what the window's reader was on.
    /// With no storefront known it waits for a launch that has one.
    static func due(
        chosen: [String], storefront: String?, defaults: UserDefaults = .standard, database: TranslationDatabase = .shared
    ) -> Self? {
        guard let storefront,
              let module = LampOfferedModule.all.first(where: { $0.isHeld(among: chosen) }),
              !defaults.bool(forKey: answeredKey(module)), !database.mayHold(module) else { return nil }
        return module.isOffered(inStorefront: storefront) ? .download(module) : .notOffered(module)
    }

    func answered(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: Self.answeredKey(module))
    }

    private static func answeredKey(_ module: LampOfferedModule) -> String { "offeredModuleAnswered." + module.id }
}

private struct OfferedModulePrompts: ViewModifier {
    @SceneStorage("readerTranslationId") private var shown = ""
    @SceneStorage("readerWaitingTranslationId") private var waiting = ""
    @State private var prompt: OfferedModulePrompt?
    @State private var toast: LampToast?

    func body(content: Content) -> some View {
        content
            .task {
                let storefront = await AppStorefront.countryCode()
                let scene = [waiting, shown]
                let due = await Task.detached {
                    OfferedModulePrompt.due(
                        chosen: scene + [UserDatabase.shared.getSettings().readerTranslationId], storefront: storefront
                    )
                }.value
                if !Task.isCancelled { prompt = due }
            }
            .alert(title, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }), presenting: prompt) { prompt in
                switch prompt {
                case .download(let module):
                    Button("Download") {
                        prompt.answered()
                        download(module)
                    }
                    Button("Not Now", role: .cancel) { prompt.answered() }
                case .notOffered:
                    Button("OK", role: .cancel) { prompt.answered() }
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
            "Lamp doesn’t offer the \(module.name) in your country or region. The American Standard Version, its 1901 revision, comes with Lamp: choose it in Bibles."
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

extension View {
    func offeringChosenModules() -> some View { modifier(OfferedModulePrompts()) }
}

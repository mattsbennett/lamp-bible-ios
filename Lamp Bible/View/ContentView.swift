//
//  ContentView.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2023-10-14.
//

import SwiftUI
import LampCore
import LampModuleKit

/// A full-screen book or deck, or a form, covers the scene's presenter. Host
/// links on the visible view so opening one leaves what covers it in place.
struct LinkedSheetHost: View {
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.positions) private var positions
    @State private var host = AppNavigator.CoverHost()
    var isRoot = false
    /// The editor it's on, for a link to its writing to come back to.
    var editor: AppNavigator.Editor?

    var body: some View {
        Color.clear
            .onAppear {
                guard !isRoot else { navigator?.isRoot(on: host); return }
                host.editor = editor
                host.position = positions.last { $0.navigator === navigator } ?? AppNavigator.Position(navigator)
                navigator?.coverAppeared(host)
            }
            .background { Marker(mark: host) }
            .background {
                if let navigator, let sheet = navigator.sheet(on: isRoot ? nil : host.id) {
                    // Keep the binding with its own presenter throughout dismissal.
                    Color.clear
                        .sheet(isPresented: navigator.isPresented(sheet.id)) {
                            linkedContent(sheet)
                                .background { Marker(mark: sheet.mark) }
                                .positioned(in: navigator) { $0.sheet = sheet.id }
                        }
                        .id(sheet.id)
                }
            }
    }

    @ViewBuilder
    private func linkedContent(_ presentation: AppNavigator.Presentation) -> some View {
        switch presentation.item {
        case .writing(let linked):
            LinkedWritingSheet(linked: linked)
        case .readerChat:
            ReaderChatSheet()
        case .importedDecks:
            DeckLibraryView().presentationDetents([.large])
        case .commentary(let page):
            LinkedReferenceSheet { reader in
                CommentaryLinkSheet(
                    root: page, translationID: reader, readerTranslationID: reader,
                    onNavigateToVerse: { openReader(at: $0, in: reader) }
                )
            }
        case .article(let place):
            LinkedReferenceSheet { reader in
                DictionaryArticleSheet(
                    root: .article(place), translationID: reader, readerTranslationID: reader,
                    onNavigateToVerse: { openReader(at: $0, in: reader) }
                )
            }
        }
    }

    /// In this window, whichever was used last.
    private func openReader(at verse: Int, in translationID: String) {
        navigator?.open(ContentView.reader(verseID: verse, translationID: translationID, planMode: false))
    }
}

struct Marker: UIViewRepresentable {
    let mark: AppNavigator.Mark

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        mark.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

/// The window scene a view is in, once it is, and each time its window
/// becomes the one in use.
struct WindowSceneReader: UIViewRepresentable {
    let found: (UIWindowScene) -> Void
    var used: () -> Void = {}

    final class Reader: UIView {
        var found: ((UIWindowScene) -> Void)?
        var used: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            if let scene = window.windowScene { found?(scene) }
            if window.isKeyWindow { used?() }
            NotificationCenter.default.addObserver(
                self, selector: #selector(becameKey), name: UIWindow.didBecomeKeyNotification, object: window)
        }

        @objc private func becameKey() { used?() }
    }

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.isUserInteractionEnabled = false
        view.found = found
        view.used = used
        return view
    }

    func updateUIView(_ view: Reader, context: Context) {}
}

/// Use the scene's last translation. A scene without one needs the saved default.
struct LinkedReferenceSheet<Content: View>: View {
    @SceneStorage("readerTranslationId") private var sceneTranslation = ""
    @State private var savedTranslation: String?
    let content: (String) -> Content

    var body: some View {
        if !sceneTranslation.isEmpty {
            content(sceneTranslation)
        } else if let savedTranslation {
            content(savedTranslation)
        } else {
            ProgressView().task {
                let translation = await Task.detached { UserDatabase.shared.getSettings().readerTranslation }.value
                guard !Task.isCancelled else { return }
                savedTranslation = translation
            }
        }
    }
}

/// Keeps the window's translation one that can be read while no reader is
/// open to do it: the screens that name it ask for its text. An open reader
/// changes its own, with the passage it shows.
struct SceneTranslationUpdates: ViewModifier {
    @SceneStorage("readerTranslationId") private var shown = ""
    @SceneStorage("readerWaitingTranslationId") private var waiting = ""
    let readerIsOpen: () -> Bool

    func body(content: Content) -> some View {
        content
            .onAppear(perform: update)
            .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in update() }
    }

    private func update() {
        guard !readerIsOpen(),
              let scene = Self.update(.init(shown: shown, waiting: waiting), database: .shared) else { return }
        shown = scene.shown
        waiting = scene.waiting
    }

    /// Nil for a window that has had no reader, or whose choice isn't a
    /// module Lamp offers.
    nonisolated static func update(
        _ window: ReaderView.SceneTranslation, database: TranslationDatabase
    ) -> ReaderView.SceneTranslation? {
        guard !window.shown.isEmpty,
              LampOfferedModule.named(window.waiting.isEmpty ? window.shown : window.waiting) != nil else { return nil }
        return ReaderView.sceneTranslation(restored: window, preferred: "", database: database)
    }
}

struct ContentView: View {
    @State private var showingPicker = false
    @State private var date = Date.now
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared
    @State private var importAlertMessage: String?
    @State private var showingImportAlert = false
    @State private var selectedWritingModule: String?
    @State private var devotionalImportPreview: LampFilePreview?
    @State private var stagedDevotionalURL: URL?
    /// What this device had ended before that file was read.
    @State private var stagedSince = 0
    @State private var devotionalModules: [Module] = []
    @State private var showingDevotionalImport = false
    /// A finished import, said without an alert to dismiss.
    @State private var importToast: LampToast?
    @State private var unstored = WritingSaveLine.Unstored()
    /// What the iCloud Import/Writing folder holds that's new, offered
    /// for review.
    @State private var dropFolderImport: PendingWritingImport?
    @State private var navigator = AppNavigator()
    @Environment(\.scenePhase) private var scenePhase

    /// An iPhone's one window, asked for by a book's reader over it, is in
    /// front already.
    private static func bringForward(_ scene: UIWindowScene?, failed: @escaping @MainActor () -> Void) -> Bool {
        guard let scene, scene.activationState != .unattached else { return false }
        guard UIApplication.shared.supportsMultipleScenes else { return true }
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: scene.session)) { error in
            print("Couldn’t bring the writing’s window forward: \(error)")
            Task { @MainActor in failed() }
        }
        return true
    }

    static func reader(verseID: Int, translationID: String?, planMode: Bool) -> AppNavigator.Screen {
        .passage(.init(verseID: verseID, translationID: translationID.map(LampExactID.init), planMode: planMode))
    }

    var body: some View {
        PlanView()
            .lampToast($importToast)
            .offersUnstored(unstored)
            // A writing put back with no writing view of it showing, which
            // would say so itself.
            .onReceive(NotificationCenter.default.publisher(for: .writingPutBack)) { note in
                guard let id = note.userInfo?["id"] as? String, let title = note.userInfo?["title"] as? String,
                      DevotionalView.openWritings[LampExactID(id)] == nil else { return }
                importToast = note.userInfo?["notice"] as? LampToast ?? DevotionalView.putBackNotice(title)
            }
            // Asked for by the person, so nothing's said or offered. Each
            // window lets go of its own; the navigator closes its writings.
            .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
                unstored.forget()
                dropFolderImport = nil
                selectedWritingModule = nil
                showingDevotionalImport = false
            }
            .onChange(of: deepLinkManager.moduleFileDelivery, initial: true) { _, _ in
                Task { await drainImports() }
            }
            // Whatever held the queue back has closed.
            .onChange(of: anotherPresentation) { _, busy in
                guard !busy else { return }
                if devotionalImportPreview != nil {
                    showingDevotionalImport = true
                } else {
                    Task { await drainImports() }
                }
            }
            .onChange(of: OfferedModuleQuestion.shared.prompt) { _, prompt in
                // A scene put away leaves the question too, and offers the
                // folder when it is next in front.
                if prompt == nil, scenePhase == .active { Task { await offerDropFolderImport() } }
            }
            .alert("Import", isPresented: $showingImportAlert) {
                Button("OK") {}
            } message: {
                Text(importAlertMessage ?? "")
            }
            .onChange(of: deepLinkManager.arrival, initial: true) { deepLinkManager.openArrival(in: navigator) }
            .bookPlaceAlert($deepLinkManager.pendingCommentaryAlert)
            .background {
                WindowSceneReader { scene in
                    navigator.belongs(to: .init(
                        scene: scene.session.persistentIdentifier,
                        isInFront: { [weak scene] in scene?.activationState == .foregroundActive },
                        bringForward: { [weak scene] failed in Self.bringForward(scene, failed: failed) }
                    ))
                    // A link can come before its window.
                    DispatchQueue.main.async { deepLinkManager.openArrival(in: navigator) }
                } used: {
                    navigator.windowIsInUse()
                }
            }
            .navigates(with: navigator)
            .modifier(SceneTranslationUpdates { [navigator] in
                navigator.path.contains { if case .passage = $0 { true } else { false } }
            })
            .task { await offerDropFolderImport() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                navigator.keepLooking()
                deepLinkManager.openArrival(in: navigator)
                Task { await offerDropFolderImport() }
                Task { await drainImports() }
            }
            // A scene closed with a writing's preview still up: its sheet
            // never says it was dismissed, and the queue would wait for good.
            .onDisappear {
                if stagedDevotionalURL != nil { writingPreviewDismissed() }
            }
            .sheet(item: $dropFolderImport) { pending in
                WritingImportSheet(
                    pending: pending,
                    modules: devotionalModules,
                    defaultModuleID: defaultDevotionalModuleId,
                    onImport: { itemIDs, moduleID in
                        Task {
                            do {
                                let result = try await WritingImporter.apply(pending, selecting: itemIDs, into: moduleID)
                                // Seen only once it went in: a writing left out
                                // because it changed meanwhile is offered again.
                                if WritingImporter.isComplete(result) { WritingDropFolder.reviewed(pending) }
                                let summary = WritingImporter.summary(of: result)
                                importToast = LampToast(title: summary.title, message: summary.message)
                            } catch PersonalWriteEnded.wiped {
                            } catch {
                                importAlertMessage = "Import failed: \(error.localizedDescription)"
                                showingImportAlert = true
                            }
                        }
                    },
                    onCancel: { WritingDropFolder.reviewed(pending) }
                )
                .interactiveDismissDisabled()
            }
            .sheet(isPresented: $showingDevotionalImport, onDismiss: writingPreviewDismissed) {
                if let preview = devotionalImportPreview {
                    ImportPreviewSheet(
                        preview: preview,
                        devotionalModules: devotionalModules,
                        defaultModuleId: defaultDevotionalModuleId,
                        onImport: { selectedWritingModule = $0 },
                        onCancel: {}
                    )
                }
            }
            .environment(unstored)
    }

    // MARK: - Files opened from outside Lamp

    private var anotherPresentation: Bool {
        showingImportAlert || dropFolderImport != nil || OfferedModuleQuestion.shared.prompt != nil
            || navigator.cover != nil || navigator.presented != nil
            || deepLinkManager.pendingReaderChat != nil || deepLinkManager.pendingCommentaryPage != nil
            || deepLinkManager.pendingCommentaryAlert != nil || deepLinkManager.pendingArticle != nil
    }

    /// Only the scene in front takes files, so a question or preview never
    /// opens in a window out of sight; another drains when it comes forward.
    private func drainImports() async {
        guard scenePhase == .active else { return }
        await deepLinkManager.drainImports(
            // Asked anew after each file: the phase is as it was when this began.
            inFront: { navigator.isInFront }, isCovered: { anotherPresentation }
        ) { action in
            switch action {
            case .read(let url, let since):
                let result = await readImport(url, since: since)
                deepLinkManager.moduleImports.record(result)
            case .replace(let held, let name):
                do {
                    let media = try await held.replace()
                    deepLinkManager.moduleImports.record(
                        .replaced(name, type: held.document.type.displayName, media: media)
                    )
                } catch {
                    deepLinkManager.moduleImports.record(.failed(error.localizedDescription))
                }
            case .ask(let question):
                askToReplace(question)
                return false
            case .finished(let summary):
                deepLinkManager.moduleImportsFinished.send()
                announceImport(summary)
                await offerDropFolderImport()
                return false
            }
            return true
        }
    }

    private func readImport(_ url: URL, since: Int) async -> ModuleImportQueue<HeldModuleImport>.Outcome {
        if LampModuleBundle.isBundle(url) {
            do {
                let bundle = try await ModuleBundleImport.unpack(url)
                return .unpacked(bundle.members, keeping: bundle, note: bundle.note)
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        let accessing = url.startAccessingSecurityScopedResource()
        var shouldReleaseAccess = accessing
        defer { if shouldReleaseAccess { url.stopAccessingSecurityScopedResource() } }

        do {
            let document = try await ModuleSyncManager.readDocument(at: url, since: since)
            if let name = await ModuleSyncManager.shared.existingModuleName(of: document) {
                shouldReleaseAccess = false
                return .duplicate(name, HeldModuleImport(document, accessing: accessing))
            }
            let media = try await ModuleSyncManager.shared.importDocument(document)
            return .imported(await ModuleSyncManager.shared.existingModuleName(of: document), type: document.type.displayName, media: media)
        } catch ModuleDocumentError.notAModule {
            do {
                let preview = try DevotionalSharingManager.shared.previewFile(url)
                guard preview.devotionalCount > 0 else { return .failed("Could not read .lamp file.") }
                // Stage while access is held. Only this copy outlives the read.
                devotionalModules = try await Self.writingDestinations()
                try WritingStore.shared.database.personalWrites.check(since: since)
                let staged = try DevotionalSharingManager.shared.stageForImport(url)
                devotionalImportPreview = preview
                stagedDevotionalURL = staged
                stagedSince = since
                // A different sheet may have opened while loading destinations.
                showingDevotionalImport = !anotherPresentation
                return .writingShown
            } catch {
                return .failed(error.localizedDescription)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func announceImport(_ summary: ModuleImportSummary) {
        let toast = summary.confirmation.map {
            LampToast.imported(title: $0.title, message: $0.message, totals: summary.media)
        }
        guard let message = summary.issuesMessage else {
            if let toast { importToast = toast }
            return
        }
        // The confirmation's timer shouldn't run behind the alert.
        TopAlert(title: "Import", message: message, buttons: [
            ("OK", .default, { if let toast { importToast = toast } })
        ]).show()
    }

    private func askToReplace(_ question: ModuleReplacementQuestion) {
        let imports = deepLinkManager
        func button(
            _ title: String, _ style: UIAlertAction.Style, _ choice: ModuleImportQueue<HeldModuleImport>.Answer
        ) -> TopAlert.Button {
            (title, style, { imports.answerImport(choice) })
        }
        var buttons = [button(question.replaceTitle, .default, .replace)]
        if question.multiple { buttons.append(button("Choose Each", .default, .chooseEach)) }
        buttons.append(button("Keep Current", .cancel, .keep))
        TopAlert(title: question.title, message: question.message, buttons: buttons).show()
    }

    // MARK: - Devotional Import

    /// Offers what's new in the drop folder, unless something is already
    /// being shown.
    @MainActor
    private func offerDropFolderImport() async {
        let since = WritingStore.shared.database.personalWrites.count
        // Not over files being taken in: its sheet couldn't open beside their
        // questions, and would hold the queue. Nor over the question about an
        // offered module. Offered again when they're done.
        var isFree: Bool {
            dropFolderImport == nil && !showingDevotionalImport && deepLinkManager.moduleImports.isIdle
                && OfferedModuleQuestion.shared.prompt == nil
        }
        guard isFree, let pending = await WritingDropFolder.pendingImport(since: since), isFree else { return }
        do {
            devotionalModules = try await Self.writingDestinations()
            try WritingStore.shared.database.personalWrites.check(since: since)
            guard isFree else { return }
            dropFolderImport = pending
        } catch PersonalWriteEnded.wiped {
        } catch {
            importAlertMessage = error.localizedDescription
            showingImportAlert = true
        }
    }

    /// Module used when the recipient has only one place to put the devotional
    private var defaultDevotionalModuleId: String {
        devotionalModules.first(where: { $0.isEditable })?.id ?? WritingCollection.id
    }

    @concurrent nonisolated private static func writingDestinations() async throws -> [Module] {
        do {
            let since = ModuleDatabase.shared.personalWrites.count
            do { try await WritingStore.shared.ensureMyWriting(since: since) } catch is PersonalWriteEnded {}
            return try await WritingStore.shared.modules()
        } catch {
            if WritingStore.shared.usesLibrary { throw error }
            return []
        }
    }

    // A swipe and Cancel both leave the selection nil. Take the staged
    // copy only on dismissal, then finish saving before the next read.
    private func writingPreviewDismissed() {
        guard let staged = stagedDevotionalURL else { return }
        let selection = selectedWritingModule
        stagedDevotionalURL = nil
        selectedWritingModule = nil
        devotionalImportPreview = nil
        let since = stagedSince

        Task {
            if let selection {
                let id = selection.isEmpty ? defaultDevotionalModuleId : selection
                let name = devotionalModules.first(where: { LampExactID.same($0.id, id) })?.name
                do {
                    let imported = try await DevotionalSharingManager.shared.importAndSave(staged, moduleId: id, since: since)
                    deepLinkManager.moduleImports.writingDismissed(imported: imported.count, into: name)
                } catch PersonalWriteEnded.wiped {
                    deepLinkManager.moduleImports.writingDismissed()
                } catch {
                    deepLinkManager.moduleImports.writingDismissed(failure: error.localizedDescription)
                }
            } else {
                deepLinkManager.moduleImports.writingDismissed()
            }
            DevotionalSharingManager.shared.discardStagedImport(staged)
            await drainImports()
        }
    }
}

/// An alert in a window of its own, over whatever is on screen. One on the
/// view that asks can't show while another screen's sheet is up, and goes when
/// that view closes. Presented over a sheet that then closes, it goes too, and
/// UIKit traps if it was still coming in.
@MainActor
struct TopAlert {
    typealias Button = (title: String, style: UIAlertAction.Style, action: () -> Void)

    let title: String
    let message: String
    let buttons: [Button]

    /// In turn, the first of them on screen, until one of its buttons is
    /// tapped or Lamp quits.
    fileprivate static var waiting: [TopAlert] = []
    /// One is on screen, or will be: in its own window, where nothing under
    /// it can tell.
    static var isUp: Bool { !waiting.isEmpty }
    // Held here while it's up: a scene doesn't keep its windows.
    private static var window: UIWindow?
    private static let watching = [
        UIScene.didActivateNotification, UIScene.didEnterBackgroundNotification, UIScene.didDisconnectNotification
    ].map {
        NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { note in
            let closed = note.name == UIScene.didDisconnectNotification ? note.object as? UIScene : nil
            MainActor.assumeIsolated { showNext(closed: closed) }
        }
    }

    func show() {
        _ = Self.watching
        Self.waiting.append(self)
        Self.showNext()
    }

    /// One whose scene closed is shown again on the one in front, or on the
    /// next to come there. So is one left behind another scene.
    private static func showNext(closed: UIScene? = nil) {
        let front = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }
            .first { $0 !== closed && $0.activationState == .foregroundActive }
        if let window {
            if let scene = window.windowScene, scene !== closed,
               front == nil || [.foregroundActive, .foregroundInactive].contains(scene.activationState) { return }
            window.isHidden = true
            Self.window = nil
        }
        guard let next = waiting.first, let front else { return }
        let root = UIViewController(), window = UIWindow(windowScene: front)
        window.windowLevel = .alert
        window.rootViewController = root
        // Not the key one, which sharing presents over.
        window.isHidden = false
        Self.window = window
        let alert = UIAlertController(title: next.title, message: next.message, preferredStyle: .alert)
        for button in next.buttons {
            alert.addAction(UIAlertAction(title: button.title, style: button.style) { [weak window] _ in
                guard let window, window === Self.window else { return }
                window.isHidden = true
                Self.window = nil
                waiting.removeFirst()
                button.action()
                showNext()
            })
        }
        root.present(alert, animated: true)
    }
}

/// Something to tell the person whatever screen they are on by then.
@MainActor
enum Notice {
    #if DEBUG
    /// For a test to hear what is said, with nothing shown.
    @TaskLocal nonisolated static var heard: (@Sendable (_ title: String, _ message: String) -> Void)?
    #endif

    /// Adds nothing to one still to be read that says the same.
    nonisolated static func say(_ title: String, _ message: String) {
        #if DEBUG
        if let heard { return heard(title, message) }
        #endif
        Task { @MainActor in
            guard !TopAlert.waiting.contains(where: { ($0.title, $0.message) == (title, message) }) else { return }
            TopAlert(title: title, message: message, buttons: [("OK", .default, {})]).show()
        }
    }

    /// What the person deleted has gone from this device, but sync's queue of
    /// deletions couldn't be written. Nothing here remembers it, so another
    /// device's copy can bring it back.
    nonisolated static func deletionNotRecorded() {
        say("Deletion Not Recorded",
            "Deleted here, but Lamp couldn’t record it for sync. Your other devices may still have what you deleted.")
    }
}

/// A read duplicate owns the original access until kept or replaced.
/// Releasing the document also discards its unpacked temporary folder.
final class HeldModuleImport {
    let document: ModuleDocument
    private let accessing: Bool

    init(_ document: ModuleDocument, accessing: Bool) {
        self.document = document
        self.accessing = accessing
    }

    deinit {
        if accessing { document.source.stopAccessingSecurityScopedResource() }
    }

    func replace() async throws -> LampModuleMediaReport {
        let url = document.source
        let acquired = !accessing && url.startAccessingSecurityScopedResource()
        defer { if acquired { url.stopAccessingSecurityScopedResource() } }
        return try await ModuleSyncManager.shared.importDocument(document)
    }
}

#Preview {
    ContentView()
}

// MARK: - Incoming module files

/// The view owns the I/O. The queue only passes a held file back to it
/// after a decision, so two deliveries of the same URL are still distinct.
///
/// Each file keeps what this device had ended when it was received, or handed
/// over after the splash (`PersonalWriteDoor.count`), and a bundle's members
/// keep the bundle's: a file from before a wipe can still be waiting here
/// after it.
struct ModuleImportQueue<Held> {
    enum Action {
        case read(URL, since: Int)
        case replace(Held, name: String)
        case ask(ModuleReplacementQuestion)
        case finished(ModuleImportSummary)
    }

    enum Outcome {
        case unpacked([URL], keeping: AnyObject, note: String?)
        case imported(String?, type: String, media: LampModuleMediaReport)
        case replaced(String, type: String, media: LampModuleMediaReport)
        case duplicate(String, Held)
        case failed(String)
        case writingShown
    }

    enum Answer { case replace, chooseEach, keep }

    // Nil until a file whose place is kept is handed over.
    private var files: [(url: URL, since: Int?)] = []
    private var cursor = 0
    // Drain the current bundle without shifting any reserved file index.
    private var members: ArraySlice<URL> = []
    private var keepers: [AnyObject] = []
    // Of the last file read, and so of the members it held.
    private var since = 0
    private var inFlight: URL?
    private var writing: URL?
    private var duplicates: [(url: URL, name: String, file: Held)] = []
    private var asking = 0
    private var approved = 0
    // Choose Each applies to the original group. Later arrivals can form
    // their own group once the last individual answer has been given.
    private var individualQuestionsRemaining = 0
    private var summary = ModuleImportSummary()

    /// Nothing received and not yet settled.
    var isIdle: Bool { files.isEmpty }

    mutating func enqueue(_ url: URL, since: Int) {
        files.append((url, since))
    }

    mutating func reserve(_ url: URL) -> Int {
        files.append((url, nil))
        return files.count - 1
    }

    mutating func deliver(_ index: Int, since: Int) {
        files[index].since = since
    }

    /// Claim before awaiting anything. A question covers exactly the
    /// duplicates named when it opened, even if more files arrive.
    /// `onlyAnswered`: just the replacements already agreed to.
    mutating func next(onlyAnswered: Bool = false) -> Action? {
        guard inFlight == nil, writing == nil, asking == 0, !files.isEmpty else { return nil }
        if approved > 0 {
            approved -= 1
            let duplicate = duplicates.removeFirst()
            inFlight = duplicate.url
            return .replace(duplicate.file, name: duplicate.name)
        }
        guard !onlyAnswered else { return nil }
        if let member = members.popFirst() {
            inFlight = member
            return .read(member, since: since)
        }
        if cursor < files.count {
            let file = files[cursor]
            guard let ended = file.since else { return nil }
            cursor += 1
            inFlight = file.url
            since = ended
            return .read(file.url, since: ended)
        }
        if !duplicates.isEmpty {
            asking = individualQuestionsRemaining > 0 ? 1 : duplicates.count
            return .ask(ModuleReplacementQuestion(names: duplicates.prefix(asking).map(\.name)))
        }
        let result = summary
        self = Self()
        return .finished(result)
    }

    mutating func answer(_ answer: Answer) {
        guard asking > 0 else { return }
        if individualQuestionsRemaining > 0 { individualQuestionsRemaining -= 1 }
        switch answer {
        case .replace: approved = asking
        case .chooseEach: individualQuestionsRemaining = asking
        case .keep: duplicates.removeFirst(asking)
        }
        asking = 0
    }

    mutating func record(_ outcome: Outcome) {
        guard let url = inFlight else { return }
        switch outcome {
        case .unpacked(let urls, let keeper, let note):
            members = urls[...]
            keepers.append(keeper)
            if let note { summary.note("“\(url.lastPathComponent)”: \(note)") }
        case .imported(let name, let type, let media):
            summary.add(name: name, type: type, replaced: false, media: media)
        case .replaced(let name, let type, let media):
            summary.add(name: name, type: type, replaced: true, media: media)
        case .duplicate(let name, let file):
            duplicates.append((url, name, file))
        case .failed(let reason):
            summary.fail(file: url, reason: reason)
        case .writingShown:
            writing = url
        }
        inFlight = nil
    }

    mutating func writingDismissed(imported count: Int = 0, into module: String? = nil, failure: String? = nil) {
        guard let writing else { return }
        if let failure { summary.fail(file: writing, reason: failure) }
        summary.addWritings(count, into: module)
        self.writing = nil
    }
}

struct ModuleReplacementQuestion {
    let names: [String]
    var multiple: Bool { names.count > 1 }
    var title: String { multiple ? "Replace \(names.count) Modules?" : "Replace “\(names[0])”?" }
    var replaceTitle: String { multiple ? "Replace All" : "Replace" }

    var message: String {
        guard multiple else { return "It's already installed. Replace it with the copy you received?" }
        let list = names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        return "Already installed: \(list). Replace them with the copies you received?"
    }
}

struct ModuleImportSummary {
    private var names: [String] = []
    private var updated = 0
    private var writings = 0
    private var destination: String?
    private var issues: [String] = []
    private(set) var media = ImportMediaTotals()
    private var singleTitle = ""
    private var singleMessage = ""

    mutating func add(name: String?, type: String, replaced: Bool, media report: LampModuleMediaReport) {
        let verb = replaced ? "Updated" : "Imported"
        let label = name.flatMap { $0.isEmpty ? nil : $0 }
        singleTitle = label.map { "\(verb) “\($0)”" } ?? "\(type) \(verb)"
        singleMessage = "\(type) · ready to use"
        names.append(label ?? type)
        if replaced { updated += 1 }
        media.add(report)
    }

    mutating func addWritings(_ count: Int, into module: String?) {
        if count > 0 { destination = writings == 0 || destination == module ? module : nil }
        writings += count
    }

    mutating func fail(file: URL, reason: String) {
        note("Couldn't import “\(file.lastPathComponent)”: \(reason)")
    }

    mutating func note(_ line: String) {
        issues.append(line.split(whereSeparator: \.isNewline).joined(separator: " "))
    }

    var issuesMessage: String? { issues.isEmpty ? nil : issues.joined(separator: "\n") }

    var confirmation: (title: String, message: String?)? {
        let writing = writings == 1 ? "Writing imported" : "\(writings) writings imported"
        guard !names.isEmpty else {
            return writings == 0 ? nil : (writing, destination.map { "Now in \($0)" })
        }
        if names.count == 1 && writings == 0 { return (singleTitle, singleMessage) }
        let added = names.count - updated
        let title: String
        if added > 0 && updated > 0 {
            title = "Imported \(added), updated \(updated)"
        } else {
            let verb = updated > 0 ? "Updated" : "Imported"
            title = "\(verb) \(names.count) \(names.count == 1 ? "Module" : "Modules")"
        }
        let list = names.joined(separator: ", ")
        let short = list.prefix(101).count > 100 ? String(list.prefix(99)) + "…" : list
        let writingLine = writing + (destination.map { ", now in \($0)" } ?? "")
        return (title, writings == 0 ? short : short + "\n" + writingLine)
    }
}

extension View {
    /// Words that couldn't be saved as their writing closed, to copy or let go.
    func offersUnstored(_ unstored: WritingSaveLine.Unstored) -> some View {
        alert("Writing Couldn’t Be Saved", isPresented: Binding(
            get: { unstored.next != nil }, set: { _ in }
        ), presenting: unstored.next) { edit in
            Button("Copy Text") {
                UIPasteboard.general.string = edit.markdown
                unstored.remove(edit)
            }
            Button("Discard") { unstored.remove(edit) }
        } message: { edit in
            let title = edit.writing.meta.title
            if unstored.isFailure(edit) {
                Text("Your last changes to “\(title)” couldn’t be saved. You can still copy your text.")
            } else if ModuleDatabase.shared.personalWrites.isUnfinished {
                Text("Lamp hasn’t finished clearing this device, so your changes to “\(title)” can’t be saved. You can still copy your text.")
            } else {
                Text("“\(title)” can no longer be edited in this module. You can still copy your text.")
            }
        }
    }
}

// MARK: - Toast

/// A short confirmation that something finished, shown without stopping the
/// person with an alert they have to dismiss.
struct LampToast: Equatable, Identifiable {
    let id = UUID()
    let title: String
    var message: String? = nil
    var systemImage: String = "checkmark.circle.fill"
    var isError = false
    /// How long it stays: longer for a message with more to read.
    var seconds: Double = 3.5

    /// An import's confirmation, `message` followed by what became of the
    /// media the module carried. Anything not added is said, and the
    /// confirmation is marked and stays longer, so it is seen.
    @MainActor static func imported(title: String, message: String, media: LampModuleMediaReport) -> LampToast {
        var totals = ImportMediaTotals()
        totals.add(media)
        return imported(title: title, message: message, totals: totals)
    }

    @MainActor static func imported(title: String, message: String?, totals: ImportMediaTotals) -> LampToast {
        let account = totals.account
        let lines = [message].compactMap { $0 } + account.lines
        var toast = LampToast(title: title, message: lines.isEmpty ? nil : lines.joined(separator: "\n"))
        if account.keptOut {
            toast.systemImage = "exclamationmark.circle.fill"
            toast.isError = true
            toast.seconds = 8
        }
        return toast
    }
}

/// Keep counts across files without retaining every media path in the batch.
struct ImportMediaTotals {
    private var added = 0, here = 0, kept = 0, blocked = 0, placeless = 0, skippedForKind = 0

    mutating func add(_ report: LampModuleMediaReport) {
        for file in report.files {
            switch file.outcome {
            case .placed: added += 1
            case .alreadyHere: here += 1
            case .leftAlone(.otherBytes): kept += 1
            case .leftAlone(.notAFile): blocked += 1
            case .leftAlone(.noPlaceHere): placeless += 1
            }
        }
        skippedForKind += report.skippedForKind
    }

    /// What an import did with the media a module carried, a sentence for
    /// each outcome that happened, in the Mac's words (core record 0146):
    /// "media files", since a report names each by its path alone. None
    /// when it carried none. `keptOut`: any of it was not added.
    @MainActor var account: (lines: [String], keptOut: Bool) {
        func mediaFiles(_ n: Int) -> String { n == 1 ? "1 media file" : "\(n) media files" }
        var lines: [String] = []
        if added > 0 { lines.append("\(mediaFiles(added)) added.") }
        if here > 0 { lines.append("\(mediaFiles(here)) already here.") }
        if kept > 0 {
            lines.append("\(mediaFiles(kept)) kept as \(kept == 1 ? "it was" : "they were") (a different file with the same name was already here).")
        }
        if blocked > 0 {
            lines.append("\(mediaFiles(blocked)) couldn't be put in place: something else is already at that path.")
        }
        if placeless > 0 {
            lines.append("\(mediaFiles(placeless)) couldn't be put in place: \(placeless == 1 ? "its path isn't" : "their paths aren't") one Lamp writes this module's media to on \(LibrarySyncPass.here).")
        }
        if skippedForKind > 0 {
            lines.append("\(mediaFiles(skippedForKind)) skipped: this kind of module doesn't carry media files in this version.")
        }
        return (lines, kept + blocked + placeless + skippedForKind > 0)
    }
}

private struct LampToastModifier: ViewModifier {
    @Binding var toast: LampToast?

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let toast {
                toastView(toast)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        let spoken = [toast.title, toast.message].compactMap { $0 }.joined(separator: ". ")
                        UIAccessibility.post(notification: .announcement, argument: spoken)
                        try? await Task.sleep(for: .seconds(toast.seconds))
                        withAnimation(.easeInOut(duration: 0.3)) {
                            if self.toast?.id == toast.id { self.toast = nil }
                        }
                    }
            }
        }
        .animation(.spring(duration: 0.35), value: toast)
    }

    @ViewBuilder
    private func toastView(_ toast: LampToast) -> some View {
        let label = HStack(spacing: 12) {
            Image(systemName: toast.systemImage)
                .font(.title2)
                .foregroundStyle(toast.isError ? Color.orange : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if let message = toast.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 480)
        .contentShape(Rectangle())
        .onTapGesture { self.toast = nil }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ImportConfirmation")
        .accessibilityAddTraits(.isStaticText)

        if #available(iOS 26, *) {
            label.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            label
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        }
    }
}

extension View {
    /// Shows `toast` over the top of the view for a few seconds.
    func lampToast(_ toast: Binding<LampToast?>) -> some View {
        modifier(LampToastModifier(toast: toast))
    }
}

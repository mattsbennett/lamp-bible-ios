//
//  Lamp_BibleApp.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2023-10-14.
//

import Combine
import LampCore
import LampModuleKit
import os
import SwiftUI
import UserNotifications
import UIKit
import WidgetKit

// MARK: - Deep Link Types

/// Destination for deep link navigation
struct DeepLinkDestination: Hashable, Identifiable {
    let verseId: Int
    let translationId: String?

    var id: Int { verseId }
}

// MARK: - Deep Link Manager

/// Manages deep link state for navigation
@MainActor
class DeepLinkManager: ObservableObject {
    static let shared = DeepLinkManager()

    @Published var pendingVerseId: Int? = nil
    @Published var pendingTranslationId: String? = nil
    @Published var pendingPlanMode: Bool = false
    /// The plan's reading a link named, in plan mode.
    private var pendingReading: PlanReadingLink?
    // All scenes claim work from the same queue. Only a delivery, or an answer
    // given in any of them, needs to wake the view. The import itself drives
    // the queue until it must wait.
    var moduleImports = ModuleImportQueue<HeldModuleImport>()
    @Published private(set) var moduleFileDelivery = 0
    let moduleImportsFinished = PassthroughSubject<Void, Never>()
    @Published var pendingDeckImportURL: URL? = nil
    /// What a link or notification asked for last, and the scene it came to,
    /// nil where none is named. One window takes it.
    struct Arrival: Equatable {
        enum Wanted: Equatable {
            case reader, writing(id: String, opensAssistant: Bool), readerChat, commentary, article
        }

        let wanted: Wanted
        let scene: String?
        private let request = UUID()

        init(_ wanted: Wanted, scene: String?) {
            self.wanted = wanted
            self.scene = scene
        }
    }

    @Published private(set) var arrival: Arrival?
    /// A reader chat a tapped turn notification asked for, shown in a sheet
    /// over whatever screen Lamp is on.
    @Published var pendingReaderChat: PendingReaderChat? = nil

    struct PendingReaderChat: Identifiable, Equatable {
        let id: String
    }

    @Published var pendingArticle: DictionaryArticlePlace?

    /// The link sheet a commentary link from outside opened, over whatever
    /// screen Lamp is on: the note, or a section of front matter.
    @Published var pendingCommentaryPage: CommentaryLinkPage? = nil
    /// A commentary link's front-matter section the installed volume lacks.
    @Published var pendingCommentaryAlert: BookPlaceAlert? = nil
    /// Which commentary link's read is the latest: a later link supersedes
    /// one still being read.
    private var commentaryRequest = 0
    private var commentaryTask: Task<Void, Never>?

    /// What a commentary link from outside opens.
    enum CommentaryRoute {
        /// The note or front-matter page, or the missing section's alert.
        case opening(CommentaryLinkOpening)
        /// Its passage, in a reader showing `translationID`, at the verse
        /// where `ReaderPlaces` opens it there.
        case reader(verse: Int, translationID: String)
        /// A passage the reader's translation has nowhere to show: nothing.
        case nowhere
    }

    /// Where a tapped notification of a finished turn leads: a writing's
    /// assistant, over the writing; or a reader chat, in a sheet. Nothing,
    /// with the AI features turned off since.
    func show(_ route: AgentTurnRoute, scene: String?) {
        guard AIFeatures.shared.isEnabled else { return }
        switch route {
        case .writing(let id):
            arrive(.writing(id: id, opensAssistant: true), scene: scene)
        case .readerChat(let id):
            AgentRemoteClient.shared.show(chatID: id)
            arrive(.readerChat, scene: scene)
            pendingReaderChat = PendingReaderChat(id: id)
        }
    }

    private let endedNow: () -> Int
    private let store: @Sendable () -> ModuleDatabase
    private let externalBible: () -> String?

    /// `endedNow`: what this device has ended (`PersonalWriteDoor.count`).
    /// `store`: where a commentary link looks for installed commentaries.
    /// `externalBible`: the app chosen for reading a plan. Asking any opens a
    /// database, so none is asked before a link or a file needs it.
    init(
        endedNow: @escaping () -> Int = { ModuleDatabase.shared.personalWrites.count },
        store: @escaping @Sendable () -> ModuleDatabase = { .shared },
        externalBible: @escaping () -> String? = { UserDatabase.shared.getSettings().planExternalBible }
    ) {
        self.endedNow = endedNow
        self.store = store
        self.externalBible = externalBible
    }

    /// One that no window has taken yet gives way.
    private func arrive(_ wanted: Arrival.Wanted, scene: String?) {
        switch arrival?.wanted {
        case .reader: clearPending()
        case .readerChat: pendingReaderChat = nil
        case .commentary: pendingCommentaryPage = nil
        case .article: pendingArticle = nil
        case .writing, nil: break
        }
        arrival = Arrival(wanted, scene: scene)
    }

    /// Opens what has arrived, if it's for `navigator`'s window. The navigator
    /// has it from then on: left pending here, it would keep every other
    /// window from taking files once that one closed.
    func openArrival(in navigator: AppNavigator) {
        switch takeArrival(for: navigator) {
        case .reader:
            guard let verse = pendingVerseId else { return }
            navigator.open(ContentView.reader(verseID: verse, translationID: pendingTranslationId,
                                              planMode: pendingPlanMode, reading: pendingReading))
            clearPending()
        case .writing(let id, let opensAssistant):
            navigator.openWriting(id: id, opensAssistant: opensAssistant)
        case .readerChat:
            guard let chat = pendingReaderChat else { return }
            pendingReaderChat = nil
            navigator.present(.readerChat(chat))
        case .commentary:
            guard let page = pendingCommentaryPage else { return }
            pendingCommentaryPage = nil
            navigator.present(.commentary(page))
        case .article:
            guard let place = pendingArticle else { return }
            pendingArticle = nil
            navigator.present(.article(place))
        case nil:
            break
        }
    }

    /// What has arrived, if it's for `navigator`'s window.
    func takeArrival(for navigator: AppNavigator) -> Arrival.Wanted? {
        guard let arrival, navigator.claims(linkTo: arrival.scene) else { return nil }
        self.arrival = nil
        return arrival.wanted
    }

    nonisolated static func linkedTranslation(_ id: String, in database: TranslationDatabase) -> String? {
        do { return try database.getTranslation(id: id)?.id }
        catch { return id }
    }

    static func isModuleFile(_ url: URL) -> Bool {
        LampModuleBundle.isBundle(url) || (url.isFileURL && ["lamp", "json"].contains(url.pathExtension.lowercased()))
    }

    /// Reserve the file's place before the staggered callbacks start. A
    /// quick import mustn't finish the batch between two launch deliveries,
    /// or let a file opened since the splash overtake one already received.
    /// Nothing here opens the database, which the splash is waiting for.
    func reserveLaunchFile(_ url: URL) -> Int? {
        guard Self.isModuleFile(url) else { return nil }
        return moduleImports.reserve(url)
    }

    /// The window that asked may have closed since.
    func answerImport(_ answer: ModuleImportQueue<HeldModuleImport>.Answer) {
        moduleImports.answer(answer)
        moduleFileDelivery += 1
    }

    /// Works through the files in a window that is in front, until
    /// `carryOut` says to stop. A replacement that has been answered shows
    /// nothing, so it goes ahead though a link has covered the window since.
    func drainImports(
        inFront: () -> Bool, isCovered: () -> Bool,
        carryOut: (ModuleImportQueue<HeldModuleImport>.Action) async -> Bool
    ) async {
        var acted = false
        while inFront(), let action = moduleImports.next(onlyAnswered: isCovered()) {
            acted = true
            guard await carryOut(action) else { return }
        }
        // Another window can be free to go on.
        if acted, !moduleImports.isIdle, !inFront() || isCovered() { moduleFileDelivery += 1 }
    }

    /// Hands on what was opened during the splash, `apart` seconds apart,
    /// since some screens hold only one pending link. What this device has
    /// ended is asked once for them all: a wipe before the last has its turn
    /// refuses that one too.
    func handOver(
        _ held: [(url: URL, reservation: Int?)], apart: Double = 0.6, scene: @escaping @autoclosure () -> String? = nil,
        readerTranslationID: @escaping @autoclosure () -> String? = nil
    ) {
        guard !held.isEmpty else { return }
        let since = endedNow()
        for (index, held) in held.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 + apart * Double(index)) {
                self.handleURL(
                    held.url, scene: scene(), readerTranslationID: readerTranslationID(),
                    launchFile: held.reservation.map { ($0, since) }
                )
            }
        }
    }

    /// `readerTranslationID`: the translation a reader opened from here
    /// shows, the scene's last reader's; nil for the reader's default.
    /// `scene`: the one the system gave the link to.
    func handleURL(
        _ url: URL, scene: String? = nil, readerTranslationID: String? = nil, launchFile: (place: Int, since: Int)? = nil
    ) {
        // Whatever this link opens, a commentary link still being read
        // before it opens nothing after it (found by Codex).
        cancelCommentaryRead()
        // A deck is read, not installed, so it takes its own route rather than
        // the module importer's.
        if url.isFileURL && url.pathExtension.lowercased() == "lampdeck" {
            pendingDeckImportURL = url
            return
        }

        if Self.isModuleFile(url) {
            if let launchFile {
                moduleImports.deliver(launchFile.place, since: launchFile.since)
            } else {
                moduleImports.enqueue(url, since: endedNow())
            }
            moduleFileDelivery += 1
            return
        }

        if let link = LampApplicationLink(url: url), let place = DictionaryArticlePlace(link) {
            arrive(.article, scene: scene)
            pendingArticle = place
            return
        }

        // A commentary's place: its note, through the opener, in the sheet
        // at the root; its passage where the reader's translation shows it.
        if let link = Self.commentaryLink(in: url) {
            let translation = readerTranslationID.flatMap { $0.isEmpty ? nil : $0 }
                ?? UserDatabase.shared.getSettings().readerTranslation
            openCommentary(link, scene: scene, readerTranslationID: translation)
            return
        }

        guard let parsed = LampbibleURL.parse(url) else {
            print("DeepLinkManager: Failed to parse URL: \(url)")
            return
        }

        switch parsed {
        case .verse(let verseId, _, let translationId):
            let availableTranslationId = translationId.flatMap { Self.linkedTranslation($0, in: .shared) }
            print("DeepLinkManager: Navigating to verse \(verseId), translation: \(availableTranslationId ?? "default")")
            openReader(at: verseId, translationID: availableTranslationId, scene: scene)
        case .reading(let verseId, let endVerseId, let openExternal):
            let reading = PlanReadingLink(url)
            if openExternal {
                print("DeepLinkManager: Opening reading in external app sv=\(verseId)")
                openInExternalApp(sv: verseId, ev: endVerseId ?? verseId, reading: reading, scene: scene)
            } else {
                print("DeepLinkManager: Opening reading at verse \(verseId) in plan mode")
                arrive(.reader, scene: scene)
                pendingVerseId = verseId
                pendingTranslationId = nil
                pendingPlanMode = true
                pendingReading = reading
            }
        case .strongs(let key):
            print("DeepLinkManager: Strongs link \(key) not yet supported for deep linking")
        case .writing(let id):
            arrive(.writing(id: id, opensAssistant: false), scene: scene)
        case .external(let externalUrl):
            print("DeepLinkManager: External URL not handled: \(externalUrl)")
        }
    }

    /// The commentary place `url` names, as module text reads a link
    /// (`ModuleTextLink`); nil for any other.
    nonisolated static func commentaryLink(in url: URL) -> LampApplicationLink? {
        guard case .commentaryPlace(let link) = ModuleTextLink(url) else { return nil }
        return link
    }

    /// Opens a reader at `verse`, in `translationID` (nil: the reader's
    /// default), as a verse link does.
    func openReader(at verse: Int, translationID: String?, scene: String? = nil) {
        arrive(.reader, scene: scene)
        pendingVerseId = verse
        pendingTranslationId = translationID
        pendingPlanMode = false
        pendingReading = nil
    }

    private func cancelCommentaryRead() {
        commentaryRequest += 1
        commentaryTask?.cancel()
        commentaryTask = nil
    }

    /// Reads where a commentary link from outside goes, off the main actor,
    /// and opens it, unless another link came meanwhile.
    private func openCommentary(_ link: LampApplicationLink, scene: String?, readerTranslationID: String) {
        commentaryRequest += 1
        let request = commentaryRequest
        commentaryTask?.cancel()
        let fontSize = Double(LampToolText.current.size)
        commentaryTask = Task { [weak self, store] in
            guard let route = try? await Self.commentaryRoute(
                      link, readerTranslationID: readerTranslationID, fontSize: fontSize, store: store
                  ), let self, !Task.isCancelled, request == self.commentaryRequest else { return }
            self.commentaryTask = nil
            switch route {
            case .opening(let opening):
                if let page = opening.page {
                    arrive(.commentary, scene: scene)
                    pendingCommentaryPage = page
                } else if let alert = opening.alert {
                    pendingCommentaryAlert = alert
                }
            case .reader(let verse, let translationID):
                openReader(at: verse, translationID: translationID, scene: scene)
            case .nowhere:
                break
            }
        }
    }

    /// Where a commentary link from outside goes: what the link sheet's
    /// opener reads (`CommentaryLinkOpener.read`); for a passage, the verse
    /// where `ReaderPlaces` opens it in the reader's translation, a psalm's
    /// title at its verse 0 where that translation holds one, at verse 1
    /// where it doesn't. Reads, and opens `store`, off the main actor; throws
    /// only when cancelled.
    @concurrent nonisolated static func commentaryRoute(
        _ link: LampApplicationLink, readerTranslationID: String, fontSize: Double,
        store: @Sendable () -> ModuleDatabase = { .shared },
        translations: @Sendable () -> TranslationDatabase = { .shared }
    ) async throws -> CommentaryRoute {
        let opening = try await CommentaryLinkOpener.read(link, fontSize: fontSize, user: store())
        guard case .passage(let reference, let endReference) = opening else { return .opening(opening) }
        try Task.checkCancellation()
        let place = ReaderPlaces.opens(reference, through: endReference, in: readerTranslationID, database: translations())
        guard let start = place?.start else {
            return .nowhere
        }
        return .reader(verse: start, translationID: readerTranslationID)
    }

    func clearPending() {
        pendingVerseId = nil
        pendingTranslationId = nil
        pendingPlanMode = false
        pendingReading = nil
    }

    func clearPendingDeckImport() {
        pendingDeckImportURL = nil
    }

    private func openInExternalApp(sv: Int, ev: Int, reading: PlanReadingLink?, scene: String?) {
        guard let appName = externalBible(),
              appName != "None",
              let app = externalBibleApps.first(where: { $0.name == appName }),
              app.isInstalled,
              let url = app.getFullUrl(sv: sv, ev: ev) else {
            // Fall back to opening in Lamp Bible plan mode, as for an app
            // chosen once and removed since
            arrive(.reader, scene: scene)
            pendingVerseId = sv
            pendingPlanMode = true
            pendingReading = reading
            return
        }
        UIApplication.shared.open(url)
    }
}

/// This device's databases opening at launch (the bundled one may still be
/// unpacking). What the app does on coming to the foreground or going to
/// the background waits for them, and so do notifications: run before,
/// they would open the databases on the main thread, under the launch
/// screen, before the splash is drawn.
@MainActor
enum LibraryOpening {
    /// Start with what is available when the splash ends. After a timeout
    /// the second pass picks up late translations and skips current indexes.
    @discardableResult
    static func prepareTranslationIndexes(
        afterTimeout pending: Task<Void, Never>?, prepare: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        prepare()
        guard let pending else { return nil }
        return Task {
            await pending.value
            prepare()
        }
    }

    private(set) static var isOpen = false
    /// The latest change of scene's work, held while the library opens:
    /// coming back to the foreground replaces going to the background's,
    /// and the other way round.
    private static var held: (() -> Void)?
    /// Kept while background work is held, so the library finishes opening
    /// and the work runs before the app is suspended.
    private static var keepingAlive: UIBackgroundTaskIdentifier = .invalid
    /// Routes asked for meanwhile, in order.
    private static var routes: [() -> Void] = []

    /// `work` now, or once the library is open, in place of any held
    /// before. `inBackground` keeps the app running until then.
    static func whenOpen(_ work: @escaping () -> Void, inBackground: Bool = false) {
        guard !isOpen else { return work() }
        held = work
        stopKeepingAlive()
        if inBackground {
            keepingAlive = UIApplication.shared.beginBackgroundTask {
                LibraryLaunchGate.shared.outOfTime()
                stopKeepingAlive()
            }
        }
    }

    /// `route` now, or once the library is open, after any asked for before.
    static func route(_ route: @escaping () -> Void) {
        guard !isOpen else { return route() }
        routes.append(route)
    }

    static func open() {
        isOpen = true
        let (work, waiting) = (held, routes)
        held = nil
        routes = []
        work?()
        waiting.forEach { $0() }
        // After the work, which takes its own time to finish if it needs it.
        stopKeepingAlive()
    }

    private static func stopKeepingAlive() {
        guard keepingAlive != .invalid else { return }
        UIApplication.shared.endBackgroundTask(keepingAlive)
        keepingAlive = .invalid
    }
}

/// Opens the library before constructing the content views, with the
/// lamplight splash shown meanwhile, and nothing before it: the splash is
/// the first frame, so the launch screen's plain background gives way to it
/// at once. Off the main thread, the databases opened, with any migration
/// an update brings, and the bundled modules unpacked, which takes tens of
/// seconds after an update; the sync once this device's own are open; and
/// the one-time data migration.
private struct ContentBootstrapView: View {
    // All windows share one import, which first starts once the gate has
    // passed, when every translation here is in the library or the bundle.
    // Only an upgrade that still has its Realm waits for the listing.
    private static let realmMigration = Task.detached(priority: .userInitiated) {
        guard RealmMigrator.hasLegacyFile else { return }
        _ = BundledModuleDatabase.shared
        await PhoneLibrary.waitForLaunch()
        RealmMigrator.migrateIfNeeded()
    }

    @ObservedObject private var gate = LibraryLaunchGate.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var gateScene = UUID()
    @State private var isReady = false
    @State private var didBootstrap = false
    /// Links and files opened while the library is still opening. Handled
    /// then, they would read the bundled database on the main thread and
    /// freeze the splash for the rest of the unpacking; and the screens that
    /// act on them only hear of a change, so set before those screens exist
    /// they would be lost. Handed on once the content has appeared.
    @State private var heldURLs: [(url: URL, reservation: Int?)] = []
    /// The translation this scene's reader last showed, which a reader a
    /// link opens shows.
    @SceneStorage("readerTranslationId") private var sceneReaderTranslationID: String = ""
    @State private var scene: String?

    var body: some View {
        ZStack {
            if isReady {
                ContentView()
                    // Apple's Writing Tools in the app's SwiftUI text, sheets
                    // included, only with the AI features on: read from the
                    // settings, so once they're open.
                    .writingToolsFollowAIFeatures()
                    .offeringLibraryMove()
                    .offeringChosenModules()
                    .onAppear {
                        let urls = heldURLs
                        heldURLs = []
                        // A turn later, so the content's own observers are in
                        // place to hear what the links set.
                        DeepLinkManager.shared.handOver(urls, scene: scene, readerTranslationID: sceneReaderTranslationID)
                    }
            } else if case .stopped(let stop) = gate.state {
                LibraryStopView(stop: stop, tryAgain: gate.tryAgain, openWithout: gate.openWithout)
                    .transition(.opacity)
            } else {
                LampSplashView(moving: gate.state, isSlow: gate.hasStopped)
                    .transition(.opacity.animation(.easeInOut(duration: 0.28)))
                    // Above the interface while it fades, not behind it.
                    .zIndex(1)
            }
        }
        .background {
            WindowSceneReader { found in
                DispatchQueue.main.async { scene = found.session.persistentIdentifier }
            }
        }
        .onOpenURL { url in
            if isReady {
                DeepLinkManager.shared.handleURL(url, scene: scene, readerTranslationID: sceneReaderTranslationID)
            } else {
                heldURLs.append((url, DeepLinkManager.shared.reserveLaunchFile(url)))
            }
        }
        .onChange(of: scenePhase, initial: true) { gate.scene(gateScene, isInFront: scenePhase == .active) }
        // A scene closed during the splash hands its files on, so a place
        // it reserved never holds up the files behind it.
        .onDisappear {
            gate.scene(gateScene, isInFront: false)
            let files = heldURLs.filter { $0.reservation != nil }
            heldURLs = []
            guard !files.isEmpty else { return }
            Task {
                // Perhaps still opening, and not to be opened from here.
                await Task.detached { _ = ModuleDatabase.shared }.value
                DeepLinkManager.shared.handOver(files, apart: 0)
            }
        }
        .task {
            guard !didBootstrap else { return }
            didBootstrap = true

            // First touches, off the main thread while the splash animates,
            // side by side: the databases this device keeps opened,
            // migrating after an update; and the bundled one, unpacked when
            // the bundle has changed. The steps below read them, and on the
            // main thread they would have done all this with the screen
            // frozen.
            let start = DispatchTime.now().uptimeNanoseconds
            let personal = Task.detached(priority: .userInitiated) {
                _ = UserDatabase.shared
                _ = ModuleDatabase.shared
                return DispatchTime.now().uptimeNanoseconds - start
            }
            let bundled = Task.detached(priority: .userInitiated) {
                _ = BundledModuleDatabase.shared
                return DispatchTime.now().uptimeNanoseconds - start
            }
            let personalNS = await personal.value
            // Persist the provider before a Realm import waits for the bundle.
            // On relaunch even a just-created user.db looks like an upgrade.
            await SyncCoordinator.shared.launchTask?.value
            // Doesn't wait for the bundle: no kind needs it to move.
            await gate.pass()
            // After the gate, so the reader's translation is looked up where
            // it is now. Before anything here starts a sync pass, which could
            // take the default for their choice.
            await Self.realmMigration.value
            await LibraryRecordsMove.atLaunch()
            LibraryOpening.open()
            ModuleSyncManager.shared.startReadingConflicts()

            let bundledNS = await bundled.value
            // The reader resolves its stored ID synchronously on first display.
            var pendingListing: Task<Void, Never>?
            if !(await PhoneLibrary.waitForLaunch()) {
                pendingListing = PhoneLibrary.launchTask
            }
            LibraryOpening.prepareTranslationIndexes(afterTimeout: pendingListing) {
                StrongsIndex.shared.prepare(readerTranslationId: UserDatabase.shared.getSettings().readerTranslationId)
            }
            WidgetDataService.shared.writeAll()
            withAnimation { isReady = true }
            LibraryLaunchGate.tellWhatWasSetAside()
            let readyMS = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let waitMS = bundledNS > personalNS ? (bundledNS - personalNS) / 1_000_000 : 0
            Logger(subsystem: "com.neus.Lamp-Bible", category: "ContentBootstrapView")
                .notice("LAUNCH personal ms=\(personalNS / 1_000_000, privacy: .public) bundled ms=\(bundledNS / 1_000_000, privacy: .public) waitedOnBundle ms=\(waitMS, privacy: .public) ready ms=\(readyMS, privacy: .public)")
            _ = PhoneLibrary.launchTask
            Task.detached(priority: .utility) { ICloudModuleStorage.noteIdentity() }
            Task(priority: .utility) { await PhoneLibrary.shared.removeTakenAlongNote() }
            if !LibraryConversion.enabledKinds.isEmpty { _ = LibraryConversion.launchTask }

            // The note editor's page, loaded once the app is up rather than
            // when someone first opens a note.
            try? await Task.sleep(for: .seconds(2))
            TipTapPagePool.shared.warmUp(.note)
        }
    }
}

/// The offer to move a library only this device has kept to the new sync,
/// once a sync has found one.
private struct LibraryMoveOffer: ViewModifier {
    @ObservedObject private var sync = SyncCoordinator.shared
    /// Why the move didn't finish. Shown, because a failure dropped in
    /// silence read as a move made, and the offer came back at every launch.
    @State private var failure: (title: String, message: String)?

    func body(content: Content) -> some View {
        content
            .alert("Move to the new sync?", isPresented: $sync.libraryMoveOffered) {
                Button("Move") {
                    Task {
                        do {
                            try await SyncCoordinator.shared.movePhoneLibraryToNewSync()
                        } catch {
                            // The type only: a WebDAV error carries the
                            // request's URL, which can hold an access token.
                            let moved = error as? LibrarySyncPass.MovedButNotSynced
                            print("[LibrarySync] the library move didn't finish: \(type(of: moved?.underlying ?? error))")
                            failure = (
                                moved == nil ? "The move didn't finish" : "Moved, but not synced yet",
                                error.localizedDescription
                            )
                        }
                    }
                }
                Button("Not Now", role: .cancel) {}
            } message: {
                Text("Only this device has kept this library. The new sync keeps each module as its own file, so a change no longer uploads the whole library.\n\nUpdate Lamp Bible to 1.2.0 or later on your other devices first: older versions won't see changes made after the move.")
            }
            .alert(
                failure?.title ?? "",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure?.message ?? "")
            }
    }
}

private extension View {
    func offeringLibraryMove() -> some View { modifier(LibraryMoveOffer()) }
}

/// Shown while the library opens, as the Mac's is: the app's icon, small, with
/// the name, a hairline with a gleam of the accent passing along it, and the
/// verse the app is named for. The gleam is Core Animation's, run by the
/// render server, so it keeps moving while the main thread is busy opening the
/// library. With Reduce Motion it rests, brightening and dimming.
private struct LampSplashView: View {
    var moving = LibraryLaunchGate.State.opening
    /// From the start, once a move has stopped and is tried again.
    var isSlow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShowingSlowStartMessage = false

    private static let slowMessage = "Preparing your library. This happens once after an update."
    private static func message(moving kind: ModuleType) -> String { "Moving your \(kind.things)…\nThis happens once after an update." }

    private var message: String {
        guard isShowingSlowStartMessage || isSlow else { return "Opening your library…" }
        return switch moving {
        case .moving(let kind): Self.message(moving: kind)
        case .settingAside: "Putting what couldn’t move in Set Aside…"
        default: Self.slowMessage
        }
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            GeometryReader { proxy in
                // The icon and the words centred on the screen as one group
                // (owner, Nov 2026). On a short screen — a small phone on its
                // side — the verse stays out and the words may shrink, so
                // nothing is pushed off at any text size.
                //
                // Still, from the start: the icon no longer rises from the
                // launch screen's place, which now shows the background
                // alone (owner, 2026-11-26).
                let isShort = proxy.size.height < 560
                VStack(spacing: isShort ? 14 : 22) {
                    LampSplashIcon(size: isShort ? 56 : 72)
                    words(includingVerse: !isShort, isCompact: isShort)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .ignoresSafeArea()
        }
        // The bundled modules are unpacked and verified on a first run or after
        // an update, which takes long enough to be worth explaining.
        .task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation { isShowingSlowStartMessage = true }
        }
    }

    private func words(includingVerse: Bool, isCompact: Bool) -> some View {
        VStack(spacing: 0) {
            Text("Lamp Bible")
                .font(.system(size: 28, weight: .semibold, design: .serif))
                .lineLimit(1)
                .minimumScaleFactor(0.5)

            LampSplashShimmer(isAnimated: !reduceMotion)
                .frame(width: 160, height: 2)
                .padding(.top, 12)
                .accessibilityHidden(true)

            if includingVerse { verse }

            // Under the message, unseen, the longest of those it can change to,
            // so nothing moves at a larger text size either.
            ZStack(alignment: .top) {
                ForEach(isCompact ? [] : [Self.slowMessage, Self.message(moving: .translation), Self.message(moving: .plan)], id: \.self) {
                    line($0, isCompact: false).hidden()
                }
                line(message, isCompact: isCompact)
            }
                // Room for two lines from the start, so nothing shifts when
                // the longer message replaces the short one; more where a
                // larger text size needs it. The short one in the middle of
                // it, so the group's centre is off by a quarter line, not a
                // whole one (macos-7f).
                .frame(minHeight: 36, alignment: .center)
                .padding(.top, 24)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 24)
        // It changes with nothing for VoiceOver to land on.
        .onChange(of: message) { _, message in AccessibilityNotification.Announcement(message).post() }
    }

    private func line(_ text: String, isCompact: Bool) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 300)
            .lineLimit(isCompact ? 2 : nil)
            .minimumScaleFactor(isCompact ? 0.5 : 1)
            .fixedSize(horizontal: false, vertical: !isCompact)
    }

    private var verse: some View {
        VStack(spacing: 6) {
            Text("“Thy word is a lamp unto my feet,\nand a light unto my path.”")
                .font(.system(size: 15, design: .serif).italic())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            Text("Psalm 119:105")
                .font(.system(size: 11, weight: .medium, design: .serif))
                .tracking(0.6)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 24)
        .accessibilityElement(children: .combine)
    }
}

/// In place of the splash when the old library can't move: why, another try,
/// and the way past it, which says what it does before it does it.
private struct LibraryStopView: View {
    let stop: LibraryLaunchGate.Stop
    let tryAgain: () -> Void
    let openWithout: () -> Void
    @State private var isAsking = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 24) {
                    LampSplashIcon(size: proxy.size.height < 560 ? 56 : 72)
                    VStack(spacing: 10) {
                        Text("Your library hasn’t moved yet")
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text(stop.sentence)
                        Text("Nothing was deleted. What hasn’t moved is still on this device.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    VStack(spacing: 8) {
                        Button(action: tryAgain) { Text("Try Again").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent)
                        Button { isAsking = true } label: { Text("Open Lamp without it").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderless)
                            .padding(.vertical, 8)
                    }
                    .controlSize(.large)
                }
                .frame(maxWidth: 420)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .alert("Open Lamp without it?", isPresented: $isAsking) {
            Button("Open Lamp", action: openWithout)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(stop.consequence)
        }
    }
}

/// The app's icon, small, as a tile with the system's rounded corners.
///
/// It was the launch screen's flame alone, in the accent, at 100 points with
/// 44 above the name: large, far from the words, and plain (owner,
/// 2026-11-26, who chose this from seven static options, as on the Mac). The
/// artwork is the icon's own (`lampicon`, the 128 to 512 pixel icon images),
/// clipped as the system clips an icon.
private struct LampSplashIcon: View {
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
        Image("lampicon")
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(shape)
            // A hairline in the dark, where the icon's dark spine would
            // otherwise run into the screen.
            .overlay(shape.strokeBorder(.white.opacity(colorScheme == .dark ? 0.08 : 0), lineWidth: 1))
            .shadow(
                color: colorScheme == .dark ? .black.opacity(0.45) : Color(red: 0.47, green: 0.04, blue: 0.06).opacity(0.22),
                radius: 10, y: 8
            )
            .accessibilityHidden(true)
    }
}

/// A hairline with a gleam of the accent passing along it, for "working on
/// it" without a spinner. Unanimated, the gleam rests in the middle and only
/// brightens and dims.
private struct LampSplashShimmer: UIViewRepresentable {
    let isAnimated: Bool

    func makeUIView(context: Context) -> ShimmerView { ShimmerView() }

    func updateUIView(_ view: ShimmerView, context: Context) {
        view.isAnimated = isAnimated
    }

    final class ShimmerView: UIView {
        private let track = CALayer()
        private let gleam = CAGradientLayer()
        /// The width the gleam's sweep was set up for: a layout pass at the
        /// same width leaves it running rather than starting it again.
        private var animatedWidth: CGFloat = 0
        var isAnimated = true {
            didSet { if isAnimated != oldValue { animate() } }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            layer.addSublayer(track)
            track.masksToBounds = true
            track.addSublayer(gleam)
            gleam.startPoint = CGPoint(x: 0, y: 0.5)
            gleam.endPoint = CGPoint(x: 1, y: 0.5)
            paint()
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: ShimmerView, _: UITraitCollection) in
                view.paint()
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            track.frame = bounds
            track.cornerRadius = bounds.height / 2
            gleam.bounds = CGRect(x: 0, y: 0, width: bounds.width * 0.4, height: bounds.height)
            gleam.position = CGPoint(x: bounds.midX, y: bounds.midY)
            CATransaction.commit()
            if bounds.width != animatedWidth { animate() }
        }

        /// A layer's animations are dropped when its view leaves the window,
        /// as it does going to the background mid-launch; they are added
        /// again on its return.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { animate() }
        }

        private func paint() {
            let accent = (UIColor(named: "AccentColor") ?? .systemRed).resolvedColor(with: traitCollection)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            track.backgroundColor = UIColor.secondaryLabel.withAlphaComponent(0.18).resolvedColor(with: traitCollection).cgColor
            gleam.colors = [accent.withAlphaComponent(0).cgColor, accent.cgColor, accent.withAlphaComponent(0).cgColor]
            CATransaction.commit()
        }

        private func animate() {
            gleam.removeAllAnimations()
            animatedWidth = bounds.width
            guard bounds.width > 0 else { return }
            if isAnimated {
                let sweep = CABasicAnimation(keyPath: "position.x")
                sweep.fromValue = -bounds.width * 0.2
                sweep.toValue = bounds.width * 1.2
                sweep.duration = 1.6
                sweep.repeatCount = .infinity
                sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                gleam.add(sweep, forKey: "sweep")
            } else {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 0.35
                pulse.toValue = 1
                pulse.duration = 1.2
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                gleam.add(pulse, forKey: "pulse")
            }
        }
    }
}

/// Exists only so a screen can hold the interface orientation for as long as it
/// needs it. UIKit re-evaluates orientation against the app's supported set, so
/// a geometry request alone is undone the moment it is made; the deck viewer
/// narrows this mask while it is open and widens it again on the way out.
final class LampBibleAppDelegate: NSObject, UIApplicationDelegate {
    nonisolated(unsafe) static var supportedOrientations: UIInterfaceOrientationMask = .allButUpsideDown

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.supportedOrientations
    }

    /// The notification delegate is set before launch finishes, so a tap
    /// that launches Lamp is heard too.
    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = AgentTurnNotificationDelegate.shared
        return true
    }
}

#if DEBUG && targetEnvironment(simulator)
/// The UI test sends module sources, never a path to an existing library.
struct StudyUITestLibrary {
    static let current: Self? = {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("-lamp-study-ui-test"),
              let dictionary = process.environment["LAMP_TEST_DICTIONARY"] else { return nil }
        return Self(dictionary: dictionary, book: process.environment["LAMP_TEST_BOOK"])
    }()
    static let preferences: UserDefaults = {
        let name = "LampStudyUITests"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(true, forKey: "notesPanelVisible")
        return defaults
    }()

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let dictionary: String
    let book: String?
    /// A reading plan, followed, whose reading the reader opens at.
    let plan = ProcessInfo.processInfo.environment["LAMP_TEST_PLAN"]
    /// Says this of the notes' sync, which the fixture never runs.
    @MainActor let notesSync: NotesSyncState? = switch ProcessInfo.processInfo.environment["LAMP_TEST_NOTES_SYNC"] {
    case "conflict": .conflicts(1)
    case "unavailable": NotesSyncState(.notAvailable, backend: .webdav, conflicts: 0)
    default: nil
    }

    /// Holds writings' saves until the test lets them finish.
    @MainActor static let saves = ProcessInfo.processInfo.arguments.contains("-lamp-hold-saves") ? SaveGate() : nil

    @MainActor @Observable final class SaveGate {
        private(set) var isHeld = true
        @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            guard isHeld else { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func toggle() {
            isHeld.toggle()
            guard !isHeld else { return }
            for save in waiting { save.resume() }
            waiting = []
        }
    }

    var chatSummaries: [LampAgentRemoteChatSummary] {
        var first = LampAgentRemoteChatSummary(
            id: "light", title: "The first day", subtitle: "Genesis 1:3", kind: LampAgentRemoteChatSummary.reader,
            provider: "claude", providerName: "Claude", model: "opus", updatedAt: .now, acceptsMessages: true
        )
        first.reading = .init(verse: 1_001_003, translationID: "BSB")
        func writing(_ id: String, _ title: String, asked: String, hoursAgo: Double, own: Bool = true) -> LampAgentRemoteChatSummary {
            .init(id: "writing:" + id, title: asked, subtitle: title, kind: LampAgentRemoteChatSummary.writing, writingID: id,
                  provider: "claude", providerName: "Claude", model: "opus",
                  updatedAt: .now.addingTimeInterval(-3600 * hoursAgo), acceptsMessages: own)
        }
        return [
            first,
            writing("garden", "In the garden", asked: "Shorten the opening", hoursAgo: 1),
            // This device holds no such writing.
            writing("draft", "Psalm 23: The Lord Is My Shepherd", asked: "Edit my draft", hoursAgo: 2),
            writing("published", "Morning by Morning", asked: "What is this about?", hoursAgo: 3, own: false),
            .init(id: "parables", title: "Parables of the kingdom", kind: LampAgentRemoteChatSummary.reader,
                  provider: "codex", providerName: "Codex", updatedAt: .now.addingTimeInterval(-86400), acceptsMessages: true)
        ]
    }

    /// UITextView supplies its own accessibility children. Publish geometry
    /// separately so the test still taps through the reader's recognizer.
    @MainActor func exposeWords(in view: UITextView) {
        guard ProcessInfo.processInfo.arguments.contains("-lamp-word-targets"),
              let window = view.window else { return }
        let probe = window.subviews.compactMap { $0 as? WordFrames }.first ?? WordFrames(
            frame: CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
        )
        if probe.superview == nil {
            probe.isUserInteractionEnabled = false
            probe.isAccessibilityElement = true
            probe.accessibilityIdentifier = "lamp.reader.wordFrames"
            probe.accessibilityLabel = "Reader word frames"
            window.addSubview(probe)
        }
        probe.readers.add(view)
    }

    private final class WordFrames: UIView {
        let readers = NSHashTable<UITextView>.weakObjects()

        // Read live geometry on every snapshot, including after a pane resize
        // or a scroll that leaves the chapter's measured size unchanged.
        override var accessibilityValue: String? {
            get {
                guard let window else { return nil }
                var frames: [String: CGRect] = [:]
                for view in readers.allObjects where view.window === window {
                    var visible = view.convert(view.bounds, to: window)
                    var ancestor: UIView? = view
                    while let parent = ancestor {
                        if parent.isHidden || parent.alpha == 0 { visible = .null; break }
                        if parent.clipsToBounds {
                            visible = visible.intersection(parent.convert(parent.bounds, to: window))
                        }
                        ancestor = parent.superview
                    }
                    guard !visible.isEmpty else { continue }
                    let text = view.textStorage
                    let layout = view.layoutManager
                    layout.ensureLayout(for: view.textContainer)
                    text.enumerateAttribute(.strongsWord, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                        guard let word = value as? AnnotatedWord, let key = word.strongs.first,
                              frames[key] == nil else { return }
                        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                        let rect = layout.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
                            .offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
                        let frame = view.convert(rect, to: window)
                        if !frame.isEmpty && visible.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                            frames[key] = frame
                            // Check the rendered attributes, independently of the pane's selection.
                            let attributes = text.attributes(at: range.location, effectiveRange: nil)
                            if attributes[.underlineStyle] as? Int == NSUnderlineStyle.thick.rawValue,
                               attributes[.backgroundColor] != nil,
                               attributes[.underlineColor] as? UIColor == .lampOriginalLanguage {
                                frames["marked." + key] = frame
                            }
                        }
                    }
                    // The verses' numbers, which a tap opens the verse's menu from.
                    text.enumerateAttribute(.verseId, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                        guard let verse = value as? Int, text.attribute(.strongsWord, at: range.location, effectiveRange: nil) == nil,
                              frames["verse.\(verse)"] == nil else { return }
                        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                        let rect = layout.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
                            .offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
                        let frame = view.convert(rect, to: window)
                        if visible.contains(frame) { frames["verse.\(verse)"] = frame }
                    }
                }
                guard let data = try? JSONEncoder().encode(frames) else { return nil }
                return String(decoding: data, as: UTF8.self)
            }
            set { super.accessibilityValue = newValue }
        }
    }

    /// Add a passage and a note to the reader's in-memory copy only.
    func addVerseAnnotations(to content: inout ChapterContent) {
        guard ProcessInfo.processInfo.arguments.contains("-lamp-verse-fixture"),
              let first = content.verses.first, first.ref == 1_001_001, first.translationId == "BSB" else { return }
        content.verses[0].annotationsJson = #"""
            [{"type":"strongs","start":0,"end":16,"data":{"strongs":"H7225","lemma":"בְּרֵאשִׁית","sv":43001001,"ev":43001003}},
             {"type":"strongs","start":17,"end":20,"data":{"strongs":"H430","lemma":"אֱלֹהִים"}}]
            """#
        content.verses[0].footnotesJson = #"[{"id":"a","type":"translation","content":"The Hebrew word for God is Elohim."}]"#
        content.verses[0].footnoteRefsJson = #"[{"id":"a","offset":20}]"#
    }

    private func put(_ source: String, id: String) async throws {
        let module = try LampModuleCompiler().compile(
            data: Data(source.utf8), sourceFilename: "\(id).json",
            destinationURL: root.appendingPathComponent("\(id).lamp")
        )
        _ = try await ModuleDatabase.shared.phone.conversionLibrary.install(from: module.outputURL)
    }

    /// Puts the test's later dictionary, if it sent one, in the first one's
    /// place, and says so as a sync pass does.
    @concurrent func replaceDictionary() async throws {
        guard let later = ProcessInfo.processInfo.environment["LAMP_TEST_DICTIONARY_LATER"] else { return }
        try await put(later, id: "places")
        await ModuleDatabase.shared.phone.refreshAfterChange()
        await PictureEditionDownload.announce()
    }

    @concurrent func prepare() async throws {
        let store = ModuleDatabase.shared
        precondition(!store.isAppDatabase && store.documentsURL.standardizedFileURL.path == root.standardizedFileURL.path)
        let user = UserDatabase.shared
        precondition(user.databaseURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
                     == root.standardizedFileURL.path)
        try user.saveSyncSettings(.default)
        _ = BundledModuleDatabase.shared

        // Several fixture modules can share one library claim.
        func claim(_ kind: ModuleType) throws {
            try store.write { db in
                if !store.isClaimed(kind) { try store.recordClaim(kind, in: db) }
            }
        }
        func install(_ source: String, id: String, kind: ModuleType) async throws {
            try await put(source, id: id)
            try claim(kind)
        }
        try claim(.highlights)
        try claim(.notes)
        try claim(.devotional)
        try await install(dictionary, id: "places", kind: .dictionary)
        if let people = ProcessInfo.processInfo.environment["LAMP_TEST_PEOPLE"] {
            try await install(people, id: "people", kind: .dictionary)
        }
        if let book { try await install(book, id: "guide", kind: .book) }
        if let commentary = ProcessInfo.processInfo.environment["LAMP_TEST_COMMENTARY"] {
            try await install(commentary, id: "beginnings", kind: .commentary)
        }
        if let quiz = ProcessInfo.processInfo.environment["LAMP_TEST_QUIZ"] {
            try await install(quiz, id: "creation", kind: .quiz)
        }
        if let plan { try await install(plan, id: "today", kind: .plan) }
        try await store.phone.load()
        if plan != nil { try user.updateSettings { $0.addPlan("today") } }
        if ProcessInfo.processInfo.arguments.contains("-lamp-today-plans") {
            let plans = ReadingPlanLibrary.plansBySource().bundled
            try user.updateSettings { settings in
                for plan in plans { settings.addPlan(plan.id) }
            }
        }

        // As an older version's switch, here or on another device, left it.
        if ProcessInfo.processInfo.arguments.contains("-lamp-in-app-bible-off") {
            try user.updateSettings { $0.planInAppBible = false }
        }

        if ProcessInfo.processInfo.arguments.contains("-lamp-continue-fixture") {
            for id in ["books", "writing", "decks"] { try user.setKept(true, id: id) }
        }

        let writings = WritingStore.shared
        let since = store.personalWrites.count
        // A page longer than the screen, with a count of two figures to review.
        let marked = ProcessInfo.processInfo.arguments.contains("-lamp-marked-writing")
        let paragraphs = { (word: String) -> String in
            (1...24).map { "A \(word) flowed from Eden to water the garden, and its branch was number \($0)." }.joined(separator: "\n\n")
        }
        let writing = Devotional(meta: DevotionalMeta(id: "garden", title: "In the garden"),
                                 markdownContent: marked ? paragraphs("river") : "God planted a garden in Eden.")
        try await writings.saveNew(writing, moduleId: WritingCollection.id, publishing: false, since: since)
        if ProcessInfo.processInfo.arguments.contains("-lamp-linked-writings") {
            try await writings.saveNew(
                Devotional(meta: DevotionalMeta(id: "rivers", title: "Of rivers"),
                           markdownContent: "[Read of the garden](lampbible://writing/garden)"),
                moduleId: WritingCollection.id, publishing: false, since: since
            )
        }
        if marked {
            try LibrarySyncPass.reviewStore.save(LampWritingReview(writingID: writing.id)
                .markingAssistantChange(from: paragraphs("stream"), to: paragraphs("river")))
        }

        if ProcessInfo.processInfo.arguments.contains("-lamp-installed-writing") {
            let page = Devotional(meta: DevotionalMeta(id: "published", title: "Morning by Morning"),
                                  markdownContent: "New mercies I see.")
            let file = root.appendingPathComponent("daily.lamp")
            try LampPersonalWritingFile.archive(
                [WritingStore.libraryWriting(page, moduleId: "daily", moduleName: "Daily")], moduleID: "daily", name: "Daily"
            ).write(to: file)
            _ = try await store.phone.conversionLibrary.install(from: file)
            try await store.phone.load()
        }

        let marks = ProcessInfo.processInfo.environment["LAMP_TEST_MARKS"]
        if marks == "empty" { return }
        let scope = NotesScope(moduleId: "notes", book: 1, chapter: 1)
        let notes = NotesStore.shared
        let base = try await notes.chapter(scope)
        let link = "[Read about Eden](lampbible://dictionary?module=places&entry=eden)"
        if marks == "both" {
            try await notes.saveChapter([.verse(1, content: link)], base: base, in: scope, since: since)
            let highlights = HighlightStore(database: store)
            let set = try await highlights.makeSet(name: "Creation", description: nil, translationId: "BSB", since: since)
            let mark = HighlightEntry(setId: set.id, ref: 1_001_003, sc: 0, ec: 12)
            let write = try await store.personalWrites.entry(since: since)
            defer { write.end() }
            try await highlights.writeLibrary(.add(mark), in: write)
        } else {
            try await notes.saveChapter([.general(content: link)], base: base, in: scope, since: since)
        }
    }
}

private struct StudyUITestReader: View {
    let fixture: StudyUITestLibrary
    @Environment(\.scenePhase) private var scenePhase
    @State private var date = Date.now
    @State private var navigator = AppNavigator()
    @State private var ready = false
    @State private var showingBook = false
    @State private var failure: String?
    @State private var importAnswer: String?

    var body: some View {
        ZStack {
            if let failure {
                Text(failure)
            } else if ready && ProcessInfo.processInfo.arguments.contains("-lamp-study-today") {
                PlanView()
                    .onChange(of: scenePhase) {
                        // As tapping a finished turn's notification comes in.
                        if scenePhase == .active, ProcessInfo.processInfo.arguments.contains("-lamp-finished-turn") {
                            navigator.openWriting(id: "garden", opensAssistant: true)
                        }
                        guard scenePhase == .active, case .dictionaryEntry = navigator.path.last else { return }
                        Task { try await StudyUITestLibrary.current?.replaceDictionary() }
                    }
            } else if ready {
                @Bindable var navigator = navigator
                NavigationStack(path: $navigator.stack) {
                    Color.clear
                        .navigationDestination(for: AppNavigator.Screen.self) { screen in
                            if case .passage(let passage) = screen {
                                SplitReaderView(date: $date, initialVerseId: passage.verseID, initialTranslationId: "BSB",
                                                initialToolbarMode: passage.planMode ? .plan : nil)
                            } else if case .writings = screen {
                                DevotionalPickerView(showNewProminent: true)
                            } else if case .writing(let writing) = screen {
                                DevotionalView(linked: writing.linked)
                            }
                        }
                }
            } else {
                ProgressView()
            }
        }
        .overlay(alignment: .top) {
            if let importAnswer { Text(importAnswer).font(.caption2) }
        }
        .overlay(alignment: .leading) {
            if let saves = StudyUITestLibrary.saves {
                Button { saves.toggle() } label: {
                    Text(saves.isHeld ? "Let Saves Finish" : "Hold Saves")
                        .font(.caption2)
                        .frame(width: 60, height: 60)
                        .contentShape(.rect)
                }
            }
        }
        .lampCover(isPresented: $showingBook) { BookModuleView(moduleId: "guide") }
        .navigates(with: navigator)
        .defaultAppStorage(StudyUITestLibrary.preferences)
        .onOpenURL { url in
            switch LampbibleURL.parse(url) {
            case .verse(let verse, _, let translation):
                navigator.open(ContentView.reader(verseID: verse, translationID: translation, planMode: false))
            case .writing(let id):
                navigator.openWriting(id: id)
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
            try? FileManager.default.removeItem(at: fixture.root)
        }
        .task {
            do {
                try await fixture.prepare()
                try Task.checkCancellation()
                let pane = PhoneStudyPane.shared
                pane.apply(.pin(LampPinnedItem(kind: .lexiconEntry, moduleID: "strongs_greek", key: "G26", title: "ἀγάπη")))
                if ProcessInfo.processInfo.environment["LAMP_TEST_MARKS"] != nil {
                    pane.mode = .verse
                    StudyUITestLibrary.preferences.set(false, forKey: "notesPanelVisible")
                } else {
                    pane.mode = .notes
                }
                if ProcessInfo.processInfo.arguments.contains("-lamp-import-question") {
                    TopAlert(title: "Replace “Places”?", message: "It's already installed.", buttons: [
                        ("Replace", .default, { importAnswer = "Replaced" }), ("Keep Current", .cancel, {})
                    ]).show()
                }
                if ProcessInfo.processInfo.arguments.contains("-lamp-study-today") {
                    ready = true
                } else if fixture.book != nil {
                    showingBook = true
                } else {
                    navigator.open(.passage(fixture.plan == nil ? .init(verseID: 1_001_001)
                                            : .init(verseID: 19_117_001, planMode: true)))
                    if ProcessInfo.processInfo.arguments.contains("-lamp-open-writings") {
                        navigator.open(.writings)
                    }
                    ready = true
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = "Study fixture failed: \(error)"
                print(message)
                failure = message
            }
        }
    }
}
#endif

@main
struct LampBibleApp: App {
    @UIApplicationDelegateAdaptor(LampBibleAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    /// Nothing here opens a database on the main thread: until the first
    /// frame is drawn, the launch screen shows (`ContentBootstrapView`).
    init() {
        #if DEBUG && targetEnvironment(simulator)
        if StudyUITestLibrary.current != nil { return }
        #endif
        // Off the main thread, and only what predates this launch, so the
        // first sync can start making its own files while this runs.
        let launch = Date()
        DispatchQueue.global(qos: .utility).async {
            let swept = TemporaryFileSweeper.removeLeftovers(olderThan: launch)
            if swept.removed > 0 {
                print("[TemporaryFiles] removed \(swept.removed) left by earlier runs (\(swept.bytes / 1_000_000) MB)")
            }
        }
        // The installed voices, listed once off the main thread: asking the
        // speech service for them is slow, and the speaker button needs them.
        DispatchQueue.global(qos: .utility).async { _ = SpeechVoiceCatalog.installedVoices }
    }

    var body: some Scene {
        WindowGroup {
            // Opened links are handled by the bootstrap, which holds them
            // until the library is open.
            #if DEBUG && targetEnvironment(simulator)
            if let fixture = StudyUITestLibrary.current {
                StudyUITestReader(fixture: fixture)
            } else {
                ContentBootstrapView()
            }
            #else
            ContentBootstrapView()
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            #if DEBUG && targetEnvironment(simulator)
            if StudyUITestLibrary.current != nil { return }
            #endif
            if newPhase == .active {
                LibraryLaunchGate.shared.cameToForeground()
                LibraryOpening.whenOpen(Self.cameToForeground)
            } else if newPhase == .background {
                LibraryOpening.whenOpen(Self.wentToBackground, inBackground: true)
            }
        }
    }

    private static func cameToForeground() {
        ModuleDatabase.shared.conversionGate.setBackground(false)
        WidgetDataService.shared.refreshWidget()
        // The subscription that tells of a finished turn by iCloud.
        AgentTurnPush.refresh()
        // And alerts of requests answered since, on the Mac.
        AgentTurnPush.sweepWaitsSoon()
        // Start debounce + polling for user settings
        UserSettingsSyncManager.shared.startSync()
        // Deck files a pull couldn't fetch, tried again from the start.
        PresentationDeckSync.resetRetry()
        // Full sync from remote on foreground
        Task {
            try? await SyncCoordinator.shared.syncAll()
        }
    }

    private static func wentToBackground() {
        ModuleDatabase.shared.conversionGate.setBackground(true)
        // Refresh widget so any throttled reloads are picked up. Skips
        // the debounce and holds a background assertion so the write
        // survives suspension.
        WidgetDataService.shared.refreshWidgetImmediately()
        // Stop debounce + polling
        UserSettingsSyncManager.shared.stopSync()
        // Send what this device still has to send before suspension.
        // The assertion is taken first: whether there is anything to send is
        // asked off the main thread, and the app is held awake for the
        // asking too.
        // Until the sync claim lands there is nothing we can send.
        guard ModuleDatabase.shared.isSyncClaimed,
              let endpoint = libraryEndpoint(for: SyncCoordinator.shared.activeStorage) else { return }
        let first = !LibrarySyncPass.isInUse(at: endpoint)
        guard !first || SyncCoordinator.shared.shouldTryFirstPass else { return }
        let app = UIApplication.shared
        var bgTaskId: UIBackgroundTaskIdentifier = .invalid
        bgTaskId = app.beginBackgroundTask {
            app.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
        Task {
            defer {
                if bgTaskId != .invalid {
                    app.endBackgroundTask(bgTaskId)
                }
            }
            if !first, !(await LibrarySyncPass.hasLocalWork(at: endpoint)) { return }
            guard isActiveLibraryEndpoint(endpoint) else { return }
            _ = try? await LibrarySyncPass.runIfMigrated(storage: endpoint)
        }
    }
}

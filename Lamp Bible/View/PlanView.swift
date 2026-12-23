//
//  TodayView.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2023-11-04.
//
import SwiftUI
import UIKit
import LampCore
import LampModuleKit

/// The inputs that actually change plan metadata. Anything else (marking a
/// reading complete, changing the reader count, a sync touching an unrelated
/// column) shouldn't trigger a rebuild.
private struct PlanMetaDataInputs: Equatable {
    let planIds: [LampExactID]
    let translationId: String
    let wpm: Double
    let date: Date
}

/// Only this observer needs to redraw as the visible verse changes.
private struct PassageObserver: View {
    @SceneStorage("readerCurrentVerseId") private var readerVerseID = 1_001_001
    @Environment(AppNavigator.self) private var navigator
    let passage: AppNavigator.Passage

    var body: some View {
        Color.clear.onChange(of: readerVerseID, initial: passage.verseID == nil) {
            navigator.updatePassage(at: readerVerseID)
        }
    }
}

/// Local progress and writing saves can change Continue without a notification.
enum ContinueRefresh {
    case todayVisibilityChanged(Bool)
    case libraryAppeared

    func update(_ revision: inout Int) {
        switch self {
        case .todayVisibilityChanged(true), .libraryAppeared: revision &+= 1
        case .todayVisibilityChanged(false): break
        }
    }
}

/// Keep the last completed scan on screen while the foreground scan runs.
struct BibleAppScan {
    private(set) var displayed: Set<ExternalBibleApp>?
    private var scanning = false
    var confirmed: Set<ExternalBibleApp>? { scanning ? nil : displayed }

    var uninstalled: [ExternalBibleApp] {
        guard let displayed else { return [] }
        return externalBibleApps.filter { $0.application != nil && !displayed.contains($0) }
    }

    mutating func begin() { scanning = true }

    mutating func finish(_ installed: Set<ExternalBibleApp>) {
        displayed = installed
        scanning = false
    }
}

struct PlanView: View {
    @State private var userSettings: UserSettings?
    @State private var editableSettings = UserSettings()
    @State private var planViewRefreshId = UUID()
    @State private var showingDatePicker = false
    @State private var showingInfoModal = false
    @State private var date = Date.now
    @State private var plansMetaData: PlansMetaData = PlansMetaData(plans: [], date: Date.now, userSettings: UserSettings())
    @State private var todayScroll = ScrollPosition()
    @State private var tabMount = TabMount()
    // Track geometry without invalidating PlanView on every scroll frame.
    private final class TodayOffset { var y: CGFloat = 0 }
    @State private var todayOffset = TodayOffset()
    @State private var plans: [Plan] = []
    /// Inputs whose metadata was built from readable databases. Recorded only
    /// on success, so a build that raced a database opening is retried.
    @State private var metaDataInputs: PlanMetaDataInputs?
    /// Inputs currently being built, so concurrent refreshes don't duplicate work.
    @State private var buildingMetaDataInputs: PlanMetaDataInputs?
    @State private var metaDataRetryCount = 0
    @ObservedObject private var aiFeatures = AIFeatures.shared
    @State private var keptIDs: [String] = []
    @State private var recent: [ContinueCard] = []
    @State private var recentRevision = 0
    @State private var completed: Set<LampExactID> = []
    @Environment(\.scenePhase) private var scenePhase
    @State private var apps = BibleAppScan()
    /// Room an iPad window's controls take from the date bar.
    @State private var window = WindowControlsInsets()

    /// One excerpt per distinct next verse, retained only for this day's
    /// cards. Remounting Today must restore the same card heights.
    private struct PreviewRequest: Equatable {
        let translation: LampExactID
        let refs: Set<Int>
        let revision: Int
    }
    @State private var translationRevision = 0
    @State private var previews: [Int: ReadingsView.PreviewVerse] = [:]
    @State private var loadedPreview: PreviewRequest?

    private var previewRequest: PreviewRequest {
        let refs = plansMetaData.planMetaData.compactMap { plan in
            plan.readingMetaData.first { !completed.contains(LampExactID($0.id)) }?.sv
        }
        return PreviewRequest(translation: LampExactID(userSettings?.readerTranslationId ?? ""),
                              refs: Set(refs), revision: translationRevision)
    }

    @AppStorage(UserDatabase.libraryNoteKey) private var libraryNotePending = false
    @State private var showingLibraryNote = false
    @State private var keepError: String?
    @State private var settingsGeneration = 0
    @Environment(AppNavigator.self) private var navigator
    @State private var deckImportError: String?
    @Environment(\.colorScheme) var colorScheme

    // Deep link navigation
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared

    var body: some View {
        @Bindable var navigator = navigator
        GeometryReader { geometry in
            // Mount only the selected tab so VoiceOver sees one navigation stack.
            // Today's date and scroll position belong to PlanView across switches.
            ZStack {
                if navigator.selectedTab == .today {
                    tabStack(.today) {
                        mainContent(geometry: geometry)
                            .frame(maxWidth: .infinity)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                PlanDateToolbarView(
                                    date: $date,
                                    showingDatePicker: $showingDatePicker,
                                    availableWidth: geometry.size.width - window.leading - window.trailing
                                )
                            }
                    }
                } else {
                    tabStack(.settings) {
                        SettingsView(apps: apps, userSettings: $editableSettings,
                                     planViewRefreshId: $planViewRefreshId)
                    }
                }
            }
            .background(WindowControlsInsetReader(insets: $window))
            .planBottomBar(isVisible: navigator.planBarVisible) { PlanBottomBar(mount: tabMount) }
            .simultaneousGesture(TapGesture().onEnded { navigator.resetPendingLibrary() },
                                 isEnabled: navigator.libraryIsUp)
            .alert("Couldn’t Update Continue", isPresented: keepAlert(inLibrary: false)) {
                Button("OK", role: .cancel) {}
            } message: { Text(keepError ?? "") }
            // A .lampdeck opened from Files, Mail, or AirDrop lands in
            // the deck library rather than the module importer.
            .onChange(of: deepLinkManager.pendingDeckImportURL) { _, url in
                guard let url else { return }
                deepLinkManager.clearPendingDeckImport()
                Task {
                    do {
                        try await Task.detached(priority: .userInitiated) {
                            _ = try PresentationDeckStorage.shared.importDeck(from: url)
                        }.value
                        NotificationCenter.default.post(
                            name: .presentationDecksDidChange,
                            object: nil
                        )
                        navigator.present(.importedDecks)
                    } catch {
                        deckImportError = error.localizedDescription
                    }
                }
            }
            .alert(
                "Deck Unavailable",
                isPresented: Binding(
                    get: { deckImportError != nil },
                    set: { if !$0 { deckImportError = nil } }
                )
            ) {
                Button("OK", role: .cancel) { deckImportError = nil }
            } message: {
                Text(deckImportError ?? "")
            }
            .onChange(of: aiFeatures.isEnabled, initial: true) { navigator.redirectDisabledChats() }
            .task(id: scenePhase) {
                // Share one scan per foreground session. A tap during the
                // scan checks just the chosen scheme.
                guard scenePhase == .active else { return }
                apps.begin()
                var installed: Set<ExternalBibleApp> = []
                for app in externalBibleApps where app.application != nil {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if app.isInstalled { installed.insert(app) }
                }
                apps.finish(installed)
            }
            .task(id: previewRequest) { [request = previewRequest] in
                let verses = await Self.loadPreviews(request)
                guard !Task.isCancelled, request == previewRequest else { return }
                previews = verses
                loadedPreview = request
            }
            .task(id: recentRevision) {
                guard userSettings != nil else { return }
                #if DEBUG && targetEnvironment(simulator)
                // Recent decks live outside the temporary study library.
                guard StudyUITestLibrary.current == nil else { return }
                #endif
                let loaded = await ContinueCard.recent(keeps: Set(keptIDs))
                guard !Task.isCancelled else { return }
                recent = loaded
            }
            .onReceive(NotificationCenter.default.publisher(for: .bookReadingDidChange)) { _ in
                recentRevision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .writingsDidChange)) { _ in
                recentRevision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .presentationDecksDidChange)) { _ in
                recentRevision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { _ in
                recentRevision &+= 1
            }
            .onChange(of: navigator.path.isEmpty && navigator.selectedTab == .today) { _, isToday in
                ContinueRefresh.todayVisibilityChanged(isToday).update(&recentRevision)
            }
            .onChange(of: navigator.presented?.id) {
                if navigator.presented == nil { recentRevision &+= 1 }
            }
            .task(id: planViewRefreshId) {
                let loaded = await Task.detached(priority: .userInitiated) {
                    ReadingPlanLibrary.allPlans()
                }.value
                guard !Task.isCancelled else { return }
                plans = loaded
                refreshMetaData()
            }
            .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in
                refreshMetaData()
            }
            .onChange(of: date) {
                refreshMetaData()
            }
            // The counts come from the reader's translation, which can
            // arrive after the plan was built, or change under the
            // same id; the inputs alone can't see either.
            .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in
                translationRevision &+= 1
                metaDataInputs = nil
                buildingMetaDataInputs = nil
                metaDataRetryCount = 0
                refreshMetaData()
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name.NSCalendarDayChanged)) { _ in
                date = Date()
            }
            .fullScreenCover(item: $navigator.visibleCover, onDismiss: { recentRevision &+= 1 }) { cover in
                switch cover {
                case .deck(let deck): DeckViewerView(entry: deck)
                }
            }
            .background {
                let presenter = navigator.libraryPresenter
                Color.clear
                    .sheet(isPresented: navigator.libraryBinding(for: presenter), onDismiss: {
                        if navigator.libraryPresenter == presenter { navigator.libraryDidDismiss() }
                    }) {
                        LibrarySheet(current: navigator.currentPlace, strip: strip(inLibrary: true)) { action in
                            navigator.open(.modules(action))
                        }
                        .onAppear {
                            guard navigator.libraryPresenter == presenter else { return }
                            navigator.libraryDidAppear()
                            ContinueRefresh.libraryAppeared.update(&recentRevision)
                        }
                        .alert("Couldn’t Update Continue", isPresented: keepAlert(inLibrary: true)) {
                            Button("OK", role: .cancel) {}
                        } message: { Text(keepError ?? "") }
                    }
                    .id(presenter)
            }
        }
    }

    @concurrent private nonisolated static func loadPreviews(_ request: PreviewRequest) async -> [Int: ReadingsView.PreviewVerse] {
        var result: [Int: ReadingsView.PreviewVerse] = [:]
        for ref in request.refs {
            guard !Task.isCancelled else { break }
            result[ref] = .read(ref, translation: request.translation.string)
        }
        return result
    }

    /// Each tab has a distinct stack identity and restores its path from the navigator.
    private func tabStack<Root: View>(_ tab: AppNavigator.Tab, @ViewBuilder root: () -> Root) -> some View {
        NavigationStack(path: navigator.stack(for: tab)) {
            root()
                .navigationDestination(for: AppNavigator.Screen.self, destination: destination)
        }
        .onAppear { tabMount.didMount(tab) }
        .id(tab)
    }

    @ViewBuilder
    private func destination(_ screen: AppNavigator.Screen) -> some View {
        switch screen {
        case .passage(let passage):
            SplitReaderView(
                date: $date,
                openingNotesModule: passage.notesModule?.string,
                initialVerseId: passage.verseID,
                initialTranslationId: passage.translationID?.string,
                initialToolbarMode: passage.planMode ? .plan : nil,
                initialPlanId: passage.planID?.string
            )
            .background { PassageObserver(passage: passage) }
        case .search:
            SearchView()
        case .book(let id, let section, let place):
            BookModuleView(moduleId: id.string, initialSectionId: section?.string, initialPlace: place,
                           screenNavigator: navigator)
        case .writing(let writing):
            DevotionalView(linked: writing.linked)
        case .dictionaries:
            DictionariesView()
        case .dictionaryEntry(let place, let selection):
            DictionariesView(place: place, selection: selection)
        case .bibles:
            BiblesView()
        case .commentaries:
            CommentariesView()
        case .books:
            BookLibraryView()
        case .writings:
            DevotionalPickerView(
                isFullScreen: false, showNewProminent: true, initialModuleId: WritingCollection.id
            )
        case .decks:
            DeckLibraryView(inSheet: false)
        case .chats:
            if aiFeatures.isEnabled { ChatsView() }
        case .notesAndHighlights:
            NotesAndHighlightsView()
        case .quizzes:
            QuizLibraryView()
        case .plans:
            PlanPickerView()
        case .modules(let action):
            ModuleManagerView(initialAction: action)
        case .settingsPage(.modules):
            ModuleManagerView(inSettings: true)
        case .settingsPage(.translations):
            ModuleSettingsView(userSettings: editableSettings)
        }
    }

    // MARK: - Meta Data Loading

    /// Refresh settings, then rebuild plan metadata only if something it depends
    /// on actually moved. The build itself queries the bundled database once per
    /// reading, so it runs off the main thread.
    private func refreshMetaData() {
        settingsGeneration &+= 1
        let generation = settingsGeneration
        Task {
            let (today, ids, translation) = await Task.detached(priority: .userInitiated) {
                let database = UserDatabase.shared
                let today = database.settingsForToday()
                return (today, Set(database.getCompletedReadings().map { LampExactID($0.id) }),
                        today.settings.readerTranslation)
            }.value
            guard generation == settingsGeneration else { return }
            if userSettings == nil || keptIDs != today.keptIDs {
                keptIDs = today.keptIDs
                recentRevision &+= 1
            }
            completed = ids
            refreshMetaData(using: today.settings, translation: translation)
        }
    }

    private func refreshMetaData(using settings: UserSettings, translation: String) {
        userSettings = settings
        if navigator.selectedTab == .today { editableSettings = settings }

        // Metadata is only ever displayed for selected plans, so don't build the
        // rest.
        let selectedPlans = plans.filter { settings.isPlanSelected($0.id) }
        let inputs = PlanMetaDataInputs(
            planIds: selectedPlans.map(\.exactID),
            translationId: translation,
            wpm: settings.planWpm,
            date: date
        )

        guard inputs != metaDataInputs, inputs != buildingMetaDataInputs else { return }
        buildingMetaDataInputs = inputs

        let buildDate = date
        DispatchQueue.global(qos: .userInitiated).async {
            let built = PlansMetaData(plans: selectedPlans, date: buildDate, userSettings: settings)
            DispatchQueue.main.async {
                // Drop the result if a newer refresh has superseded this one
                guard inputs == buildingMetaDataInputs else { return }
                buildingMetaDataInputs = nil
                plansMetaData = built
                guard built.isFullyResolved else {
                    // The verse and word tallies came back from a database that
                    // wasn't readable yet, so they are zeroes rather than
                    // answers. Recording these inputs would make every later
                    // refresh short-circuit on them for the rest of the
                    // session, which is why this used to need a relaunch.
                    metaDataInputs = nil
                    scheduleMetaDataRetry()
                    return
                }
                metaDataInputs = inputs
                metaDataRetryCount = 0
            }
        }
    }

    /// Tries again shortly after an unresolved build. Nothing is guaranteed to
    /// announce a database finishing its open — `reopenDatabase()` is silent on
    /// its failure path — so the view asks again rather than waiting to be told.
    private func scheduleMetaDataRetry() {
        guard metaDataRetryCount < 10 else { return }
        metaDataRetryCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            refreshMetaData()
        }
    }

    // MARK: - Library and Continue

    private func keepAlert(inLibrary: Bool) -> Binding<Bool> {
        Binding(get: { keepError != nil && navigator.showingLibrary == inLibrary },
                set: { if !$0 { keepError = nil } })
    }

    private func strip(inLibrary: Bool) -> ContinueStrip {
        let today = inLibrary && Calendar.current.isDateInToday(date) && plansMetaData.date == date
            ? ContinueCard.reading(in: plansMetaData.planMetaData.filter { userSettings?.isPlanSelected($0.id) == true },
                                   completed: completed) : nil
        return ContinueStrip(
            inLibrary: inLibrary,
            cards: ContinueCard.ordered(today: today, keeps: keptIDs, recent: recent, aiEnabled: aiFeatures.isEnabled),
            keeps: Set(keptIDs),
            open: { target in
                if inLibrary { navigator.showingLibrary = false }
                open(target)
            },
            setKept: { id, kept in
                Task {
                    do {
                        try await Task.detached {
                            try UserDatabase.shared.setKept(kept, id: id)
                        }.value
                    } catch {
                        keepError = error.localizedDescription
                    }
                }
            }
        )
    }

    private func open(_ target: ContinueTarget) {
        switch target {
        case .place(let place):
            PhoneLibraryPlaces.open(place, in: navigator)
        case .reading(let reading, let planID):
            if let settings = userSettings, !settings.planInAppBible {
                openOutsideLamp(reading, appName: settings.planExternalBible)
            } else {
                navigator.open(ReadingsView.reader(at: reading, planID: planID))
            }
        case .book(let id):
            navigator.open(.book(LampExactID(id)))
        case .writing(let id):
            navigator.openWriting(asScreen: true) { await LinkedWriting.load(id: id) }
        case .deck(let deck):
            navigator.openCover(.deck(deck))
        }
    }

    /// Match the plan’s reading rows. With no Bible selected, tapping a
    /// reading marks it read or undoes its tick.
    private func openOutsideLamp(_ reading: ReadingMetaData, appName: String?) {
        let app = ReadingsView.appAtTap(named: appName, installed: apps.confirmed)
        Task {
            if let app {
                let url = await Task.detached { app.getFullUrl(sv: reading.sv, ev: reading.ev) }.value
                guard let url, await UIApplication.shared.open(url) else { return }
            }
            let id = reading.id
            await Task.detached {
                let db = UserDatabase.shared
                if !db.isReadingCompleted(id) { try? db.addCompletedReading(id) }
                else if app == nil { try? db.removeCompletedReading(id) }
            }.value
            WidgetDataService.shared.refreshWidget()
        }
    }

    @ViewBuilder
    private var continueSection: some View {
        if showingLibraryNote || libraryNotePending {
            HStack {
                Text("Books, Writing and Decks are now in Library.")
                    .font(.subheadline)
                Spacer()
                Button("Dismiss", systemImage: "xmark") { showingLibraryNote = false }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .onAppear {
                showingLibraryNote = true
                libraryNotePending = false
            }
            .onDisappear { showingLibraryNote = false }
        }
        strip(inLibrary: false)
    }

    // MARK: - Main Content

    @ViewBuilder
    private func mainContent(geometry: GeometryProxy) -> some View {
        VStack {
            if let userSettings {
                if userSettings.planIds.isEmpty {
                    GeometryReader { viewport in
                        ScrollView {
                            VStack(spacing: 0) {
                                continueSection.padding(.horizontal, 16)
                                emptyStateView
                            }
                            .frame(minHeight: viewport.size.height)
                        }
                    }
                    .background(LampTheme.groupedBackground.ignoresSafeArea())
                } else {
                    plansScrollView(geometry: geometry)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Empty State

    @ViewBuilder
    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Spacer()
            LampPlanArtwork(planId: "empty", size: 84, isFollowed: true)
            VStack(spacing: 8) {
                Text("Read Through the Bible")
                    .font(.title2.weight(.bold))
                Text("Follow a daily plan, and each day's readings wait for you here.")
                    .font(.body)
                    .foregroundStyle(LampTheme.caption)
                    .multilineTextAlignment(.center)
            }
            NavigationLink(value: AppNavigator.Screen.plans) {
                Label("Reading Plan", systemImage: "plus")
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background(LampTheme.groupedBackground.ignoresSafeArea())
    }

    // MARK: - Plans Scroll View

    @ViewBuilder
    private func plansScrollView(geometry: GeometryProxy) -> some View {
        ScrollView {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    continueSection
                    plansHeader
                    ForEach(plans, id: \.exactID) { plan in
                        planSection(plan: plan, geometry: geometry, proxy: proxy)
                    }
                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 16)
            }
        }
        .scrollPosition($todayScroll)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            // At the top the content offset is minus the top inset.
            max(0, geometry.contentOffset.y + geometry.contentInsets.top)
        } action: { _, y in
            todayOffset.y = y
        }
        .onDisappear {
            // Prepare the next mount without scrolling the live list as a drag settles.
            todayScroll.scrollTo(y: todayOffset.y)
        }
        .background(LampTheme.groupedBackground.ignoresSafeArea())
    }

    // MARK: - Plans Header

    /// Plan management belongs next to the plans themselves rather than in the
    /// bottom bar, where it held a permanent slot for something you set once.
    /// The empty state already offers the same destination.
    private var plansHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Daily Reading")
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)

            Spacer()

            // Following, making and deleting plans: more than adding one.
            NavigationLink(value: AppNavigator.Screen.plans) {
                Label("Manage", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.regular)
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 4)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    // MARK: - Plan Section

    @ViewBuilder
    private func planSection(plan: Plan, geometry: GeometryProxy, proxy: ScrollViewProxy) -> some View {
        // Metadata can lag a plan-list change by a frame, so tolerate a miss
        // instead of trapping.
        if userSettings?.isPlanSelected(plan.id) == true,
           let planMetaData = plansMetaData.planMetaData.first(where: { LampExactID.same($0.id, plan.id) }) {
            let readings = planMetaData.readingMetaData

            Color.clear.frame(height: 0).id(plan.name)

            Group {
                if !readings.isEmpty {
                    readingsContent(planMetaData: planMetaData, geometry: geometry)
                } else {
                    planHeader(plan: plan, planMetaData: planMetaData, readings: readings)
                }
            }
            .onChange(of: date) {
                proxy.scrollTo(plan.name)
            }
            .padding(.bottom, 28)
        }
    }

    // MARK: - Plan Header

    /// A plan with nothing to read on this date: its name, and saying so.
    @ViewBuilder
    private func planHeader(plan: Plan, planMetaData: PlanMetaData, readings: [ReadingMetaData]) -> some View {
        HStack(spacing: 14) {
            LampPlanArtwork(planId: plan.id, size: 48, isFollowed: true)
            VStack(alignment: .leading, spacing: 3) {
                Text(plan.name)
                    .font(.headline)
                if readings.isEmpty {
                    Text("No readings for today")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(LampTheme.Space.l)
        .background(LampTheme.card, in: RoundedRectangle(cornerRadius: LampTheme.Radius.card, style: .continuous))
    }

    // MARK: - Readings Content

    @ViewBuilder
    private func readingsContent(planMetaData: PlanMetaData, geometry: GeometryProxy) -> some View {
        if let settings = userSettings {
            ReadingsView(
                userSettings: settings, completed: $completed,
                readerCount: Binding(
                    get: { userSettings?.planReaderCount ?? settings.planReaderCount },
                    set: { count in
                        userSettings?.planReaderCount = count
                        try? UserDatabase.shared.updateSettings { $0.planReaderCount = count }
                    }
                ),
                apps: apps,
                upNext: loadedPreview?.translation == LampExactID(settings.readerTranslationId)
                    && loadedPreview?.revision == translationRevision ? previews : [:],
                planMetaData: planMetaData,
                stackHorizontally: geometry.size.width >= 600
            )
            .frame(maxWidth: .infinity)
        }
    }

}

enum PlanBarItem: Int, CaseIterable {
    case today, read, library, search, settings

    var title: String {
        switch self {
        case .today: "Today"
        case .read: "Read"
        case .library: LampLibraryPlaces.title
        case .search: "Search"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .today: LampLibraryPlace.today.systemImage
        case .read: "book.fill"
        case .library: LampLibraryPlaces.systemImage
        case .search: LampLibraryPlace.search.systemImage
        case .settings: "gear"
        }
    }

    var tab: AppNavigator.Tab? {
        switch self {
        case .today: .today
        case .settings: .settings
        case .read, .library, .search: nil
        }
    }

    var identifier: String { "lamp.bar.\(title)" }

    @MainActor func perform(in navigator: AppNavigator) {
        switch self {
        case .today, .settings:
            if let tab { navigator.select(tab) }
        case .read: navigator.open(.passage(.init()))
        case .library: navigator.libraryTapped()
        case .search: navigator.open(.search)
        }
    }
}

/// Start the lens in the bar's own transaction. The stack mounts on the
/// next refresh, and a second tap can supersede the pending switch.
@MainActor final class TabMount {
    private var link: CADisplayLink?
    private var mount: (() -> Void)?
    weak var bar: UIView?
    private var outgoing: UIView?
    private var destination: AppNavigator.Tab?
    private(set) var expiry: Task<Void, Never>?
    private let waitForExpiry: @MainActor () async throws -> Void

    init(waitForExpiry: @escaping @MainActor () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(500))
    }) {
        self.waitForExpiry = waitForExpiry
    }

    func sceneChanged(_ phase: ScenePhase, pending: inout AppNavigator.Tab?) {
        guard phase != .active else { return }
        cancel()
        pending = nil
    }

    func select(_ tab: AppNavigator.Tab, in navigator: AppNavigator) {
        // Navigation can overtake a tap while it waits for the refresh.
        guard navigator.selectedTab != tab else { return }
        holdPage(until: tab)
        navigator.select(tab)
    }

    /// Keep only pixels from the outgoing page through the incoming stack's
    /// first layout. A second live NavigationStack leaks into VoiceOver even
    /// when hidden. Exclude the bar so the lens keeps moving independently.
    private func holdPage(until tab: AppNavigator.Tab) {
        guard let bar, let window = bar.window else { return }
        var rect = window.bounds
        rect.size.height = bar.convert(bar.bounds, to: window).minY - rect.minY
        guard rect.height > 0,
              let image = window.resizableSnapshotView(from: rect, afterScreenUpdates: false, withCapInsets: .zero)
        else { return }
        image.isUserInteractionEnabled = false
        image.accessibilityElementsHidden = true
        image.frame = rect
        window.addSubview(image)
        outgoing = image
        destination = tab
        // A replacement route can prevent the destination from appearing
        // even while the scene and its bar remain visible.
        expiry = Task {
            try? await waitForExpiry()
            guard !Task.isCancelled else { return }
            removePage()
        }
    }

    func didMount(_ tab: AppNavigator.Tab) {
        guard destination == tab else { return }
        // onAppear runs before the first draw. Release on the next refresh.
        onRefresh { [weak self] in self?.removePage() }
    }

    func schedule(_ mount: @escaping () -> Void) {
        cancel()
        onRefresh(mount)
    }

    private func onRefresh(_ mount: @escaping () -> Void) {
        link?.invalidate()
        self.mount = mount
        let link = CADisplayLink(target: self, selector: #selector(refresh))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    private func removePage() {
        expiry?.cancel()
        expiry = nil
        outgoing?.removeFromSuperview()
        outgoing = nil
        destination = nil
    }

    func cancel() {
        removePage()
        link?.invalidate()
        link = nil
        mount = nil
    }

    @objc func refresh() {
        link?.invalidate()
        link = nil
        let action = mount
        mount = nil
        action?()
    }
}

private struct PlanBottomBar: View {
    private static let fallbackHeight: CGFloat = 58
    @Environment(AppNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase
    @State private var pending: AppNavigator.Tab?
    let mount: TabMount

    var body: some View {
        Group {
            if #available(iOS 26, *) {
                NativePlanBar(selected: pending ?? navigator.selectedTab, mount: mount, activate: activate)
                    .onChange(of: pending) { _, next in
                        guard let next else { return }
                        mount.schedule {
                            guard pending == next else { return }
                            pending = nil
                            guard navigator.planBarVisible, !navigator.libraryIsUp,
                                  navigator.cover == nil, navigator.presented == nil else { return }
                            mount.select(next, in: navigator)
                        }
                    }
                    .onChange(of: scenePhase) {
                        mount.sceneChanged(scenePhase, pending: &pending)
                    }
                    .onDisappear {
                        mount.cancel()
                        pending = nil
                    }
            } else {
                fallbackBar
                    .padding(4)
                    .frame(height: Self.fallbackHeight)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 20)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isTabBar)
            }
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func activate(_ item: PlanBarItem) {
        if #available(iOS 26, *), let tab = item.tab, tab != navigator.selectedTab {
            pending = tab
        } else {
            mount.cancel()
            if item.tab == nil, let pending { navigator.select(pending) }
            pending = nil
            item.perform(in: navigator)
        }
    }

    private var fallbackBar: some View {
        HStack(spacing: 0) {
            ForEach(PlanBarItem.allCases, id: \.self) { item in
                let active = item.tab == navigator.selectedTab
                Button { activate(item) } label: {
                    VStack(spacing: 2) {
                        Image(systemName: item.symbol)
                            .font(.body.weight(.medium))
                            .imageScale(.large)
                            .frame(minHeight: 26)
                        Text(item.title).font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.fallbackHeight - 8)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(item.title)
                .accessibilityIdentifier(item.identifier)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
    }
}

@available(iOS 26, *)
private struct NativePlanBar: UIViewRepresentable {
    let selected: AppNavigator.Tab
    let mount: TabMount
    let activate: (PlanBarItem) -> Void

    func makeUIView(context: Context) -> PlanBarControls { PlanBarControls() }

    func updateUIView(_ view: PlanBarControls, context: Context) {
        view.attach(to: mount)
        view.activate = activate
        view.bar.tintColor = UIColor(Color.accentColor)
        view.select(selected)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PlanBarControls, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: uiView.fittingHeight(width))
    }
}

/// UIKit owns the glass and tracks gestures beginning on a tab. The other
/// three targets are siblings so even touch-down never reaches the lens.
@available(iOS 26, *)
final class PlanBarControls: UIView, UITabBarDelegate, UILargeContentViewerInteractionDelegate {
    // Keep UIKit in the compact, stacked layout even in a wide window.
    private static let maximumWidth: CGFloat = 440
    let bar = UITabBar()
    var activate: ((PlanBarItem) -> Void)?
    private weak var mount: TabMount?

    func attach(to mount: TabMount) {
        self.mount = mount
        mount.bar = self
    }

    private final class TargetButton: UIButton {
        override func accessibilityActivate() -> Bool {
            sendActions(for: .primaryActionTriggered)
            return true
        }
    }

    private var buttons: [UIButton] = []
    private var selected = AppNavigator.Tab.today
    private var returning: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        bar.traitOverrides.horizontalSizeClass = .compact
        bar.traitOverrides.verticalSizeClass = .regular
        bar.itemPositioning = .fill
        bar.unselectedItemTintColor = .label
        bar.items = PlanBarItem.allCases.map {
            UITabBarItem(title: $0.title, image: UIImage(systemName: $0.symbol), tag: $0.rawValue)
        }
        bar.delegate = self
        addSubview(bar)

        // One ordered set of real buttons for VoiceOver, keyboard activation
        // and Voice Control. UIKit's copies would announce actions as tabs.
        bar.accessibilityElementsHidden = true
        accessibilityTraits.insert(.tabBar)
        addInteraction(UILargeContentViewerInteraction(delegate: self))
        buttons = PlanBarItem.allCases.map { item in
            let button = TargetButton(frame: .zero)
            button.isAccessibilityElement = true
            button.accessibilityIdentifier = item.identifier
            button.accessibilityLabel = item.title
            button.accessibilityUserInputLabels = [item.title]
            button.showsLargeContentViewer = true
            button.largeContentTitle = item.title
            button.largeContentImage = UIImage(systemName: item.symbol)
            button.scalesLargeContentImage = true
            button.addAction(UIAction { [weak self] _ in
                self?.perform(item)
            }, for: .primaryActionTriggered)
            addSubview(button)
            return button
        }
        accessibilityElements = buttons
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func fittingHeight(_ width: CGFloat) -> CGFloat {
        bar.sizeThatFits(CGSize(width: min(width, Self.maximumWidth), height: .greatestFiniteMagnitude)).height
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: fittingHeight(bounds.width))
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        let inset = max(0, (bounds.width - Self.maximumWidth) / 2)
        bar.frame = bounds.insetBy(dx: inset, dy: 0)
        bar.layoutIfNeeded()
        let area = bar.frame.inset(by: bar.layoutMargins)
        let width = area.width / CGFloat(buttons.count)
        for (index, button) in buttons.enumerated() {
            let slot = effectiveUserInterfaceLayoutDirection == .rightToLeft ? buttons.count - 1 - index : index
            button.frame = CGRect(x: area.minX + CGFloat(slot) * width, y: bounds.minY,
                                  width: width, height: bounds.height)
        }
    }

    func largeContentViewerInteraction(
        _ interaction: UILargeContentViewerInteraction, itemAt point: CGPoint
    ) -> UILargeContentViewerItem? {
        buttons.first { $0.frame.contains(point) }
    }

    func largeContentViewerInteraction(
        _ interaction: UILargeContentViewerInteraction, didEndOn item: UILargeContentViewerItem?, at point: CGPoint
    ) {
        guard let button = item as? UIButton, buttons.contains(button) else { return }
        button.sendActions(for: .primaryActionTriggered)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit === self { return nil }
        guard event?.type == .touches, !UIAccessibility.isReduceMotionEnabled,
              !UILargeContentViewerInteraction.isEnabled,
              let button = hit as? UIButton,
              let index = buttons.firstIndex(of: button), PlanBarItem.allCases[index].tab != nil else { return hit }
        return bar.hitTest(convert(point, to: bar), with: event) ?? hit
    }

    func select(_ tab: AppNavigator.Tab) {
        selected = tab
        guard returning == nil else { return }
        restore(animated: false)
    }

    private func restore(animated: Bool) {
        let target = bar.items?.first { PlanBarItem(rawValue: $0.tag)?.tab == selected }
        if bar.selectedItem !== target {
            let update = {
                self.bar.selectedItem = target
                // UIKit drops the titles of a bar laid out with no size,
                // and brings each back only when its item is next selected.
                if !self.bar.bounds.isEmpty { self.bar.layoutIfNeeded() }
            }
            if animated && !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(springDuration: 0.35, animations: update)
            } else {
                UIView.performWithoutAnimation(update)
            }
        }
        for (item, button) in zip(PlanBarItem.allCases, buttons) {
            button.isSelected = item.tab == selected
            button.accessibilityTraits = button.isSelected ? [.button, .selected] : .button
        }
    }

    private func perform(_ item: PlanBarItem) {
        if let tab = item.tab {
            returning?.cancel()
            returning = nil
            selected = tab
            restore(animated: true)
        }
        activate?(item)
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        guard let choice = PlanBarItem(rawValue: item.tag) else { return }
        if choice.tab == nil {
            // A drag can finish over an action. UIKit has no completion
            // callback for the landing and ignores a change in didSelect.
            // Leave the real selection alone until the glass has settled.
            returning?.cancel()
            returning = Task { [weak self] in
                if !UIAccessibility.isReduceMotionEnabled {
                    try? await Task.sleep(for: .milliseconds(900))
                }
                guard !Task.isCancelled, let self else { return }
                returning = nil
                restore(animated: true)
            }
        }
        perform(choice)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            if mount?.bar === self { mount?.cancel() }
            returning?.cancel()
            returning = nil
        } else {
            restore(animated: false)
        }
    }
}

private extension View {
    /// The page fades out beneath the bar, as it does beneath the reader's.
    /// Without it a plan's red card shows through the glass, and the selected
    /// tab is the accent on red.
    private var barFade: some View {
        LinearGradient(
            stops: [
                .init(color: LampTheme.groupedBackground.opacity(0), location: 0),
                .init(color: LampTheme.groupedBackground.opacity(0.9), location: 0.4),
                .init(color: LampTheme.groupedBackground.opacity(0.95), location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
        .padding(.top, -28)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Both stacks scroll beneath the same bar.
    @ViewBuilder
    func planBottomBar<Bar: View>(isVisible: Bool, @ViewBuilder _ bar: () -> Bar) -> some View {
        let spacing: CGFloat? = isVisible ? nil : 0
        let animatedBar = ZStack {
            if isVisible { bar() }
        }
        .animation(.smooth(duration: 0.35), value: isVisible)
        if #available(iOS 26.0, *) {
            // Measure the bar at the window edge, including its own safe
            // area. Reserve exactly that height for either scroll view.
            safeAreaInset(edge: .bottom, spacing: 0) {
                animatedBar.background(alignment: .bottom) {
                    if isVisible { barFade }
                }
            }
            .ignoresSafeArea(.container, edges: isVisible ? .bottom : [])
        } else {
            safeAreaInset(edge: .bottom, spacing: spacing) { animatedBar }
        }
    }
}

#Preview {
    PlanView().environment(AppNavigator())
}

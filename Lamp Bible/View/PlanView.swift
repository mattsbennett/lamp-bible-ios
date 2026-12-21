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

struct PlanView: View {
    @State private var userSettings: UserSettings?
    @State private var editableSettings = UserSettings()
    @State private var planViewRefreshId = UUID()
    @State private var showingDatePicker = false
    @State private var showingInfoModal = false
    @State private var date = Date.now
    @State private var plansMetaData: PlansMetaData = PlansMetaData(plans: [], date: Date.now, userSettings: UserSettings())
    @State private var todayScroll = ScrollPosition()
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
    @AppStorage(UserDatabase.libraryNoteKey) private var libraryNotePending = false
    @State private var showingLibraryNote = false
    @State private var keepError: String?
    @State private var settingsGeneration = 0
    @Environment(AppNavigator.self) private var navigator
    @State private var deckImportError: String?
    @Environment(\.colorScheme) var colorScheme

    private var inactiveBarColor: Color {
        if #available(iOS 26, *) { return .primary }
        return .secondary
    }

    // Deep link navigation
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared

    var body: some View {
        @Bindable var navigator = navigator
        GeometryReader { geometry in
            // Mount only the selected tab so VoiceOver sees one navigation stack.
            // Today's date and scroll position belong to PlanView across switches.
            Group {
                if navigator.selectedTab == .today {
                    tabStack(.today) {
                        mainContent(geometry: geometry)
                            .frame(maxWidth: .infinity)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                PlanDateToolbarView(
                                    date: $date,
                                    showingDatePicker: $showingDatePicker,
                                    availableWidth: geometry.size.width
                                )
                            }
                    }
                } else {
                    tabStack(.settings) {
                        SettingsView(externalApps: externalBibleApps, userSettings: $editableSettings,
                                     planViewRefreshId: $planViewRefreshId)
                    }
                }
            }
            .planBottomBar(isVisible: navigator.path.isEmpty) { bottomBar }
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
                do {
                    try PresentationDeckStorage.shared.importDeck(from: url)
                    NotificationCenter.default.post(
                        name: .presentationDecksDidChange,
                        object: nil
                    )
                    navigator.present(.importedDecks)
                } catch {
                    deckImportError = error.localizedDescription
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

    /// Each tab has a distinct stack identity and restores its path from the navigator.
    private func tabStack<Root: View>(_ tab: AppNavigator.Tab, @ViewBuilder root: () -> Root) -> some View {
        NavigationStack(path: navigator.stack(for: tab)) {
            root()
                .navigationDestination(for: AppNavigator.Screen.self, destination: destination)
        }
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
            DevotionalView(devotional: writing.linked.devotional, moduleId: writing.linked.moduleId)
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
            ModuleManagerView(backTo: "Settings")
        case .settingsPage(.translations):
            ModuleSettingsView(userSettings: $editableSettings)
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

    // MARK: - Bottom Bar

    private static let bottomBarHeight: CGFloat = 58

    private var bottomBar: some View {
        HStack(spacing: 0) {
            bottomBarButton("Today", systemImage: LampLibraryPlace.today.systemImage, tab: .today) {
                navigator.select(.today)
            }
            bottomBarButton("Read", systemImage: "book.fill") { navigator.open(.passage(.init())) }
            bottomBarButton(LampLibraryPlaces.title, systemImage: LampLibraryPlaces.systemImage) {
                navigator.libraryTapped()
            }
            bottomBarButton("Search", systemImage: LampLibraryPlace.search.systemImage) { navigator.open(.search) }
            bottomBarButton("Settings", systemImage: "gear", tab: .settings) {
                navigator.select(.settings)
            }
        }
        .buttonStyle(.plain)
        .padding(4)
        .frame(height: Self.bottomBarHeight)
        .modifier(BottomBarGlass())
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func bottomBarButton(
        _ title: String,
        systemImage: String,
        tab: AppNavigator.Tab? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let selected = tab == navigator.selectedTab
        return Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.body.weight(.medium))
                    .imageScale(.large)
                    .frame(height: 26)
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(selected ? Color.accentColor : inactiveBarColor)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if #available(iOS 26, *), selected {
                    Capsule().fill(.primary.opacity(0.08)).glassEffect(.regular, in: Capsule())
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("lamp.bar.\(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Library and Continue

    private func keepAlert(inLibrary: Bool) -> Binding<Bool> {
        Binding(get: { keepError != nil && navigator.showingLibrary == inLibrary },
                set: { if !$0 { keepError = nil } })
    }

    private func strip(inLibrary: Bool) -> ContinueStrip {
        let today = Calendar.current.isDateInToday(date) && plansMetaData.date == date
            ? ContinueCard.reading(in: plansMetaData.planMetaData.filter { userSettings?.isPlanSelected($0.id) == true },
                                   completed: completed) : nil
        return ContinueStrip(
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
        let app = externalBibleApps.first { $0.name == appName && $0.isInstalled }
        Task {
            if let app {
                let url = await Task.detached { app.getFullUrl(sv: reading.sv, ev: reading.ev) }.value
                guard let url, await UIApplication.shared.open(url) else { return }
            }
            let id = reading.id
            let ids = await Task.detached {
                let db = UserDatabase.shared
                if !db.isReadingCompleted(id) { try? db.addCompletedReading(id) }
                else if app == nil { try? db.removeCompletedReading(id) }
                return db.getCompletedReadingIds()
            }.value
            CompletedReadingsCache.ids = ids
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
            .padding(.vertical, 8)
    }

    // MARK: - Main Content

    @ViewBuilder
    private func mainContent(geometry: GeometryProxy) -> some View {
        VStack {
            if let userSettings {
                if userSettings.planIds.isEmpty {
                    ScrollView {
                        VStack(spacing: 0) {
                            continueSection.padding(.horizontal, 16)
                            emptyStateView
                        }
                        .frame(minHeight: geometry.size.height - Self.bottomBarHeight)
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
        if geometry.size.width < 600 {
            ReadingsView(
                planMetaData: planMetaData,
                stackHorizontally: false
            )
            .frame(maxWidth: .infinity)
        } else {
            ReadingsView(
                planMetaData: planMetaData,
                stackHorizontally: true
            )
        }
    }

}

/// The shared tab bar uses material on systems without glass.
private struct BottomBarGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

private extension View {
    /// Both stacks scroll beneath the same bar.
    @ViewBuilder
    func planBottomBar<Bar: View>(isVisible: Bool, @ViewBuilder _ bar: () -> Bar) -> some View {
        let spacing: CGFloat? = isVisible ? nil : 0
        let animatedBar = ZStack {
            if isVisible { bar() }
        }
        .animation(.smooth(duration: 0.35), value: isVisible)
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: spacing) { animatedBar }
        } else {
            safeAreaInset(edge: .bottom, spacing: spacing) { animatedBar }
        }
    }
}

#Preview {
    PlanView().environment(AppNavigator())
}

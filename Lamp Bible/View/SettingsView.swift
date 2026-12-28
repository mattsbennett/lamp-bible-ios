//
//  SettingsView.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2023-11-06.
//

import SwiftUI
import Combine
import GRDB
import AVFoundation
import LampCore
import LampModuleKit

/// Pictures the notes name that no device can get.
struct UnsuppliedPicturesNotice: View {
    let paths: [String]

    var body: some View {
        if !paths.isEmpty {
            let names = paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            Label(
                "Your notes refer to pictures that aren't on this device or the server: \(names). Other devices show them as missing until they're added back here.",
                systemImage: "paperclip"
            )
            .font(.footnote)
            .foregroundStyle(.orange)
        }
    }
}

/// The writings sync left on this device over a picture, in core's words,
/// each on a line of its own.
struct HeldWritingsNotice: View {
    let held: [LampWritingPictureFault]

    var body: some View {
        let lines = LampWritingPictureFault.waitingLines(held)
        if !lines.isEmpty {
            Label {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
                }
            } icon: {
                Image(systemName: "exclamationmark.icloud")
            }
            .font(.footnote)
            .foregroundStyle(.orange)
        }
    }
}

struct SettingsPageTitle: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.largeTitle.bold())
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("lamp.header.title")
    }
}

/// The title belongs to the list. Only the controls float above it.
struct SettingsControls<Actions: View>: View {
    @State private var window = WindowControlsInsets()
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack {
            LampBackButton().padding(.leading, window.leading)
            Spacer()
            actions().padding(.trailing, window.trailing)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .frame(minHeight: LampHeaderGeometry.expandedHeight)
        .background(WindowControlsInsetReader(insets: $window))
    }
}

extension View {
    /// Keep controls outside the list's scroll-edge bar. The margin scrolls
    /// away with the title, while the buttons hit-test above every row.
    func settingsPage<Actions: View>(@ViewBuilder actions: @escaping () -> Actions) -> some View {
        navigationBarBackButtonHidden(true)
            .toolbar(.hidden, for: .navigationBar)
            .contentMargins(.top, LampHeaderGeometry.expandedHeight, for: .scrollContent)
            .overlay(alignment: .top) {
                SettingsControls(actions: actions).zIndex(1)
            }
    }
}

struct SettingsView: View {
    /// Sync timestamps change independently of the provider being edited.
    struct Provider: Equatable {
        let backend: SyncBackend
        let url: String
        let username: String

        init(_ settings: SyncSettings) {
            backend = settings.backend
            url = settings.webdavURL ?? ""
            username = settings.webdavUsername ?? ""
        }

        func canSwitch(loaded: Self?, pending: SyncBackend?) -> Bool {
            loaded == self && pending == nil
        }
    }

    /// "1.2.0 (1)": the marketing version and the build.
    static let appVersion: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }()

    /// How many modules and translations the library holds, for the sync
    /// section. It fetches every row of both, so it runs off the main actor.
    static func libraryModuleCount(database: ModuleDatabase = .shared) async -> Int {
        await Task.detached(priority: .userInitiated) {
            let modules = (try? database.registry.getAllModules(
                omittingUnloadedNotes: true, omittingUnloadedWriting: true
            ).count) ?? 0
            let translations = (try? TranslationDatabase.shared.getAllTranslations().count) ?? 0
            return modules + translations
        }.value
    }

    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Binding var userSettings: UserSettings
    @AppStorage(LibraryExceptions.key) private var savedExceptions = Data()
    @State private var notices = LibraryExceptions()
    @State private var settingsRevision = 0
    @State private var settingsReady = false
    private let settingsChanged = NotificationCenter.default.publisher(for: .userDatabaseDidChange)
    @Binding var planViewRefreshID: UUID
    @State private var editingRate = false
    @State var notificationTime: Date = Date.now
    @State var showingNotificationAlert = false
    @State var showingDatabaseResetAlert = false
    @State var iCloudAvailable: Bool = false
    @State var moduleSyncInProgress: Bool = false
    @State private var moduleCount: Int?
    @State private var countRevision = 0
    @State private var manualSyncError: String? = nil
    @State private var showingManualSyncError: Bool = false
    @State private var window = WindowControlsInsets()
    private var syncBackend: SyncBackend { syncCoordinator.settings.backend }
    private var provider: Provider { Provider(syncCoordinator.settings) }
    @State private var webdavURL: String = ""
    @State private var webdavUsername: String = ""
    @State private var webdavPassword: String = ""
    @State private var showingMigrationDialog: Bool = false
    @State private var pendingBackendChange: SyncBackend? = nil
    @State private var isMigrating: Bool = false
    @State private var showingWebDAVSetup: Bool = false
    @State private var showingWebDAVConfig: Bool = false
    @State private var loadedProvider: Provider?
    @State private var showingWipeConfirmation: Bool = false
    @State private var wipeKeeps = WipeLeftovers.Kept()
    /// What the WebDAV setup sheet chose, acted on once the sheet is gone:
    /// the server it tested, and whether to keep this device's library.
    @State private var webDAVSetupChoice: (server: WebDAVServer, migrates: Bool)? = nil
    /// The backend being switched to, and whether the switch wipes this
    /// device's library, for the progress sheet.
    @State private var switchTarget: SyncBackend = .none
    @State private var switchWipesLocal: Bool = false
    /// How the switch ended, nil until it has.
    @State private var switchEnding: SwitchEnding? = nil
    @ObservedObject private var syncCoordinator = SyncCoordinator.shared
    @ObservedObject private var moduleSyncManager = ModuleSyncManager.shared
    @ObservedObject private var aiFeatures = AIFeatures.shared
    @State private var showingNoteConflicts: Bool = false
    @State private var showingDevotionalConflicts: Bool = false

    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @AppStorage("notesPanelOrientation") private var notesPanelOrientation: String = "bottom"
    @AppStorage("readerSimplifiedText") private var readerSimplifiedText: Bool = false
    let apps: BibleAppScan

    init(
        apps: BibleAppScan,
        userSettings: Binding<UserSettings>,
        planViewRefreshId: Binding<UUID>
    ) {
        self.apps = apps
        _userSettings = userSettings
        _planViewRefreshID = planViewRefreshId
    }

    @ViewBuilder
    private var readAloudSection: some View {
        ReadAloudSettingsSection(translationId: userSettings.readerTranslation)
            .id(userSettings.readerTranslation)
    }

    func scheduleRecurringNotification(at date: Date) {
        let calendar = Calendar.current
        let content = UNMutableNotificationContent()
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)

        content.title = "Bible Reading Reminder"
        content.body = "It's time for your daily Bible reading"

        var dateComponents = DateComponents()
        dateComponents.hour = hour
        dateComponents.minute = minute

        let trigger = UNCalendarNotificationTrigger(dateMatching: dateComponents, repeats: true)

        let request = UNNotificationRequest(identifier: "recurringNotification", content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request)
    }

    func unscheduleRecurringNotification() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    private func handleNotificationToggle(oldValue: Bool, newValue: Bool) {
        if !oldValue && newValue {
            if userSettings.planIds.isEmpty {
                showingNotificationAlert = true
                userSettings.planNotification = false
                try? UserDatabase.shared.updateSettings { $0.planNotification = false }
                return
            }
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                if settings.authorizationStatus == .authorized {
                    DispatchQueue.main.async {
                        scheduleRecurringNotification(at: userSettings.planNotificationDate)
                    }
                } else {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
                        if granted {
                            DispatchQueue.main.async {
                                scheduleRecurringNotification(at: userSettings.planNotificationDate)
                            }
                        } else if let error = error {
                            print(error.localizedDescription)
                            DispatchQueue.main.async {
                                userSettings.planNotification = false
                                try? UserDatabase.shared.updateSettings { $0.planNotification = false }
                            }
                        }
                    }
                }
            }
        } else if !newValue {
            unscheduleRecurringNotification()
        }
    }

    var body: some View {
        settingsForm
        .toolbar(.hidden, for: .navigationBar)
        .task(id: savedExceptions) {
            let data = savedExceptions
            let value = await Task.detached { try? JSONDecoder().decode(LibraryExceptions.self, from: data) }.value
            guard !Task.isCancelled, data == savedExceptions else { return }
            notices = value ?? LibraryExceptions()
        }
        .task(id: settingsRevision) { [settingsRevision] in
            var settings = await Task.detached(priority: .userInitiated) {
                UserDatabase.shared.getSettings()
            }.value
            guard !Task.isCancelled, settingsRevision == self.settingsRevision else { return }
            if editingRate { settings.planWpm = userSettings.planWpm }
            userSettings = settings
            settingsReady = true
        }
        .task(id: showingWebDAVConfig || showingWebDAVSetup ? nil : provider) { [provider] in
            // Leave the fields alone while either sheet owns the draft.
            guard !showingWebDAVConfig, !showingWebDAVSetup else { return }
            loadedProvider = nil
            await syncCoordinator.prepareForSettings()
            guard !Task.isCancelled, provider == self.provider else { return }
            let password = await Task.detached {
                WebDAVKeychain().read()?.password(forSavedAddress: provider.url)
            }.value
            guard !Task.isCancelled, provider == self.provider else { return }
            webdavURL = provider.url
            webdavUsername = provider.username
            webdavPassword = password ?? ""
            loadedProvider = provider

            let available = await syncCoordinator.isAvailable
            guard !Task.isCancelled, provider == self.provider else { return }
            iCloudAvailable = available
        }
        .task(id: countRevision) { [countRevision] in
            let count = await Self.libraryModuleCount()
            guard !Task.isCancelled, countRevision == self.countRevision else { return }
            moduleCount = count
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { _ in countRevision &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in countRevision &+= 1 }
        .onReceive(settingsChanged) { _ in settingsRevision &+= 1 }
    }

    private var settingsForm: some View {
        Group {
            Form {
                SettingsPageTitle("Settings")
                    .padding(.leading, window.leading)
                    .padding(.trailing, window.trailing)
                    .background(WindowControlsInsetReader(insets: $window))
                Section {
                    SettingsIdentityCard(
                        moduleCount: moduleCount,
                        syncSummary: syncBackend == .none ? "On this \(UIDevice.current.kindName)" : "Syncs with \(syncBackend.displayName)"
                    )
                }

                // MARK: - Tool Settings
                Section {
                    NavigationLink(value: AppNavigator.Screen.settingsPage(.modules)) {
                        SettingsRowLabel(
                            title: "Module Manager",
                            subtitle: "Install, import and remove modules",
                            systemImage: "shippingbox.fill",
                            color: .accentColor
                        )
                    }
                    // Stable identifier for UI automation.
                    .accessibilityIdentifier("Manager")

                    NavigationLink(value: AppNavigator.Screen.settingsPage(.translations)) {
                        SettingsRowLabel(
                            title: "Translations & Lexicons",
                            subtitle: "Default translation, word hints, lexicon order",
                            systemImage: "character.book.closed.fill",
                            color: .indigo
                        )
                    }
                } header: {
                    Text("Modules").lampSectionHeader()
                }

                // The title, identity and module links can draw immediately.
                // Append the editable sections once their values are in hand.
                if settingsReady {
                    preferenceSections
                }
            }
            // Even room between groups, so a footer never sits against the
            // next group's header.
            .listSectionSpacing(20)
            .contentMargins(.top, 0, for: .scrollContent)
            .navigationBarTitleDisplayMode(.inline)
            // Migration confirmation dialog
            .alert("Migrate Data?", isPresented: $showingMigrationDialog) {
                Button("Migrate") {
                    Task {
                        await performSwitch(migrateData: true)
                    }
                }
                Button("Switch Only", role: .destructive) {
                    // Show secondary confirmation about data wipe
                    // Dismiss migration dialog first to prevent it from re-appearing
                    showingMigrationDialog = false
                    showingWipeConfirmation = true
                }
                Button("Cancel", role: .cancel) {
                    pendingBackendChange = nil
                }
            } message: {
                if let newBackend = pendingBackendChange {
                    Text(newBackend.usesRemoteStorage
                         ? "Switching from \(syncBackend.displayName) to \(newBackend.displayName).\n\n'Migrate' keeps this device's library and syncs it there, merged with any library already there.\n'Switch Only' starts fresh (wipes local data)."
                         : "Switching from \(syncBackend.displayName) to \(newBackend.displayName).\n\n'Migrate' keeps your library on this device.\n'Switch Only' starts fresh (wipes local data).")
                } else {
                    Text("Would you like to migrate your data to the new storage?")
                }
            }
            // Wipe confirmation dialog (secondary confirmation for Switch Only)
            .alert("Wipe Local Data?", isPresented: $showingWipeConfirmation) {
                Button("Wipe & Switch", role: .destructive) {
                    Task {
                        await performSwitch(migrateData: false)
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingBackendChange = nil
                }
            } message: {
                Text(WipeLeftovers.warning(leaving: syncBackend, keeping: wipeKeeps))
            }
            // Migration progress sheet
            .lampSheet(isPresented: $isMigrating) {
                MigrationProgressView(
                    progress: nil,
                    result: switchEnding?.result,
                    destination: switchTarget,
                    ending: switchEnding?.how,
                    move: switchEnding?.move,
                    wipedLocal: switchWipesLocal,
                    copiesLeft: switchEnding?.copiesLeft == true,
                    wipeUnfinished: switchEnding?.wipeUnfinished == true,
                    waiting: syncCoordinator.isWaitingForPass,
                    onStopWaiting: syncCoordinator.stopWaitingForPass,
                    onDismiss: {
                        isMigrating = false
                        switchEnding = nil
                    }
                )
                .interactiveDismissDisabled(switchEnding == nil)
            }
            // WebDAV setup sheet
            .lampSheet(isPresented: $showingWebDAVSetup, onDismiss: {
                // The switch starts once the sheet is gone, so its progress
                // sheet can show. Swiped away with no choice is a cancel.
                if let choice = webDAVSetupChoice {
                    webDAVSetupChoice = nil
                    Task { await performSwitch(migrateData: choice.migrates, server: choice.server) }
                } else {
                    pendingBackendChange = nil
                }
            }) {
                WebDAVSetupSheet(
                    sourceBackend: syncBackend,
                    wipeKeeps: wipeKeeps,
                    draft: WebDAVDraft(savedServer),
                    onCancel: {
                        showingWebDAVSetup = false
                        pendingBackendChange = nil
                    },
                    onSwitchOnly: { server in
                        // Wipe confirmed in the sheet.
                        webDAVSetupChoice = (server, false)
                        showingWebDAVSetup = false
                    },
                    onMigrate: { server in
                        webDAVSetupChoice = (server, true)
                        showingWebDAVSetup = false
                    }
                )
            }
            // WebDAV configuration sheet (for editing existing config)
            .lampSheet(isPresented: $showingWebDAVConfig) {
                WebDAVConfigSheet(
                    server: savedServer,
                    onDone: { success in
                        showingWebDAVConfig = false
                        if success {
                            Task {
                                iCloudAvailable = await SyncCoordinator.shared.isAvailable
                            }
                        }
                    }
                )
            }
            .lampSheet(isPresented: $showingNoteConflicts) {
                NoteConflictView()
            }
            .lampSheet(isPresented: $showingDevotionalConflicts) {
                DevotionalConflictView()
            }
        }
    }

    @ViewBuilder private var preferenceSections: some View {
        let generator = UINotificationFeedbackGenerator()
        Group {
            Group {
                // MARK: - Sync Settings
                Section {
                    Picker(selection: Binding(get: { syncBackend }, set: requestSwitch)) {
                        ForEach(SyncBackend.allCases, id: \.self) { backend in
                            Text(backend.displayName).tag(backend)
                        }
                    } label: {
                        Label {
                            Text("Sync Method")
                        } icon: {
                            LampIconTile(systemName: "arrow.triangle.2.circlepath", color: .blue)
                        }
                    }
                    // One switch at a time: a second pick while the first
                    // still syncs would skip its setup and show a provider
                    // that isn't in use.
                    .disabled(!provider.canSwitch(loaded: loadedProvider, pending: pendingBackendChange))

                    if let notice = syncCoordinator.wipeNotice {
                        Label(notice, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    // Backend-specific status
                    switch syncBackend {
                    case .icloudDrive:
                        HStack {
                            Text("Status")
                            Spacer()
                            if iCloudAvailable {
                                Text("Connected").foregroundStyle(.secondary)
                                Image(systemName: "checkmark.icloud.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Text("Not Available").foregroundStyle(.secondary)
                                Image(systemName: "xmark.icloud")
                                    .foregroundStyle(.red)
                            }
                        }

                    case .webdav:
                        HStack {
                            Text("Status")
                            Spacer()
                            if webdavURL.isEmpty {
                                Text("Not Configured").foregroundStyle(.secondary)
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                            } else if iCloudAvailable {
                                Text("Connected").foregroundStyle(.secondary)
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Text("Not Connected").foregroundStyle(.secondary)
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.red)
                            }
                        }

                    case .none:
                        HStack {
                            Label {
                                Text("Status")
                            } icon: {
                                LampIconTile(systemName: UIDevice.current.kindSymbol, color: .gray)
                            }
                            Spacer()
                            // The state, not the method again: the row above
                            // already says Local Only.
                            Text("Not Syncing")
                                .foregroundStyle(LampTheme.caption)
                        }
                        .accessibilityElement(children: .combine)
                    }

                    if let notice = moduleSyncManager.rescueNotice {
                        RescueNoticeBanner(notice: notice, manager: moduleSyncManager)
                    }

                    // Sync status (for all backends except none)
                    if syncBackend != .none {
                        HStack {
                            Text("Modules")
                            Spacer()
                            if moduleSyncInProgress {
                                Text("Syncing...").foregroundStyle(.secondary)
                                ProgressView()
                                    .scaleEffect(0.8)
                            } else if let count = moduleCount {
                                Text("\(count) module\(count == 1 ? "" : "s")").foregroundStyle(.secondary)
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Text("Not synced").foregroundStyle(.secondary)
                            }
                        }

                        // WebDAV server settings
                        if syncBackend == .webdav {
                            Button {
                                showingWebDAVConfig = true
                            } label: {
                                HStack {
                                    Text("Server Settings")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if !webdavURL.isEmpty {
                                        Text(webdavURL)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(loadedProvider != provider)
                        }

                        // Manual sync button
                        Button {
                            Task {
                                moduleSyncInProgress = true
                                do {
                                    try await syncCoordinator.syncNow()
                                    // A sync that went through means the server answers.
                                    iCloudAvailable = await syncCoordinator.isAvailable
                                    countRevision &+= 1
                                } catch is CancellationError {
                                    // Ended by a change of server.
                                } catch {
                                    manualSyncError = error.localizedDescription
                                    showingManualSyncError = true
                                }
                                moduleSyncInProgress = false
                            }
                        } label: {
                            HStack {
                                Text("Sync Now")
                                Spacer()
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                        }
                        .disabled(moduleSyncInProgress)
                        .alert("Sync failed", isPresented: $showingManualSyncError) {
                            Button("OK", role: .cancel) { manualSyncError = nil }
                        } message: {
                            Text(manualSyncError ?? "Sync could not be completed.")
                        }

                        if let pause = syncCoordinator.copyPause ?? syncCoordinator.conversionPause {
                            Label(pause, systemImage: "arrow.triangle.2.circlepath")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        if syncCoordinator.libraryAwaitingMove {
                            Label(
                                Self.awaitingMacNotice,
                                systemImage: "arrow.triangle.2.circlepath"
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }

                        if syncCoordinator.libraryMovable {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(
                                    Self.phoneLibraryNotice,
                                    systemImage: "arrow.triangle.2.circlepath"
                                )
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                Button("Move Library") {
                                    Task {
                                        do {
                                            try await syncCoordinator.movePhoneLibraryToNewSync()
                                        } catch {
                                            manualSyncError = error.localizedDescription
                                            showingManualSyncError = true
                                        }
                                    }
                                }
                                .disabled(moduleSyncInProgress)
                            }
                        }

                        if !moduleSyncManager.pendingConflicts.isEmpty {
                            conflictRow(
                                count: moduleSyncManager.pendingConflicts.count,
                                kind: "note"
                            ) { showingNoteConflicts = true }
                        }

                        if !moduleSyncManager.pendingDevotionalConflicts.isEmpty {
                            conflictRow(
                                count: moduleSyncManager.pendingDevotionalConflicts.count,
                                kind: "devotional"
                            ) { showingDevotionalConflicts = true }
                        }

                        if syncCoordinator.olderDeviceSyncing {
                            Label(
                                "A device with an older Lamp Bible is still syncing here. Update it to 1.2.0 or later: until then it can't see changes made with the new sync, and they can't see its changes.",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.footnote)
                            .foregroundStyle(.orange)
                        }

                        UnsuppliedPicturesNotice(paths: syncCoordinator.unsuppliedAttachments)
                        HeldWritingsNotice(held: syncCoordinator.heldWritings)
                    }
                } header: {
                    Text("Sync").lampSectionHeader()
                } footer: {
                    Group {
                    switch syncBackend {
                    case .icloudDrive:
                        if iCloudAvailable {
                            Text("Modules sync via iCloud Drive.")
                        } else {
                            Text("iCloud Drive is not available. Check Settings → Apple Account → iCloud → Saved to iCloud.")
                        }
                    case .webdav:
                        Text("Sync to your own server (Synology, Nextcloud, ownCloud, etc.). Files stored in specified WebDAV path directory.")
                    case .none:
                            Text("Your library stays on this device and isn't synced.")
                    }
                    }
                    .foregroundStyle(LampTheme.caption)
                }

                NotMovedSection(notices: notices.forDisplay(
                    source: LibraryConversionPreflight.librarySource(for: syncCoordinator.settings)
                ))

                // Kept while it's on without sync, so videos downloaded
                // before can still be let go.
                if syncBackend != .none || UserDefaults.standard.bool(forKey: PresentationDeckStorage.downloadsLargeFilesKey) {
                    SlideDeckDownloadSettingsSection()
                }

                // Notes panel (iPad only)
                if horizontalSizeClass != .compact {
                    Section {
                        Picker("Panel Position", selection: $notesPanelOrientation) {
                            Text("Bottom").tag("bottom")
                            Text("Right").tag("right")
                        }
                    } header: {
                        Text("Notes Panel").lampSectionHeader()
                    }
                }

            }
            Group {
                // MARK: - Reading Plan Settings
                Section {
                    Toggle(isOn: Binding(
                        get: { userSettings.planInAppBible },
                        set: { newValue in
                            userSettings.planInAppBible = newValue
                            try? UserDatabase.shared.updateSettings { $0.planInAppBible = newValue }
                        }
                    )) {
                        Label {
                            Text("In-app Bible")
                        } icon: {
                            LampIconTile(systemName: "book.fill", color: .accentColor)
                        }
                    }.tint(.accentColor)

                    // One reader, the usual case, shows nothing of it: the
                    // split is only for reading aloud in turns.
                    Stepper(value: Binding(
                        get: { userSettings.planReaderCount },
                        set: { newValue in
                            userSettings.planReaderCount = newValue
                            try? UserDatabase.shared.updateSettings { $0.planReaderCount = newValue }
                        }
                    ), in: 1...20) {
                        Label {
                            HStack {
                                Text("Readers")
                                Spacer()
                                Text("\(userSettings.planReaderCount)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        } icon: {
                            LampIconTile(systemName: "person.2.fill", color: .teal)
                        }
                    }
                } header: {
                    Text("Reading Plans").lampSectionHeader()
                } footer: {
                    Group {
                    Text("Tapping a reading opens it in Lamp Bible’s reader, and Start Reading goes through the day’s readings in order. With more than one reader, each reading shows how many verses each reads in turn.")
                    }
                    .foregroundStyle(LampTheme.caption)
                }

                Section {
                    // Apps that can be chosen get rows; those not installed are
                    // named once, in a line, rather than as rows that do nothing.
                    let choosable = externalBibleApps.filter { $0.application == nil || apps.displayed?.contains($0) == true }
                    let uninstalled = apps.uninstalled
                    ForEach(choosable) { app in
                        let chosen = userSettings.planExternalBible == app.name
                            || (userSettings.planExternalBible == nil && app.name == "None")
                        Button {
                            userSettings.planExternalBible = app.name
                            try? UserDatabase.shared.updateSettings { $0.planExternalBible = app.name }
                            generator.notificationOccurred(.success)
                        } label: {
                            HStack {
                                Text(app.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if chosen {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                    if !uninstalled.isEmpty {
                        Label {
                            Text("Also works with \(ListFormatter.localizedString(byJoining: uninstalled.map(\.name))), once installed on this \(UIDevice.current.kindName).")
                                .font(.footnote)
                                .foregroundStyle(LampTheme.caption)
                        } icon: {
                            Image(systemName: "arrow.down.app")
                                .foregroundStyle(LampTheme.caption)
                        }
                    }
                } header: {
                    Text("Open Readings In").lampSectionHeader()
                } footer: {
                    Group {
                    Text("Each reading gets a button that opens it in the chosen app. With the in-app Bible off, tapping a reading opens it there instead.")
                    }
                    .foregroundStyle(LampTheme.caption)
                }

                Section {
                    HStack {
                        Label {
                            Text("Reading Rate")
                        } icon: {
                            LampIconTile(systemName: "gauge.with.dots.needle.67percent", color: .orange)
                        }
                        Spacer()
                        Text("\(Int(userSettings.planWpm)) words a minute")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                    Slider(value: $userSettings.planWpm, in: 70...400, step: 1) {
                        Text("Reading Rate")
                    } minimumValueLabel: {
                        Image(systemName: "tortoise.fill").foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Image(systemName: "hare.fill").foregroundStyle(.secondary)
                    } onEditingChanged: { editing in
                        editingRate = editing
                        if !editing {
                            try? UserDatabase.shared.updateSettings { $0.planWpm = userSettings.planWpm }
                            planViewRefreshID = UUID()
                        }
                    }
                    // The chips beside their label where they fit, else on a
                    // line under it; never a chip broken over two lines.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            wpmPresetsLabel
                            Spacer()
                            wpmPresets(generator: generator)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            wpmPresetsLabel
                            HStack(spacing: 10) {
                                wpmPresets(generator: generator)
                            }
                        }
                    }
                } header: {
                    Text("Reading Rate").lampSectionHeader()
                } footer: {
                    Group {
                    Text("Sets both the reading time estimates for plan readings and the pace Read Aloud speaks at.")
                    }
                    .foregroundStyle(LampTheme.caption)
                }

                readAloudSection

                Section {
                    Toggle(isOn: Binding(
                        get: { userSettings.planNotification },
                        set: { newValue in
                            let oldValue = userSettings.planNotification
                            userSettings.planNotification = newValue
                            try? UserDatabase.shared.updateSettings { $0.planNotification = newValue }
                            handleNotificationToggle(oldValue: oldValue, newValue: newValue)
                        }
                    )) {
                        Label {
                            Text("Remind Me Daily")
                        } icon: {
                            LampIconTile(systemName: "bell.fill", color: .red)
                        }
                    }.tint(.accentColor)
                    DatePicker("Reminder time", selection: Binding(
                        get: { userSettings.planNotificationDate },
                        set: { newValue in
                            userSettings.planNotificationDate = newValue
                            try? UserDatabase.shared.updateSettings { $0.planNotificationDate = newValue }
                            unscheduleRecurringNotification()
                            scheduleRecurringNotification(at: newValue)
                        }
                    ), displayedComponents: .hourAndMinute)
                        .disabled(!userSettings.planNotification)
                } header: {
                    Text("Daily Plan Reminder").lampSectionHeader()
                }
                .alert("No reading plans", isPresented: $showingNotificationAlert) {
                    Button("Go to plans") { navigator?.open(.plans) }
                    Button("Close") {
                        showingNotificationAlert = false
                    }
                } message: {
                    Text("A reading plan must be selected before notifications can be enabled.")
                }
                .textCase(nil)

                // Off until someone turns it on, and one choice for every
                // device. Worded as on the Mac, but for what the phone has:
                // the Mac's chats to follow, and no drafts to keep.
                Section {
                    Toggle(isOn: Binding(
                        get: { aiFeatures.isEnabled },
                        set: { aiFeatures.choose($0) }
                    )) {
                        Label {
                            Text("Show AI Features")
                        } icon: {
                            LampIconTile(systemName: "sparkles", color: .indigo)
                        }
                    }.tint(.accentColor)
                } header: {
                    Text("AI Features").lampSectionHeader()
                } footer: {
                    Text("Make reading plans from a description, and continue your Mac's reader chats from the reader's Chat panel. Off hides them all, including the system's writing tools in Lamp's text.")
                        .foregroundStyle(LampTheme.caption)
                }
                .textCase(nil)

                // The Mac's switch, in its words: one choice for every device.
                if aiFeatures.isEnabled {
                    Section {
                        Toggle(isOn: Binding(
                            get: { aiFeatures.reviewMarksChosen },
                            set: { aiFeatures.chooseReviewMarks($0) }
                        )) {
                            Label {
                                Text("Mark the assistant’s changes for review")
                            } icon: {
                                LampIconTile(systemName: "checkmark.circle", color: .indigo)
                            }
                        }.tint(.accentColor)
                    } header: {
                        Text("Writing").lampSectionHeader()
                    } footer: {
                        Text("Every passage the writing assistant changes stays marked until you read it and clear it, by paragraph or selection. A later change marks it again. Kept the same on all your devices.")
                            .foregroundStyle(LampTheme.caption)
                    }
                    .textCase(nil)

                    AgentTurnNotificationSettingsSection()
                }

                Section {
                    aboutLink("Privacy", url: "https://lampbible.com/privacy/apps", systemImage: "hand.raised.fill", color: .blue)
                    aboutLink("Content Licences", url: "https://lampbible.com/content-licences", systemImage: "doc.text.fill", color: .gray)
                    aboutLink("Software Licences", url: "https://lampbible.com/software-licences", systemImage: "chevron.left.forwardslash.chevron.right", color: .gray)
                } header: {
                    Text("About").lampSectionHeader()
                } footer: {
                    Group {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Privacy disclosures and licence notices for bundled content and software.")
                        // Which build this is decides which sync it speaks, so
                        // the Mac's migration can ask for it by number.
                        Text("Version \(Self.appVersion)")
                    }
                    }
                    .foregroundStyle(LampTheme.caption)
                }

#if DEBUG
                Section {
                    Toggle(isOn: $readerSimplifiedText) {
                        Text("Simplified Reader Text")
                    }
                    .tint(.accentColor)

                    Button(role: .destructive) {
                        showingDatabaseResetAlert = true
                    } label: {
                        Text("Reset Module Database")
                    }
                } header: {
                    Text("Debug").lampSectionHeader()
                } footer: {
                    Group {
                    Text("Temporarily renders the reader text with minimal formatting and no interactions to help diagnose scroll performance. Restart the app after changing.")
                    }
                    .foregroundStyle(LampTheme.caption)
                }
                .alert("Reset Database?", isPresented: $showingDatabaseResetAlert) {
                    Button("Cancel", role: .cancel) { }
                    Button("Reset", role: .destructive) {
                        Task {
                            do {
                                try await LibrarySyncPass.withPassGate(.shared, schedule: {
                                    Task { await ModuleSyncManager.shared.scheduleLibraryPass() }
                                }) {
                                    try await ModuleDatabase.shared.debugReset(.shared)
                                }
                                generator.notificationOccurred(.success)
                            } catch {
                                print("Failed to reset database: \(error)")
                                generator.notificationOccurred(.error)
                            }
                        }
                    }
                } message: {
                    Text("This will delete all writing and user-created content. This cannot be undone.")
                }
#endif
            }
        }
    }

    /// A reading-rate preset: filled when it is the rate set now.
    private var wpmPresetsLabel: some View {
        Text("Adult average")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    @ViewBuilder
    private func wpmPresets(generator: UINotificationFeedbackGenerator) -> some View {
        wpmPreset("Aloud", wpm: 183, generator: generator)
        wpmPreset("Silent", wpm: 238, generator: generator)
    }

    private func wpmPreset(_ title: String, wpm: Double, generator: UINotificationFeedbackGenerator) -> some View {
        let isCurrent = Int(userSettings.planWpm) == Int(wpm)
        return Button {
            userSettings.planWpm = wpm
            try? UserDatabase.shared.updateSettings { $0.planWpm = wpm }
            planViewRefreshID = UUID()
            generator.notificationOccurred(.success)
        } label: {
            Text("\(title) · \(Int(wpm))")
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .tint(isCurrent ? .accentColor : .secondary)
        .fixedSize()
        .accessibilityLabel("\(title), \(Int(wpm)) words a minute")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    static let awaitingMacNotice = "This library is still in the earlier format. On your Mac, open Lamp Bible's Settings, choose Sync and press Move Library. This device syncs once it has moved."
    static let phoneLibraryNotice = "This library is still in the earlier format, and only this device has kept it. " + moveFirst
    /// The same once this device's library is wiped, when it has kept nothing.
    static let phoneLibraryThereNotice = "The library there is still in the earlier format. " + moveFirst
    private static let moveFirst = "Nothing syncs until it moves to the new sync. Update Lamp Bible to 1.2.0 or later on your other devices first: older versions won't see changes made after the move."

    private func aboutLink(_ title: String, url: String, systemImage: String, color: Color) -> some View {
        Link(destination: URL(string: url)!) {
            HStack {
                Label {
                    Text(title).foregroundStyle(.primary)
                } icon: {
                    LampIconTile(systemName: systemImage, color: color)
                }
                Spacer()
                Image(systemName: "arrow.up.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Changes made here and on another device that the person has to choose
    /// between. Their module can't upload until they do, so the sync
    /// settings say so too.
    private func conflictRow(count: Int, kind: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("\(count) \(kind)\(count == 1 ? "" : "s") changed on two devices")
                    .foregroundStyle(.primary)
                Spacer()
                Text("Resolve")
                    .foregroundStyle(Color.accentColor)
            }
        }
        .accessibilityHint("Those \(kind)s sync once you choose which version to keep")
    }

    private var savedServer: WebDAVServer {
        WebDAVServer(url: webdavURL, username: webdavUsername, password: webdavPassword)
    }

    private func requestSwitch(_ backend: SyncBackend) {
        guard provider.canSwitch(loaded: loadedProvider, pending: pendingBackendChange),
              backend != syncBackend else { return }
        pendingBackendChange = backend
        Task {
            // Known before the wipe can be confirmed, which says so.
            wipeKeeps = await syncCoordinator.wipeKeeps()
            if backend == .webdav {
                showingWebDAVSetup = true
            } else {
                showingMigrationDialog = true
            }
        }
    }

    /// Switch to the pending backend, keeping or wiping this device's
    /// library, with the progress sheet up until the first sync there ends.
    private func performSwitch(migrateData: Bool, server: WebDAVServer? = nil) async {
        guard let newBackend = pendingBackendChange else { return }

        switchTarget = newBackend
        switchWipesLocal = !migrateData
        switchEnding = nil
        isMigrating = true
        switchEnding = await SyncCoordinator.shared.runSwitch(to: newBackend, server: server, migrateData: migrateData)
        // Called off while it waited.
        if switchEnding == nil { isMigrating = false }

        iCloudAvailable = await SyncCoordinator.shared.isAvailable
        countRevision &+= 1
        pendingBackendChange = nil
    }
}

// MARK: - Migration Progress View

struct MigrationProgressView: View {
    let progress: MigrationProgress?
    let result: MigrationResult?
    /// The provider being switched to.
    let destination: SyncBackend
    /// How the switch ended, where it didn't throw.
    var ending: BackendSwitch? = nil
    /// How far the move to the new sync had got by then, where one is due.
    var move: MoveProgress? = nil
    /// Whether this device's library was wiped for the one there.
    var wipedLocal: Bool = false
    /// Whether the wipe left older copies it meant to remove.
    var copiesLeft: Bool = false
    /// Whether sync is off until the wipe has finished, as the error says.
    var wipeUnfinished: Bool = false
    /// Whether the switch waits for a sync at the provider in use.
    var waiting: Bool = false
    var onStopWaiting: () -> Void = {}
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if wipeUnfinished, let result, !result.isFullySuccessful {
                    // No file failed, and the reason is what to do next.
                    message(wipeReason(result), button: doneButton)
                } else if result == nil, progress == nil, waiting {
                    message(VStack(spacing: 20) {
                        ProgressView()
                        Text(Self.waitingText).foregroundStyle(.secondary)
                    }, button: Button("Cancel", action: onStopWaiting).buttonStyle(.bordered))
                } else if let result {
                    message(outcomeOf(result), button: doneButton)
                } else {
                    progressShown
                }
            }
            .navigationTitle("Switching Sync")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    var outcome: String {
        shortfall?.joined(separator: "\n\n") ?? settled
    }

    /// Why the library here and the one there haven't synced, and what to do
    /// about it, or nil where they have.
    private var shortfall: [String]? {
        let nothingYet = wipedLocal
            ? "Nothing from the library there is on this device yet."
            : "This device’s library hasn’t synced there yet."
        switch ending {
        case .alreadyInUse:
            return ["Sync was already switched, in another window. This switch did nothing, and nothing was cleared."]
        // Settings offers nothing else to do until Lamp is opened again.
        case .firstPass where move == .needsRelaunch, .firstPassFailed where move == .needsRelaunch:
            return [nothingYet] + moving
        case .firstPass(.notMigrated): return [nothingYet, SettingsView.awaitingMacNotice]
        case .firstPass(.phoneLibrary):
            return [nothingYet, wipedLocal ? SettingsView.phoneLibraryThereNotice : SettingsView.phoneLibraryNotice,
                    "Then tap Move Library in Settings."]
        case .firstPass(.moving): return [nothingYet] + moving
        case .firstPass(.synced), .firstPassFailed, .localOnly, nil: return nil
        }
    }

    private var moving: [String] {
        let again = "Lamp tries again by itself, or tap Sync Now in Settings."
        guard let move, var notice = move.notice() else {
            return ["Lamp is still getting your library ready for the new sync.", again]
        }
        if !notice.hasSuffix(".") { notice += "." }
        // The others say for themselves what Lamp waits for.
        if case .resting(_, let pause, _, _, _) = move, pause.reason != "missingBundle" { return [notice, again] }
        return [notice]
    }

    private var settled: String {
        switch (destination.usesRemoteStorage, wipedLocal) {
        case (true, true): "This device now has the library from \(destination.displayName)."
        case (true, false): "This device's library is synced there, merged with any library already there."
        case (false, true): "This device starts fresh and no longer syncs."
        case (false, false): "Your library stays on this device and no longer syncs."
        }
    }

    private var copiesNote: String? {
        copiesLeft ? "Some older copies couldn’t be removed. They’re in Files, under Lamp, until you delete them." : nil
    }

    /// What an unfinished wipe says: why it stopped, and what it left.
    func unfinishedLines(_ result: MigrationResult) -> [String] {
        [result.failedFiles.first?.error, copiesNote].compactMap { $0 }
    }

    /// What is said above the errors of a switch that failed, or nil where
    /// `outcome` says it all.
    func failure(_ result: MigrationResult) -> (title: String, reason: String)? {
        guard !result.isFullySuccessful else { return nil }
        guard case .firstPassFailed = ending else {
            return ("Switch Didn't Finish", "Sync still uses the provider it did before.")
        }
        guard move != .needsRelaunch else { return nil }
        return ("Switched to \(destination.displayName)",
                "The first sync there didn't finish. It runs again with the next sync, or tap Sync Now in Settings.")
    }

    @ViewBuilder private func outcomeOf(_ result: MigrationResult) -> some View {
        let failure = failure(result)
        VStack(spacing: 20) {
            if failure == nil {
                Image(systemName: shortfall == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(shortfall == nil ? .green : .orange)
                Text(ending == .alreadyInUse ? "Nothing Changed" : "Switched to \(destination.displayName)")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text(outcome)
                    .foregroundStyle(.secondary)
                if let copiesNote { Text(copiesNote).foregroundStyle(.secondary) }
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(.orange)
                if let failure {
                    Text(failure.title)
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text(failure.reason)
                        .foregroundStyle(.secondary)
                }
                if ending != nil, let copiesNote { Text(copiesNote).foregroundStyle(.secondary) }

                if !result.failedFiles.isEmpty {
                    List {
                        Section(result.failedFiles.count == 1 ? "Error" : "Failed Files") {
                            ForEach(result.failedFiles, id: \.fileName) { failure in
                                VStack(alignment: .leading) {
                                    Text("\(failure.type.rawValue)/\(failure.fileName)")
                                        .font(.footnote)
                                    Text(failure.error)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(height: 200)
                }
            }
        }
    }

    private var progressShown: some View {
        VStack(spacing: 20) {
            if let progress = progress {
                // Show progress
                ProgressView(value: progress.progress) {
                    Text("Migrating...")
                        .font(.headline)
                } currentValueLabel: {
                    VStack {
                        Text("\(progress.filesCompleted) of \(progress.totalFiles) files")
                        if !progress.currentFile.isEmpty {
                            Text(progress.currentFile)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .progressViewStyle(.linear)
                .padding(.horizontal, 40)

            } else {
                // Initial state
                ProgressView()
                Text("Syncing with \(destination.displayName)…")
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.top, 60)
    }

    /// A sync can take minutes, so this says what the wait is for.
    static let waitingText = "Waiting for the sync that’s running to finish, which can take a few minutes. Nothing changes until then."

    private var doneButton: some View {
        Button("Done") {
            onDismiss()
        }
        .buttonStyle(.borderedProminent)
    }

    /// All of the text shows, scrolled only if it has to be, with the button
    /// kept clear of it.
    private func message(_ content: some View, button: some View) -> some View {
        let text = content
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal)
            .padding(.top, 60)
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 20) {
                text
                button.padding(.top)
            }
            ScrollView {
                text.padding(.bottom)
            }
            .scrollIndicatorsFlash(onAppear: true)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                button
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                    .overlay(alignment: .top) { Divider() }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func wipeReason(_ result: MigrationResult) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 60))
                .foregroundStyle(.orange)
            Text("Switch Didn't Finish")
                .font(.title2)
                .fontWeight(.semibold)
            ForEach(unfinishedLines(result), id: \.self) { Text($0).foregroundStyle(.secondary) }
        }
    }
}

// MARK: - WebDAV Draft

/// A WebDAV server as it is typed, and what testing it found. That belongs to
/// the server that was tested, whatever has been typed since.
///
/// A password is for the server in the address as it was saved or typed: at
/// an address on another the field is empty, and filled in again if the
/// address goes back.
@MainActor @Observable
final class WebDAVDraft {
    private var url: String
    private var username: String
    /// By server (`LampSyncAccount.server(at:)`).
    private var passwords: [String: String] = [:]
    /// One typed while the address had no server, for the first it's used at.
    private var unplacedPassword: String?
    private(set) var isTesting = false
    private var tested: (server: WebDAVServer, problem: String?)?

    init(_ server: WebDAVServer) {
        url = server.url
        username = server.username
        if !server.password.isEmpty { passwordWasTyped(server.password) }
    }

    /// The server as typed.
    var server: WebDAVServer {
        get { WebDAVServer(url: url, username: username, password: password) }
        set {
            // By its bytes, which are what is sent: "é" can be spelled two ways.
            let isTyped = !newValue.password.utf8.elementsEqual(password.utf8)
            url = newValue.url
            username = newValue.username
            if isTyped { passwordWasTyped(newValue.password) }
        }
    }

    private var password: String {
        unplacedPassword ?? LampSyncAccount.server(at: url).flatMap { passwords[$0] } ?? ""
    }

    private func passwordWasTyped(_ password: String) {
        if let there = LampSyncAccount.server(at: url) {
            passwords[there] = password
            unplacedPassword = nil
        } else {
            unplacedPassword = password.isEmpty ? nil : password
        }
    }

    /// Whether there is a password, but for another server than this one.
    var needsPassword: Bool {
        password.isEmpty && !username.isEmpty && passwords.values.contains { !$0.isEmpty }
    }

    /// Whether the server can be used as typed, asked just before it is. If
    /// not, says why.
    func isComplete() -> Bool {
        guard LampSyncAccount.server(at: url) != nil else {
            tested = (server, "Enter an address that starts with https:// or http://.")
            return false
        }
        guard needsPassword else {
            if unplacedPassword != nil { passwordWasTyped(password) }
            return true
        }
        tested = (server, "This address is on a different server, so Lamp hasn’t filled in your password. "
            + "Check the address, then enter the password for it.")
        return false
    }

    /// The server that answered.
    var connected: WebDAVServer? { tested.flatMap { $0.problem == nil ? $0.server : nil } }

    /// What is wrong with the server as typed now, where that is known.
    var problem: String? { isCurrent ? tested?.problem : nil }
    /// Whether the server as typed now answered.
    var isReached: Bool { isCurrent && tested?.problem == nil }
    private var isCurrent: Bool { tested.map { $0.server == server } ?? false }

    func test(
        saving save: (WebDAVServer) async throws -> Void = { _ in }, unreached: String,
        reaches: (WebDAVModuleStorage) async -> Bool = { await $0.isAvailable() }
    ) async {
        guard !isTesting, isComplete() else { return }
        let server = server
        isTesting = true
        tested = nil
        defer { isTesting = false }
        do {
            try await save(server)
            guard let storage = server.storage else {
                tested = (server, "Invalid URL format")
                return
            }
            tested = await reaches(storage) ? (server, nil) : (server, unreached)
        } catch {
            tested = (server, error.localizedDescription)
        }
    }

    func refused(_ server: WebDAVServer, _ error: Error) { tested = (server, error.localizedDescription) }
}

private struct WebDAVPasswordField: View {
    @Bindable var draft: WebDAVDraft

    var body: some View {
        SecureField(
            "Password", text: $draft.server.password,
            prompt: Text(draft.needsPassword ? "Needed for this server" : "Password")
        )
        .textContentType(.password)
    }
}

// MARK: - WebDAV Config Sheet (for editing existing configuration)

struct WebDAVConfigSheet: View {
    let onDone: (Bool) -> Void

    @ObservedObject private var syncCoordinator = SyncCoordinator.shared
    @State private var isSaving = false
    @State private var draft: WebDAVDraft
    private let saved: WebDAVServer

    init(server: WebDAVServer, onDone: @escaping (Bool) -> Void) {
        self.onDone = onDone
        saved = server
        _draft = State(initialValue: WebDAVDraft(server))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server URL", text: $draft.server.url)
                        .textContentType(.URL)
                        .autocapitalization(.none)
                        .keyboardType(.URL)

                    TextField("Username", text: $draft.server.username)
                        .textContentType(.username)
                        .autocapitalization(.none)

                    WebDAVPasswordField(draft: draft)
                } header: {
                    Text("Connection Details")
                } footer: {
                    Text(verbatim: "Enter your WebDAV server URL (e.g. https://yourname.synology.me:5006/homes/yourname/LampBible)")
                }

                Section {
                    Button {
                        Task {
                            await draft.test(unreached: "Could not connect to server")
                        }
                    } label: {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if draft.isTesting {
                                ProgressView()
                                    .scaleEffect(0.8)
                            } else if draft.isReached {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else if draft.problem != nil {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .disabled(draft.server.url.isEmpty || draft.isTesting)

                    if let error = draft.problem {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                }

                if syncCoordinator.isWaitingForPass {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(MigrationProgressView.waitingText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .navigationTitle("WebDAV Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // While Save waits, this ends the wait and keeps what's
                    // typed here.
                    Button("Cancel") {
                        if isSaving { syncCoordinator.stopWaitingForPass() } else { onDone(false) }
                    }
                    .disabled(isSaving && !syncCoordinator.isWaitingForPass)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            await saveSettings()
                        }
                    }
                    .disabled(draft.server.url.isEmpty || isSaving)
                }
            }
        }
        .staysForLinks(whileUnsaved: isSaving || draft.server != saved, isSaving: isSaving)
    }

    private func saveSettings() async {
        guard !isSaving, draft.isComplete() else { return }
        isSaving = true
        defer { isSaving = false }
        let server = draft.server
        do {
            // An empty password field removes the one saved.
            try await syncCoordinator.setWebDAVSettings(
                url: server.url,
                username: server.signInName,
                password: server.password
            )
            onDone(true)
        } catch is CancellationError {
            // Called off while it waited.
        } catch {
            draft.refused(server, error)
        }
    }
}

// MARK: - WebDAV Setup Sheet (for initial setup with migration options)

struct WebDAVSetupSheet: View {
    let sourceBackend: SyncBackend
    var wipeKeeps = WipeLeftovers.Kept()
    let onCancel: () -> Void
    /// Each is given the server that was tested, which is the one shown.
    let onSwitchOnly: (WebDAVServer) -> Void
    let onMigrate: (WebDAVServer) -> Void

    @State private var draft: WebDAVDraft
    /// The server as the sheet opened.
    @State private var saved: WebDAVServer
    @State private var showingWipeConfirmation: Bool = false

    init(
        sourceBackend: SyncBackend, wipeKeeps: WipeLeftovers.Kept = .init(), draft: WebDAVDraft,
        onCancel: @escaping () -> Void, onSwitchOnly: @escaping (WebDAVServer) -> Void,
        onMigrate: @escaping (WebDAVServer) -> Void
    ) {
        self.sourceBackend = sourceBackend
        self.wipeKeeps = wipeKeeps
        self.onCancel = onCancel
        self.onSwitchOnly = onSwitchOnly
        self.onMigrate = onMigrate
        _draft = State(initialValue: draft)
        _saved = State(initialValue: draft.server)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let server = draft.connected {
                    connectedSection(server)
                } else {
                    configureSection
                }
            }
            .navigationTitle("WebDAV Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                }
            }
        }
        .staysForLinks(whileUnsaved: draft.server != saved)
    }

    // MARK: - Configure Step

    private var configureSection: some View {
        Group {
            Section {
                TextField("Server URL", text: $draft.server.url)
                    .textContentType(.URL)
                    .autocapitalization(.none)
                    .keyboardType(.URL)

                TextField("Username", text: $draft.server.username)
                    .textContentType(.username)
                    .autocapitalization(.none)

                WebDAVPasswordField(draft: draft)
            } header: {
                Text("Connection Details")
            } footer: {
                Text(verbatim: "Enter your WebDAV server URL (e.g. https://yourname.synology.me:5006/homes/yourname/LampBible)")
            }
            // What answers is what the next step switches to.
            .disabled(draft.isTesting)

            Section {
                Button {
                    Task {
                        await testConnection()
                    }
                } label: {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if draft.isTesting {
                            ProgressView()
                                .scaleEffect(0.8)
                        }
                    }
                }
                .disabled(draft.server.url.isEmpty || draft.isTesting)

                if let error = draft.problem {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }

    // MARK: - Connected Step

    private func connectedSection(_ server: WebDAVServer) -> some View {
        Group {
            Section {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.title)
                    VStack(alignment: .leading) {
                        Text("Connected Successfully")
                            .font(.headline)
                        // All of it, since this is what the person confirms.
                        Text(server.url)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
            }

            Section {
                Button {
                    onMigrate(server)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Migrate & Switch")
                            Text("Keep this device's library and sync it to the server")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    showingWipeConfirmation = true
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Switch Only")
                            Text("Start fresh on WebDAV (wipes local data)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                Text("Choose an Option")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("'Migrate & Switch' merges this device's library with any library already on the server. Nothing on the server is removed.")
                    Text("Your files on \(sourceBackend.displayName) will not be removed.")
                }
            }
            .alert("Wipe Local Data?", isPresented: $showingWipeConfirmation) {
                Button("Wipe & Switch", role: .destructive) {
                    onSwitchOnly(server)
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text(WipeLeftovers.warning(leaving: sourceBackend, keeping: wipeKeeps))
            }
        }
    }

    // MARK: - Connection Test

    private func testConnection() async {
        await draft.test(
            saving: { try await SyncCoordinator.shared.keepForSetup($0) },
            unreached: "Could not connect to server. Check URL and credentials."
        )
    }
}

// MARK: - Read Aloud

/// Read-aloud preferences. Voice choice is stored per language, because the voice
/// that suits an English translation is no use for a Greek one — and when the
/// language has no installed voice at all, saying so here is the only way the user
/// finds out it's fixable.
private struct ReadAloudSettingsSection: View {
    let translationId: String

    @AppStorage("readAloudFollowsText") private var followsText: Bool = true
    @AppStorage(LampPronunciation.GreekReading.preferenceKey) private var greekReading = ""
    @State private var hasGreekVoice = false
    @State private var automaticVoice: AVSpeechSynthesisVoice?
    @State private var voiceRevision = 0
    @State private var loaded = false
    @State private var languageCode: String?
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var selectedVoiceId: String = ""
    @State private var isShowingBetterVoices = false

    private var languageName: String? {
        SpeechVoiceCatalog.languageName(for: languageCode)
    }

    var body: some View {
        Section {
            Toggle(isOn: $followsText) {
                Label {
                    Text("Follow Along")
                } icon: {
                    LampIconTile(systemName: "waveform", color: .purple)
                }
            }
            .tint(.accentColor)

            .task(id: voiceRevision) { await load() }
            .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)) { _ in
                voiceRevision &+= 1
            }

            if !loaded {
                ProgressView()
            } else if voices.isEmpty {
                Text(noVoiceText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // "Automatic" names the voice it stands for, so a reader can
                // tell what they'd be choosing over. A colon, as on the Mac,
                // since Apple's names carry brackets of their own: "Ava
                // (Premium)".
                Picker("Voice", selection: Binding(
                    get: { selectedVoiceId },
                    set: { chosen in
                        selectedVoiceId = chosen
                        SpeechVoiceCatalog.setPreferredVoiceIdentifier(chosen.isEmpty ? nil : chosen, for: languageCode)
                    }
                )) {
                    Text(automaticVoice.map { "Automatic: \($0.name)" } ?? "Automatic")
                        .tag("")
                    ForEach(voices, id: \.identifier) { voice in
                        Text(SpeechVoiceCatalog.displayName(for: voice))
                            .tag(voice.identifier)
                    }
                }
                if let voiceInUse, SpeechVoiceCatalog.isBasic(voiceInUse) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(voiceInUse.name) is a basic voice, so words can sound slow and choppy.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("How to get a better voice…") {
                            isShowingBetterVoices = true
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.borderless)
                    }
                    // On the note, not the section: a section's modifiers go
                    // to each of its rows.
                    .lampSheet(isPresented: $isShowingBetterVoices) {
                        BetterVoicesSheet()
                    }
                }
            }

            // How the speaker beside a Greek word says it. Shown as it will
            // be said: without a Greek voice, the classroom way, whatever was
            // chosen before.
            Picker("Greek Words", selection: Binding(
                get: { LampPronunciation.GreekReading.resolved(greekReading, hasGreekVoice: hasGreekVoice) },
                set: { greekReading = $0.rawValue }
            )) {
                ForEach(LampPronunciation.GreekReading.allCases, id: \.self) { reading in
                    Text(reading.title).tag(reading)
                }
            }
            .disabled(!hasGreekVoice)
            if loaded && !hasGreekVoice {
                Text("Modern Greek needs a Greek voice. Add one in \(SpeechVoiceCatalog.voicesSettingsPath).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Read Aloud").lampSectionHeader()
        } footer: {
            Group {
            if let languageName, !voices.isEmpty {
                Text("Follow Along highlights each verse as it's spoken and keeps it on screen. The voice applies to \(languageName) translations. Greek Words is how the speaker beside a Greek word says it.")
            } else {
                Text("Follow Along highlights each verse as it's spoken and keeps it on screen. Greek Words is how the speaker beside a Greek word says it.")
            }
            }
            .foregroundStyle(LampTheme.caption)
        }
    }

    /// The voice reading aloud now: the one chosen, else the automatic one.
    private var voiceInUse: AVSpeechSynthesisVoice? {
        voices.first { $0.identifier == selectedVoiceId } ?? automaticVoice
    }

    private var noVoiceText: String {
        let howToFix = "Add one in \(SpeechVoiceCatalog.voicesSettingsPath)."
        guard let languageName else {
            return "No speech voice is installed for this translation. \(howToFix)"
        }
        return "No \(languageName) voice is installed, so this translation can't be read aloud. \(howToFix)"
    }

    private func load() async {
        let revision = voiceRevision
        let (language, greek, available, automatic, chosen) = await Task.detached { [translationId] in
            let language = (try? TranslationDatabase.shared.getTranslation(id: translationId))?.language
            return (language, WordSpeaker.hasGreekVoice, SpeechVoiceCatalog.voices(for: language),
                    SpeechVoiceCatalog.automaticVoice(for: language),
                    SpeechVoiceCatalog.preferredVoiceIdentifier(for: language))
        }.value
        guard !Task.isCancelled, revision == voiceRevision else { return }
        languageCode = language
        hasGreekVoice = greek
        voices = available
        automaticVoice = automatic
        loaded = true
        // The voice chosen, where it is still installed; otherwise Automatic.
        selectedVoiceId = voices.contains { $0.identifier == chosen } ? chosen ?? "" : ""
    }
}

/// How to get a voice better than the basic one, as steps: iOS gives apps
/// no supported way to open Read & Speak's voices, so this says where
/// they are rather than pretending to take the reader there.
private struct BetterVoicesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    step(1, "In the Settings app, go to Accessibility › Read & Speak › Voices, and choose English. On earlier iOS, Read & Speak is called Spoken Content.")
                    step(2, "Choose a voice and download its Premium or Enhanced version. Ava (Premium) is a good one.")
                    step(3, "Come back to Lamp. With Voice set to Automatic, it switches to the new voice by itself.")
                } footer: {
                    Text("The voices are free and stay on your iPhone. Siri's voices are only for Siri and the system: Apple doesn't let other apps use them, so downloading one won't change how Lamp sounds.")
                }
            }
            .navigationTitle("Better Voices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text(text)
        }
        .padding(.vertical, 2)
    }
}

/// A settings row that leads somewhere: its tile, its name, and a line on
/// what is there, so a row's name never has to explain itself alone.
private struct SettingsRowLabel: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let color: Color

    var body: some View {
        // A Label, as every other row's icon is, so all the tiles share
        // one column and one inset.
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
            }
            .padding(.vertical, 2)
        } icon: {
            LampIconTile(systemName: systemImage, color: color)
        }
    }
}

/// The top of Settings: the app, its version, and the library at a glance.
private struct SettingsIdentityCard: View {
    let moduleCount: Int?
    let syncSummary: String

    /// Compact: the app and the library in two lines, not a banner.
    var body: some View {
        HStack(spacing: 14) {
            AppIconImage()
                .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text("Lamp Bible")
                    .font(.headline)
                Text(moduleCount.map { "\($0) modules · \(syncSummary)" } ?? syncSummary)
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
                Text("Version \(SettingsView.appVersion)")
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// The app's own icon, from the bundle; a tile if it can't be read.
private struct AppIconImage: View {
    private static let icon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last
        else { return nil }
        return UIImage(named: name)
    }()

    var body: some View {
        if let icon = Self.icon {
            Image(uiImage: icon)
                .resizable()
                .clipShape(RoundedRectangle(cornerRadius: 10.5, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .strokeBorder(LampTheme.hairline)
                }
                .accessibilityHidden(true)
        } else {
            LampIconTile(systemName: "book.closed.fill", size: 46)
        }
    }
}

struct SettingsViewPreview: View {
    @State private var settings = UserSettings()
    @State var previewUUID = UUID()

    var body: some View {
        SettingsView(
            apps: BibleAppScan(),
            userSettings: $settings,
            planViewRefreshId: $previewUUID
        )
    }
}

#Preview {
    SettingsViewPreview()
}

// MARK: - Section header

/// One header style for every grouped section, so no screen mixes large
/// black headings with small grey ones.
struct LampSectionHeaderStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.primary.opacity(0.72))
            .textCase(nil)
    }
}

extension View {
    func lampSectionHeader() -> some View {
        modifier(LampSectionHeaderStyle())
    }
}

// MARK: - Icon tile

/// A white glyph on a filled rounded square, as Settings marks its rows.
struct LampIconTile: View {
    let systemName: String
    var color: Color = .accentColor
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - Device Kind

extension UIDevice {
    /// What the user calls this device in a sentence: "iPad" or "iPhone".
    var kindName: String {
        userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    /// The SF Symbol drawn for this device.
    var kindSymbol: String {
        userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }
}

/// Whether a turn asked for from here tells when it ends, as the Mac's
/// setting does for its own windows. Asked of the system when turned on,
/// not at launch; left on if refused, so allowing it later is all it takes.
/// Whether slide decks' videos and clips come down with sync. One deck can
/// still ask for its own from its menu in Slide Decks.
private struct SlideDeckDownloadSettingsSection: View {
    @AppStorage(PresentationDeckStorage.downloadsLargeFilesKey) private var downloads = false

    var body: some View {
        Section {
            Toggle(isOn: $downloads) {
                Label {
                    Text("Download Large Presentation Files")
                } icon: {
                    LampIconTile(systemName: "film.stack", color: .orange)
                }
            }
            .tint(.accentColor)
        } header: {
            Text("Slide Decks").lampSectionHeader()
        } footer: {
            Text("Videos and clips on slides can run to hundreds of megabytes, so they stay on your server unless this is on, and a slide shows its picture instead. To download them for one deck, touch and hold it in Slide Decks.")
                .foregroundStyle(LampTheme.caption)
        }
        .textCase(nil)
        .onChange(of: downloads) { _, isOn in
            if isOn {
                // Fetched by the next pull: one now, or after the one running.
                PresentationDeckSync.resetRetry()
                SyncCoordinator.shared.syncAfterChange()
            } else {
                // Only this device's copies go, short of those a deck still
                // asks for; the server keeps them all.
                Task.detached(priority: .utility) {
                    try? PresentationDeckSync.pruneAfterDownloadChange()
                    // Wherever iCloud kept copies, whatever syncs now.
                    if let icloud = ICloudModuleStorage.shared.libraryEndpoint() {
                        PresentationDeckSync.evictUnwantedICloudCopies(root: icloud.store.root)
                    }
                    await MainActor.run {
                        NotificationCenter.default.post(name: .presentationDecksDidChange, object: nil)
                    }
                }
            }
        }
    }
}

private struct AgentTurnNotificationSettingsSection: View {
    @AppStorage(AgentTurnNotifications.enabledKey) private var enabled = false
    @AppStorage(AgentTurnNotifications.showsReplyKey) private var showsReply = true
    @State private var refused = false

    var body: some View {
        Section {
            Toggle(isOn: $enabled) {
                Label {
                    Text("Notify when a chat finishes a turn")
                } icon: {
                    LampIconTile(systemName: "bell.badge", color: .indigo)
                }
            }.tint(.accentColor)
            Toggle(isOn: $showsReply) {
                Label {
                    Text("Show the start of the reply")
                } icon: {
                    LampIconTile(systemName: "text.bubble", color: .indigo)
                }
            }
            .tint(.accentColor)
            .disabled(!enabled)
            if refused {
                Button {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Notifications are off for Lamp Bible. Allow them in Settings.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Notifications").lampSectionHeader()
        } footer: {
            Text("When a chat you asked from this device finishes while you’re elsewhere. With Lamp closed, your Mac tells you through your iCloud account, when both are signed in to it, and your other devices signed in to it may show it too. Not for one on screen or one you stopped. With the reply shown, its opening words appear in Notification Center. Whether they're kept in your iCloud to send is the Mac's own setting of this name.")
                .foregroundStyle(LampTheme.caption)
        }
        .textCase(nil)
        .onChange(of: enabled, initial: true) { _, isOn in
            guard isOn else {
                refused = false
                AgentTurnPush.refresh()
                return
            }
            Task {
                refused = !(await AgentTurnNotifications.requestAuthorization())
                AgentTurnPush.refresh()
            }
        }
        .onChange(of: showsReply) { AgentTurnPush.refresh() }
        // Allowed in Settings meanwhile: said here on coming back.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard enabled, refused else { return }
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
                DispatchQueue.main.async { if allowed { refused = false } }
            }
        }
    }
}

private struct NotMovedSection: View {
    let notices: LibraryExceptions

    static func changedForm(_ form: LibraryExceptions.Form) -> String {
        let names = form.names.map { "“\($0)”" }.formatted(.list(type: .and))
        return "Moved, but with plain text for any footnotes and summary, and without any series ID "
            + "or list of related writings: \(names). "
            + "The copy from before is in Files, under Lamp › Set Aside › \(form.folder)."
    }

    var body: some View {
        let replaced = notices.items.filter { $0.replaced == true }
        let returning = notices.items.filter { $0.returns == true }
        let left = notices.items.filter { $0.replaced != true && $0.returns != true }
        if !left.isEmpty || !notices.refusals.isEmpty || !notices.changed.isEmpty || notices.form != nil
            || notices.store != nil {
            Section {
                if let kinds = notices.store { Text(LibraryExceptions.wholeStore(kinds)) }
                ForEach(left.indices, id: \.self) { index in
                    let item = left[index]
                    if item.whole == true {
                        Text(LibraryExceptions.wholeKinds([item.kind], libraryHeld: item.libraryHeld == true))
                    } else {
                        LabeledContent(item.name, value: item.kind.displayName)
                    }
                }
                let paths = notices.refusedPaths
                ForEach(paths.indices, id: \.self) { index in
                    let path = paths[index]
                    let name = LampSyncFolderLayout.remoteModuleID(of: path) ?? (path as NSString).lastPathComponent
                    Text("\(name) — on your other devices, not installed here")
                }
                if let form = notices.form { Text(NotMovedSection.changedForm(form)) }
                if !notices.changed.isEmpty {
                    Text("Your notes have moved. Some changed form on the way. The copy from before is in Set Aside.")
                }
            } header: {
                Text("Not moved into your library").lampSectionHeader()
            } footer: {
                if !left.isEmpty {
                    // The whole old library is elsewhere, as its own line says.
                    Text(notices.store == nil
                        ? "Lamp couldn't move these into its new library. Each one is saved in Files, under Lamp › Set Aside › Not moved. Nothing was deleted."
                        : "The rest is saved in Files, under Lamp › Set Aside › Not moved. Nothing was deleted.")
                }
            }
        }
        if !returning.isEmpty {
            Section {
                ForEach(returning.indices, id: \.self) { LabeledContent(returning[$0].name, value: returning[$0].kind.displayName) }
            } header: {
                Text("Left to sync").lampSectionHeader()
            } footer: {
                Text(NotMovedSection.returning)
            }
        }
        if !replaced.isEmpty {
            Section {
                ForEach(replaced.indices, id: \.self) { LabeledContent(replaced[$0].name, value: replaced[$0].kind.displayName) }
            } header: {
                Text("Copied before a sync").lampSectionHeader()
            } footer: {
                Text(NotMovedSection.replaced)
            }
        }
    }

    // These lines stay after the sync they speak of.
    static let returning = "Lamp left these for sync to bring from your server, if it still has them. "
        + "What this device had is saved in Files, under Lamp › Set Aside › Not moved."
    static let replaced = "Sync had another version of these, or a deletion. "
        + "Lamp first saved the one from this device in Files, under Lamp › Set Aside."
}

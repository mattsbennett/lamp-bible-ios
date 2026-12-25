//
//  DevotionalPickerView.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-15.
//

import LampCore
import LampModuleKit
import os
import SwiftUI
import UniformTypeIdentifiers

struct DevotionalPickerView: View {
    @Environment(AppNavigator.self) private var navigator: AppNavigator?

    // Configuration
    var isFullScreen: Bool = false
    var showNewProminent: Bool = false
    var initialModuleId: String = WritingCollection.id
    var onSelect: ((LinkedWriting) -> Void)?
    var onBack: (() -> Void)?

    // State
    @State private var openError: String?
    @State private var opening: Task<Void, Never>?
    @State private var isShown = false
    /// A writing was saved while another screen covered the list.
    @State private var savedWhileHidden = false
    @State private var selectedModuleId: String = ""
    @State private var devotionals: [Devotional] = []
    @State private var searchText: String = ""
    @State private var sortOption: DevotionalSortOption = .dateNewest
    @State private var filterOptions: DevotionalFilterOptions = DevotionalFilterOptions()
    @State private var availableTags: [String] = []
    @State private var availableCategories: [String] = []
    @State private var isLoading: Bool = true
    @State private var loadGeneration: Int = 0
    @State private var showingNewDevotional: Bool = false
    @State private var showingSortMenu: Bool = false
    @State private var showingFilterSheet: Bool = false
    @State private var showingExportOptions: Bool = false
    @State private var showingFileImporter: Bool = false
    @State private var importError: String? = nil
    @State private var showingImportError: Bool = false
    @State private var showingImportPreview: Bool = false
    @State private var importPreview: LampFilePreview? = nil
    @State private var pendingImportURL: URL? = nil
    /// Markdown files or a folder, planned and waiting to be chosen from.
    @State private var pendingWritingImport: PendingWritingImport? = nil
    @State private var writingToast: LampToast? = nil
    @State private var devotionalModules: [Module] = []
    @State private var selectedImportModuleId: String = ""
    @State private var lastLoadedModuleId: String = ""
    /// What this device had ended before the list was read. What's asked of
    /// a row gives it.
    @State private var listedSince = 0
    /// The same for a file picked to import.
    @State private var pickedSince = 0
    /// Writings a slide deck was made from, so their rows can say so.
    @State private var writingIDsWithSlides: Set<String> = []
    /// Writings changed here and on another device since they last agreed.
    /// Until each is settled their module can't upload, so they're offered
    /// here, where the writing is.
    @ObservedObject private var moduleSyncManager = ModuleSyncManager.shared
    @State private var showingConflicts: Bool = false

    /// The currently selected module
    private var selectedModule: Module? {
        devotionalModules.first { LampExactID.same($0.id, selectedModuleId) }
    }

    // Only resolve a saved choice after the complete listing succeeds.
    nonisolated static func selection(_ saved: String, in modules: [Module]) -> String {
        if modules.contains(where: { LampExactID.same($0.id, saved) }) { return saved }
        return modules.first?.id ?? WritingCollection.id
    }

    /// A module's name as the library shows it. The default module was
    /// created as "My Devotionals"; what it holds is all the person's
    /// writing, of which a devotional is one kind.
    nonisolated static func displayName(of module: Module?) -> String {
        guard let module else { return "Writing" }
        return displayName(ofModuleNamed: module.name)
    }

    nonisolated static func displayName(ofModuleNamed name: String) -> String {
        name == "My Devotionals" ? "My Writing" : name
    }

    /// Counts each load's writings, so the filtered list is worked out
    /// again only when they, the search or the filters change.
    @State private var devotionalsVersion: Int = 0
    @State private var filterMemo = FilteredWritingsMemo()

    /// What the filtered list was last worked out from.
    private var filterKey: String {
        let range = filterOptions.dateRange.map { "\($0.lowerBound.timeIntervalSince1970)-\($0.upperBound.timeIntervalSince1970)" } ?? ""
        return [
            String(devotionalsVersion),
            searchText,
            filterOptions.tags.sorted().joined(separator: "\u{1F}"),
            filterOptions.categories.sorted().joined(separator: "\u{1F}"),
            range,
        ].joined(separator: "\u{1E}")
    }

    // Filtered results, read several times a render: worked out once for
    // each change of the writings, the search or the filters.
    private var filteredDevotionals: [Devotional] {
        let key = filterKey
        if let cached = filterMemo.result(for: key) { return cached }
        let result = computeFilteredDevotionals()
        filterMemo.store(result, for: key)
        return result
    }

    private func computeFilteredDevotionals() -> [Devotional] {
        var result = devotionals

        // Apply search filter
        if !searchText.isEmpty {
            let query = searchText.lowercased()
            result = result.filter { devotional in
                devotional.meta.title.lowercased().contains(query) ||
                devotional.meta.subtitle?.lowercased().contains(query) == true ||
                devotional.meta.tags?.contains { $0.lowercased().contains(query) } == true
            }
        }

        // Apply tag filter
        if !filterOptions.tags.isEmpty {
            result = result.filter { devotional in
                guard let tags = devotional.meta.tags else { return false }
                return !filterOptions.tags.isDisjoint(with: Set(tags))
            }
        }

        // Apply category filter
        if !filterOptions.categories.isEmpty {
            result = result.filter { filterOptions.matchesCategory(of: $0.meta) }
        }

        // Apply date range filter
        if let range = filterOptions.dateRange {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            formatter.timeZone = TimeZone.current  // Use local timezone to avoid date shifting
            result = result.filter { devotional in
                guard let dateStr = devotional.meta.date,
                      let date = formatter.date(from: dateStr) else { return true }
                return range.contains(date)
            }
        }

        return result
    }

    @ViewBuilder private var writingActions: some View {
        if onSelect == nil {
            Menu {
                moduleButtons
            } label: {
                Label("Module", systemImage: "books.vertical")
            }
        }

        Menu {
            ForEach(DevotionalSortOption.allCases, id: \.self) { option in
                Button(action: { sortOption = option }) {
                    HStack {
                        Text(option.rawValue)
                        if sortOption == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }

        Button(action: { showingFilterSheet = true }) {
            Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
        }

        if !choosingPin {
            Divider()

            Menu {
                Button(action: { exportAll() }) {
                    Label("Export All", systemImage: "square.and.arrow.up")
                }
                Button(action: { exportToSingleFile() }) {
                    Label("Export to Single File", systemImage: "doc.text")
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }

            Button(action: { showingFileImporter = true }) {
                Label("Import Writing", systemImage: "doc.badge.plus")
            }

            Divider()

            // Every deck, including those not made from a writing and
            // those opened from Files.
            Button {
                navigator?.open(.decks)
            } label: {
                Label("Decks", systemImage: "rectangle.on.rectangle")
            }
        }
    }

    var body: some View {
        devotionalList
        .background((choosingPin ? LampTheme.panelBackground : LampTheme.groupedBackground).ignoresSafeArea())
        .if(!choosingPin) { list in
            list.lampScreenBar {
                LampScreenHeader {
                    Menu { moduleButtons } label: {
                        HStack(spacing: 4) {
                            Text(Self.displayName(of: selectedModule)).font(.headline)
                            Image(systemName: "chevron.down").font(.caption)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                    }
                    .menuIndicator(.hidden)
                } actions: {
                    LampHeaderMore { writingActions }
                }
            }
        }
        .toolbar {
            if let onBack = onBack {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel", action: onBack)
                }
            }

            if choosingPin {
                ToolbarItem(placement: .principal) {
                    Menu { moduleButtons } label: {
                        HStack(spacing: 4) {
                            Text(Self.displayName(of: selectedModule)).fontWeight(.semibold)
                            Image(systemName: "chevron.down").font(.caption)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu { writingActions } label: { Image(systemName: "ellipsis") }
                }
            }

            if onSelect == nil && !isLoading && !filteredDevotionals.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Spacer()
                }
                ToolbarItem(placement: .bottomBar) {
                    newWritingButton
                }
            }
        }
        .onDisappear {
            isShown = false
            opening?.cancel()
        }
        .onChange(of: selectedModuleId) { opening?.cancel() }
        .lampSheet(isPresented: $showingNewDevotional) {
            DevotionalEditorSheet(moduleId: selectedModuleId, moduleName: Self.displayName(of: selectedModule)) { _ in
                loadDevotionals()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
            opening?.cancel()
            showingNewDevotional = false
            showingConflicts = false
            pendingWritingImport = nil
            showingImportPreview = false
            cleanupPendingImport()
            devotionals = []
            devotionalsVersion &+= 1
            loadDevotionals()
        }
        .lampSheet(isPresented: $showingConflicts, onDismiss: loadDevotionals) {
            DevotionalConflictView()
        }
        .onChange(of: moduleSyncManager.devotionalConflictState) { previous, current in
            if !choosingPin && current.shouldPresent(after: previous) {
                showingConflicts = true
            }
        }
        .task { await reloadWritingIDsWithSlides() }
        .onReceive(NotificationCenter.default.publisher(for: .presentationDecksDidChange)) { _ in
            Task { await reloadWritingIDsWithSlides() }
        }
        // A save made here says so to nothing else, and one made as a writing
        // is left can finish after this list is back. Under a writing being
        // edited the list waits: its saves come every few seconds.
        .onReceive(NotificationCenter.default.publisher(for: .writingPageSaved)) { _ in
            if isShown { loadDevotionals() } else { savedWhileHidden = true }
        }
        .onAppear { isShown = true }
        // A sync, however it ran, can bring writings changed on another
        // device: a new title, category or tag shows without a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: .writingsDidChange)) { _ in
            loadDevotionals()
        }
        // Writings deleted on another device, or a collection taken in or
        // removed, by a sync pass.
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            guard LibraryModulesChange.types(in: notification).contains(.devotional) else { return }
            loadDevotionals()
        }
        .lampSheet(isPresented: $showingFilterSheet) {
            DevotionalFilterSheet(
                filterOptions: $filterOptions,
                availableTags: availableTags,
                availableCategories: availableCategories
            )
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.lampFile, .json, .plainText, .folder]
                + [UTType(filenameExtension: "md")].compactMap { $0 },
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
        .lampSheet(item: $pendingWritingImport) { pending in
            WritingImportSheet(
                pending: pending,
                modules: devotionalModules,
                defaultModuleID: selectedModuleId.isEmpty ? WritingCollection.id : selectedModuleId,
                onImport: { itemIDs, moduleID in
                    applyWritingImport(pending, selecting: itemIDs, into: moduleID)
                }
            )
        }
        .lampToast($writingToast)
        // A writing put back is listed again; the app says so.
        .onReceive(NotificationCenter.default.publisher(for: .writingPutBack)) { _ in
            loadDevotionals()
        }
        .writingOpenAlert($openError)
        .alert("Import Error", isPresented: $showingImportError) {
            Button("OK") { }
        } message: {
            Text(importError ?? "Unknown error")
        }
        .lampSheet(isPresented: $showingImportPreview) {
            if let preview = importPreview {
                ImportPreviewSheet(
                    preview: preview,
                    devotionalModules: devotionalModules,
                    defaultModuleId: selectedModuleId,
                    onImport: { importModuleId in
                        selectedImportModuleId = importModuleId
                        performImport()
                    },
                    onCancel: {
                        cleanupPendingImport()
                    }
                )
            }
        }
        .task {
            // Only load if we haven't loaded yet, a writing was saved, or
            // the module changed
            let targetModuleId = selectedModuleId.isEmpty ? initialModuleId : selectedModuleId
            if !LampExactID.same(lastLoadedModuleId, targetModuleId) || devotionals.isEmpty || savedWhileHidden {
                savedWhileHidden = false
                loadDevotionals()
            }
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            // Markdown and folders of it go through the writing import, which
            // updates what an earlier import made; a shared .lamp writing
            // arrives as a copy of its own.
            if !urls.isEmpty, urls.allSatisfy(Self.isWritingSource) {
                planWritingImport(urls)
                return
            }
            // One shared file at a time: rather than import one and drop the
            // rest unsaid.
            guard urls.count == 1, let url = urls.first else {
                importError = urls.contains(where: Self.isWritingSource)
                    ? "Import Markdown files and .lamp files separately."
                    : "Import one .lamp file at a time."
                showingImportError = true
                return
            }

            // Start accessing the security-scoped resource
            guard url.startAccessingSecurityScopedResource() else {
                importError = "Could not access the selected file"
                showingImportError = true
                return
            }

            // Store the URL for later import (keep security scope active)
            pendingImportURL = url
            pickedSince = WritingStore.shared.database.personalWrites.count

            do {
                // Preview the file
                let preview = try DevotionalSharingManager.shared.previewFile(url)
                importPreview = preview
                showingImportPreview = true
            } catch {
                url.stopAccessingSecurityScopedResource()
                pendingImportURL = nil
                importError = error.localizedDescription
                showingImportError = true
            }

        case .failure(let error):
            importError = error.localizedDescription
            showingImportError = true
        }
    }

    private func performImport() {
        guard let url = pendingImportURL else { return }

        // Use the selected module ID, or fall back to current module
        let targetModuleId = selectedImportModuleId.isEmpty ? selectedModuleId : selectedImportModuleId

        // Stage a copy while the security scope is still held; the import itself is
        // async and would otherwise outlive the scope released below.
        let staged: URL
        do {
            staged = try DevotionalSharingManager.shared.stageForImport(url)
        } catch {
            importError = error.localizedDescription
            showingImportError = true
            cleanupPendingImport()
            return
        }

        cleanupPendingImport()

        let since = pickedSince
        Task {
            do {
                try await DevotionalSharingManager.shared.importAndSave(staged, moduleId: targetModuleId, since: since)
                // Show the module the devotional landed in, otherwise the import looks
                // like it did nothing when the destination isn't the current module.
                if !LampExactID.same(selectedModuleId, targetModuleId) {
                    selectedModuleId = targetModuleId
                }
                loadDevotionals()
            } catch PersonalWriteEnded.wiped {
            } catch {
                importError = error.localizedDescription
                showingImportError = true
            }
            DevotionalSharingManager.shared.discardStagedImport(staged)
        }
    }

    /// A folder, or a Markdown file.
    static func isWritingSource(_ url: URL) -> Bool {
        url.hasDirectoryPath || ["md", "markdown"].contains(url.pathExtension.lowercased())
    }

    private func planWritingImport(_ urls: [URL]) {
        let since = WritingStore.shared.database.personalWrites.count
        let access = SecurityScopedAccess(urls)
        Task {
            do {
                let pending = try await WritingImporter.plan(urls, access: access, since: since)
                do {
                    devotionalModules = try await WritingStore.shared.modules()
                } catch {
                    // The legacy sheet can still use its current destinations.
                    if WritingStore.shared.usesLibrary { throw error }
                }
                try WritingStore.shared.database.personalWrites.check(since: since)
                pendingWritingImport = pending
            } catch PersonalWriteEnded.wiped {
            } catch {
                importError = error.localizedDescription
                showingImportError = true
            }
        }
    }

    private func applyWritingImport(_ pending: PendingWritingImport, selecting itemIDs: Set<String>, into moduleID: String) {
        Task {
            do {
                let result = try await WritingImporter.apply(pending, selecting: itemIDs, into: moduleID)
                let summary = WritingImporter.summary(of: result)
                writingToast = LampToast(title: summary.title, message: summary.message)
                if !LampExactID.same(selectedModuleId, moduleID),
                   result.imported.contains(where: { $0.action == .create }) {
                    selectedModuleId = moduleID
                }
                loadDevotionals()
            } catch PersonalWriteEnded.wiped {
            } catch {
                importError = error.localizedDescription
                showingImportError = true
                // What went in before the failure is shown.
                loadDevotionals()
            }
        }
    }

    private func cleanupPendingImport() {
        pendingImportURL?.stopAccessingSecurityScopedResource()
        pendingImportURL = nil
        importPreview = nil
    }

    // MARK: - Subviews

    private var choosingPin: Bool { onSelect != nil }

    private var fieldFill: Color {
        choosingPin ? LampTheme.menuCard : LampTheme.card
    }

    private var searchBar: some View {
        searchField
            .buttonStyle(.borderless)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 4)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            // A placeholder of our own: the field's own is too faint to read.
            TextField("", text: $searchText)
                .textFieldStyle(.plain)
                .accessibilityLabel("Search writing")
                .overlay(alignment: .leading) {
                    if searchText.isEmpty {
                        Text("Search writing")
                            .foregroundStyle(.secondary)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

            if !searchText.isEmpty {
                Button(action: { searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(fieldFill, in: Capsule())
    }

    /// A new writing, on the bar's own glass in the text's colour, as the
    /// writing view's bar buttons are: not in the accent.
    private var newWritingButton: some View {
        Button(action: { showingNewDevotional = true }) {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
        }
        .tint(.primary)
        .accessibilityLabel("New Writing")
    }

    private var conflictBanner: some View {
        let count = moduleSyncManager.pendingDevotionalConflicts.count
        return Button {
            showingConflicts = true
        } label: {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("\(count) sync conflict\(count == 1 ? "" : "s")")
                    .fontWeight(.medium)
                Spacer()
                Text("Resolve")
                    .foregroundColor(.accentColor)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            // On a grouped screen's ground, opaque: over the chooser’s
            // lighter one, the tint alone took Resolve under 4.5:1.
            .background(Color.orange.opacity(0.15))
            .background(LampTheme.groupedBackground)
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var hasActiveFilters: Bool {
        !filterOptions.tags.isEmpty ||
        !filterOptions.categories.isEmpty ||
        filterOptions.dateRange != nil
    }

    private var filterIndicators: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(filterOptions.tags), id: \.self) { tag in
                    DevotionalFilterChip(label: tag, icon: "tag") {
                        filterOptions.tags.remove(tag)
                    }
                }

                ForEach(Array(filterOptions.categories), id: \.self) { category in
                    DevotionalFilterChip(label: LampWritingCategory.displayName(category) ?? category, icon: "folder") {
                        filterOptions.categories.remove(category)
                    }
                }

                if filterOptions.dateRange != nil {
                    DevotionalFilterChip(label: "Date Range", icon: "calendar") {
                        filterOptions.dateRange = nil
                    }
                }

                Button(action: { filterOptions = DevotionalFilterOptions() }) {
                    Text("Clear All")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text")
                .font(.system(size: 48))
                .foregroundColor(.secondary)

            if !searchText.isEmpty || hasActiveFilters {
                Text("No writing found")
                    .font(.headline)
                Text("Try adjusting your search or filters")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                Text("No Writing Yet")
                    .font(.headline)
                if choosingPin {
                    Text("Choose another collection or start a piece in Writing.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                } else {
                    Text("Start your first piece: a study, a reflection, a prayer.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Button(action: { showingNewDevotional = true }) {
                        Label("New Writing", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .padding(.top, 8)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    /// The modules writing can live in, to switch between.
    @ViewBuilder
    private var moduleButtons: some View {
        ForEach(devotionalModules, id: \.id) { module in
            Button {
                if !LampExactID.same(selectedModuleId, module.id) {
                    selectedModuleId = module.id
                    loadDevotionals()
                }
            } label: {
                HStack {
                    Text(Self.displayName(of: module))
                    if LampExactID.same(module.id, selectedModuleId) {
                        Image(systemName: "checkmark")
                    }
                }
            }
        }
    }

    /// The search field and count scroll with the writing cards.
    private var devotionalList: some View {
        List {
            Group {
                searchBar

                if hasActiveFilters {
                    filterIndicators
                        .buttonStyle(.borderless)
                }

                if !choosingPin && !moduleSyncManager.pendingDevotionalConflicts.isEmpty {
                    conflictBanner
                }

                if isLoading {
                    ProgressView("Loading...")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if filteredDevotionals.isEmpty {
                    emptyState
                        .buttonStyle(.borderless)
                } else {
                    Text(listHeader)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(LampTheme.caption)
                        .padding(.leading, 24)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            if !isLoading {
                ForEach(filteredDevotionals, id: \.meta.id) { devotional in
                    Button {
                        opening?.cancel()
                        let moduleId = selectedModuleId
                        opening = Task {
                            await Self.open(devotional, in: moduleId, missing: writingMissing,
                                            failed: { openError = $0.localizedDescription }) { linked in
                                if let onSelect {
                                    onSelect(linked)
                                } else {
                                    navigator?.open(.writing(.init(linked: linked)))
                                }
                            }
                        }
                    } label: {
                        DevotionalListRow(devotional: devotional, hasSlides: hasSlides(devotional),
                                          showsDisclosure: !choosingPin)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("lamp.writing.item")
                    .contextMenu {
                        if onSelect == nil, let navigator {
                            let item = devotional.writingPin(moduleID: lastLoadedModuleId)
                            WritingPinButton(item: item) {
                                opening?.cancel()
                                PhoneStudyPane.shared.pinBesideReader(item, in: navigator)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 32, bottom: 6, trailing: 28))
                    .listRowSeparator(.hidden)
                    .listRowBackground(cardBackground)
                }
                .onDelete(perform: choosingPin ? nil : deleteDevotionals)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Pulling asks the library for what other devices changed first,
        // with or without writing in it yet.
        .refreshableBySync { loadDevotionals() }
    }

    /// A list row's card, inset from the screen's edges and from its
    /// neighbours.
    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: LampTheme.Radius.card, style: .continuous)
            .fill(fieldFill)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
    }

    /// How many pieces, and in what order, above the list.
    private var listHeader: String {
        let count = filteredDevotionals.count
        let pieces = count == 1 ? "1 piece" : "\(count) pieces"
        let order = switch sortOption {
        case .dateNewest: "Newest first"
        case .dateOldest: "Oldest first"
        case .titleAZ: "A to Z"
        case .titleZA: "Z to A"
        case .lastModified: "Recently edited"
        }
        return "\(pieces) · \(order)"
    }

    // MARK: - Actions

    private func writingMissing() {
        loadDevotionals()
        writingToast = LampToast(title: "This writing is no longer here.", systemImage: "info.circle")
    }

    /// Only a complete writing can safely be edited. A list row omits
    /// footnotes, media, summary and key scriptures.
    static func open(
        _ row: Devotional, in moduleId: String, store: WritingStore = .shared,
        missing: () -> Void, failed: (Error) -> Void, show: (LinkedWriting) -> Void
    ) async {
        let start = DispatchTime.now().uptimeNanoseconds
        let files = OpenFiles.Hold(writing: row.meta.id)
        let since = store.database.personalWrites.count, openedAfter = store.database.personalWrites.deletions
        do {
            let entry = try await store.writing(id: row.meta.id, in: moduleId)
            guard !Task.isCancelled else { return }
            guard let entry else { return missing() }
            guard let whole = entry.toDevotional() else { return failed(CocoaError(.fileReadCorruptFile)) }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            WritingStore.logger.notice("WRITING OPEN store=\(store.usesLibrary ? "library" : "legacy", privacy: .public) ms=\(ms, format: .fixed(precision: 2), privacy: .public)")
            show(LinkedWriting(devotional: whole, moduleId: moduleId, files: files, openedAfter: openedAfter, since: since))
        } catch {
            guard !Task.isCancelled else { return }
            failed(error)
        }
    }

    private func hasSlides(_ devotional: Devotional) -> Bool {
        writingIDsWithSlides.contains(devotional.meta.id.uppercased())
    }

    private func reloadWritingIDsWithSlides() async {
        writingIDsWithSlides = await Task.detached(priority: .utility) {
            PresentationDeckStorage.shared.linkedWritingIDs()
        }.value
    }

    /// One module's writings, with the tags and categories to filter them by.
    private struct LoadedWritings {
        let modules: [Module]
        let moduleId: String
        let devotionals: [Devotional]
        let tags: [String]
        let categories: [String]
    }

    /// Reads the writings off the main actor: every row of the module is
    /// decoded from its JSON, which held up the screen while it opened. A
    /// load that a later one overtakes drops its result.
    private func loadDevotionals() {
        loadGeneration &+= 1
        let generation = loadGeneration
        let requestedModuleId = selectedModuleId.isEmpty ? initialModuleId : selectedModuleId
        let sort = sortOption
        let since = WritingStore.shared.database.personalWrites.count
        Task {
            // Another module's writings stay hidden while this one loads: a
            // row opened or deleted meanwhile would act under the wrong module.
            if devotionals.isEmpty || !LampExactID.same(requestedModuleId, lastLoadedModuleId) {
                isLoading = true
            }
            do {
                // Ensure the default devotionals module exists
                do { try await WritingStore.shared.ensureMyWriting(since: since) } catch is PersonalWriteEnded {}

                let loaded = try await Task.detached(priority: .userInitiated) {
                    let modules = try await WritingStore.shared.modules()
                    let moduleId = Self.selection(requestedModuleId, in: modules)
                    let list = try await WritingStore.shared.list(moduleId: moduleId, sort: sort)
                    return LoadedWritings(
                        modules: modules,
                        moduleId: moduleId,
                        devotionals: list.writings,
                        tags: list.tags,
                        categories: list.categories
                    )
                }.value

                guard generation == loadGeneration else { return }
                devotionalModules = loaded.modules
                selectedModuleId = loaded.moduleId
                devotionals = loaded.devotionals
                devotionalsVersion &+= 1
                availableTags = loaded.tags
                availableCategories = loaded.categories
                lastLoadedModuleId = loaded.moduleId
                listedSince = since
            } catch {
                guard generation == loadGeneration else { return }
                if WritingStore.shared.usesLibrary {
                    if !LampExactID.same(requestedModuleId, lastLoadedModuleId) {
                        devotionals = []
                        devotionalsVersion &+= 1
                        availableTags = []
                        availableCategories = []
                    }
                    openError = error.localizedDescription
                } else {
                    print("Failed to load devotionals: \(error)")
                }
            }
            if generation == loadGeneration { isLoading = false }
        }
    }

    private func deleteDevotionals(at offsets: IndexSet) {
        let toDelete = offsets.map { filteredDevotionals[$0] }
        let moduleId = selectedModuleId
        let since = listedSince
        Task {
            for devotional in toDelete {
                do {
                    try await WritingStore.shared.delete(
                        id: devotional.meta.id, moduleId: moduleId, copySavedAt: devotional.meta.lastModified,
                        since: since
                    )
                } catch {
                    print("Failed to delete devotional: \(error)")
                }
            }
            await MainActor.run {
                loadDevotionals()
            }
        }
    }

    private func exportAll() {
        Task {
            do {
                let urls = try await DevotionalImportExportManager.shared.exportAllDevotionals(moduleId: selectedModuleId)
                print("Exported \(urls.count) devotionals")
            } catch {
                print("Export failed: \(error)")
            }
        }
    }

    private func exportToSingleFile() {
        Task {
            do {
                let url = try await DevotionalImportExportManager.shared.exportAllToSingleFile(moduleId: selectedModuleId)
                print("Exported to \(url.path)")
            } catch {
                print("Export failed: \(error)")
            }
        }
    }
}

// MARK: - Supporting Views

struct DevotionalListRow: View {
    let devotional: Devotional
    /// A slide deck was made from this writing; the writing opens it.
    var hasSlides: Bool = false
    /// Draws its own chevron: the list's link sits behind the card.
    var showsDisclosure: Bool = false

    init(devotional: Devotional, hasSlides: Bool = false, showsDisclosure: Bool = false) {
        self.devotional = devotional
        self.hasSlides = hasSlides
        self.showsDisclosure = showsDisclosure
    }

    private static let dateParser: ISO8601DateFormatter = {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withFullDate]
        parser.timeZone = TimeZone.autoupdatingCurrent
        return parser
    }()

    /// "2026-11-06" as a reader would write it.
    private var displayDate: String? {
        guard let raw = devotional.meta.date else { return nil }
        guard let date = Self.dateParser.date(from: raw) else { return raw }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    /// Each writing's excerpt, with the text it was taken from: a row draws
    /// with every render of the list, and the excerpt takes a pass of
    /// regular expressions over the text. The text is the writing's own
    /// string, shared rather than copied, so comparing it is cheap.
    private struct CachedExcerpt {
        let markdown: String?
        let lastModified: Int?
        let excerpt: String?
    }
    @MainActor private static var excerpts: [String: CachedExcerpt] = [:]

    /// The opening of the text, so a row can be told from its neighbours
    /// by what it says and not only by its title.
    private var excerpt: String? {
        let id = devotional.meta.id
        // A writing kept only as blocks has no Markdown to compare, so its
        // save time stands for it.
        if let cached = Self.excerpts[id], cached.markdown == devotional.markdownContent,
           devotional.markdownContent != nil || cached.lastModified == devotional.meta.lastModified {
            return cached.excerpt
        }
        let markdown = devotional.markdownContent ?? MarkdownDevotionalConverter.contentToMarkdown(devotional)
        let excerpt = Self.excerpt(fromMarkdown: markdown)
        Self.excerpts[id] = CachedExcerpt(
            markdown: devotional.markdownContent,
            lastModified: devotional.meta.lastModified,
            excerpt: excerpt
        )
        return excerpt
    }

    /// Plain prose from the first paragraphs of some Markdown: headings,
    /// quotation and list markers, emphasis, underline, links and note
    /// markers removed.
    static func excerpt(fromMarkdown markdown: String, limit: Int = 180) -> String? {
        var pieces: [String] = []
        var length = 0
        for rawLine in markdown.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            // Headings, rules, tables, images and note definitions say
            // little about the writing.
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("|") || line.hasPrefix("![")
                || line.hasPrefix("[^") || line.allSatisfy({ "-*_ ".contains($0) }) {
                continue
            }
            for prefix in ["> ", ">", "- ", "* ", "+ "] where line.hasPrefix(prefix) {
                line.removeFirst(prefix.count)
            }
            line = line.replacingOccurrences(of: #"^\d+\.\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\[\^[^\]]*\]"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"[*_`~]+"#, with: "", options: .regularExpression)
            // A style's tags: underline's `<u>`, and the `<s>`, `<em>` and
            // `<strong>` the editor writes where Markdown's marks would not
            // read back.
            line = line.replacingOccurrences(
                of: #"(?i)</?(?:u|s|del|strike|strong|b|em|i)(\s[^<>]*)?/?>"#, with: "", options: .regularExpression
            )
            line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            pieces.append(line)
            length += line.count
            if length >= limit { break }
        }
        let text = pieces.joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // Across the card, so a short writing sits at its leading edge
            // as a long one does, not centered.
            details
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(LampTheme.caption)
                    .accessibilityHidden(true)
            }
        }
        // The blank part of the card opens it too.
        .contentShape(Rectangle())
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(devotional.meta.title)
                .font(.system(.title3, design: .serif).weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)

            // Subtitle
            if let subtitle = devotional.meta.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LampTheme.caption)
                    .lineLimit(1)
            }

            // The opening, in the writing's own serif.
            if let excerpt {
                Text(excerpt)
                    .font(.system(.subheadline, design: .serif))
                    .foregroundStyle(LampTheme.readerText.opacity(0.85))
                    .lineSpacing(2)
                    .lineLimit(2)
                    .padding(.top, 2)
            }

            // Metadata row, a dot only between two things
            let category = devotional.meta.categoryName
            let author = devotional.meta.author.flatMap { $0.isEmpty ? nil : $0 }
            HStack(spacing: 6) {
                if let date = displayDate {
                    Text(date)
                }
                if let category {
                    if displayDate != nil { Text("·") }
                    Text(category)
                }
                if let author {
                    if displayDate != nil || category != nil { Text("·") }
                    Text(author)
                }
                if hasSlides {
                    if displayDate != nil || category != nil || author != nil { Text("·") }
                    Label("Slides", systemImage: "rectangle.on.rectangle")
                        .labelStyle(.titleAndIcon)
                }
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(LampTheme.caption)
            .lineLimit(1)
            .padding(.top, 4)

            // Tags
            if let tags = devotional.meta.tags, !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(tags.prefix(3), id: \.self) { tag in
                            Text(tag)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(LampTheme.tileFill, in: Capsule())
                                .foregroundStyle(LampTheme.caption)
                        }
                        if tags.count > 3 {
                            Text("+\(tags.count - 3)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 6)
    }
}

struct DevotionalFilterChip: View {
    let label: String
    let icon: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(label)
                .font(.caption)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        // On a grouped screen's ground, opaque: over the chooser’s
        // lighter one, the tint alone took the label under 4.5:1.
        .background(Color.accentColor.opacity(0.1))
        .background(LampTheme.groupedBackground)
        .foregroundColor(.accentColor)
        .cornerRadius(12)
    }
}

// MARK: - Filter Sheet

struct DevotionalFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var filterOptions: DevotionalFilterOptions
    let availableTags: [String]
    let availableCategories: [String]

    @State private var selectedTags: Set<String> = []
    @State private var selectedCategories: Set<String> = []
    @State private var startDate: Date = Date()
    @State private var endDate: Date = Date()
    @State private var useDateFilter: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                // Tags
                if !availableTags.isEmpty {
                    Section("Tags") {
                        ForEach(availableTags, id: \.self) { tag in
                            Toggle(tag, isOn: Binding(
                                get: { selectedTags.contains(tag) },
                                set: { if $0 { selectedTags.insert(tag) } else { selectedTags.remove(tag) } }
                            ))
                        }
                    }
                }

                // Categories
                if !availableCategories.isEmpty {
                    Section("Categories") {
                        ForEach(availableCategories, id: \.self) { category in
                            Toggle(LampWritingCategory.displayName(category) ?? category, isOn: Binding(
                                get: { selectedCategories.contains(category) },
                                set: { if $0 { selectedCategories.insert(category) } else { selectedCategories.remove(category) } }
                            ))
                        }
                    }
                }

                // Date Range
                Section("Date Range") {
                    Toggle("Filter by Date", isOn: $useDateFilter)

                    if useDateFilter {
                        DatePicker("Start Date", selection: $startDate, displayedComponents: .date)
                        DatePicker("End Date", selection: $endDate, displayedComponents: .date)
                    }
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applyFilters()
                        dismiss()
                    }
                }
            }
            .onAppear {
                selectedTags = filterOptions.tags
                selectedCategories = filterOptions.categories
                if let range = filterOptions.dateRange {
                    useDateFilter = true
                    startDate = range.lowerBound
                    endDate = range.upperBound
                }
            }
        }
    }

    private func applyFilters() {
        filterOptions.tags = selectedTags
        filterOptions.categories = selectedCategories
        filterOptions.dateRange = useDateFilter ? startDate...endDate : nil
    }
}

// MARK: - New Devotional Editor Sheet

struct DevotionalEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var moduleId: String
    @State private var moduleName: String
    /// What this device had deleted, and ended, as the sheet opened.
    @State private var openedAfter: Int
    @State private var since: Int
    @State private var saving = false
    @State private var saveFailure: String?
    /// Why the module can't take the writing.
    @State private var refusal: WritingStore.StopReason?
    private let store: WritingStore
    let onSave: (Devotional) -> Void

    init(moduleId: String, moduleName: String, store: WritingStore = .shared, onSave: @escaping (Devotional) -> Void) {
        self.store = store
        _since = State(initialValue: store.database.personalWrites.count)
        _moduleId = State(initialValue: moduleId)
        _moduleName = State(initialValue: moduleName)
        _openedAfter = State(initialValue: store.database.personalWrites.deletions)
        self.onSave = onSave
    }

    @State private var title: String = ""
    @State private var subtitle: String = ""
    @State private var author: String = ""
    @State private var date: Date = Date()
    @State private var category: String = "Devotional"
    @State private var tagsText: String = ""
    @State private var discarding = false
    @StateObject private var alerts = AlertsKeptUp()
    private var isTyped: Bool { !(title + subtitle + author + tagsText).isEmpty }

    private var isAsking: Bool { saveFailure != nil || discarding }

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Title", text: $title)
                    TextField("Subtitle (optional)", text: $subtitle)
                    TextField("Author (optional)", text: $author)
                    DatePicker("Date", selection: $date, displayedComponents: .date)
                    DevotionalCategoryField(category: $category)
                }

                Section("Tags") {
                    TextField("Tags (comma-separated)", text: $tagsText)
                        .textInputAutocapitalization(.never)
                }
            }
            .navigationTitle("New Writing")
            .alert("Couldn’t Save Writing", isPresented: alerts.up(Binding(
                get: { saveFailure != nil }, set: { if !$0 { saveFailure = nil } }
            ))) { Button("OK", role: .cancel) {} } message: { Text(saveFailure ?? "") }
            .discardChangesAlert(alerts.up($discarding)) { dismiss() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if isTyped { discarding = true } else { dismiss() }
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        createDevotional()
                    }
                    .disabled(title.isEmpty || saving)
                }
            }
        }
        .keepsUp(alerts, while: isAsking)
        .interactiveDismissDisabled(isTyped)
        .staysForLinks(whileUnsaved: isTyped, isSaving: saving || isAsking)
    }

    private func createDevotional() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone.current  // Use local timezone to avoid date shifting

        let tags = tagsText.isEmpty ? nil : tagsText
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let meta = DevotionalMeta(
            id: UUID().uuidString,
            title: title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            author: author.isEmpty ? nil : author,
            date: formatter.string(from: date),
            tags: tags,
            category: category,
            created: Int(Date().timeIntervalSince1970),
            lastModified: Int(Date().timeIntervalSince1970)
        )

        let devotional = Devotional(
            meta: meta,
            content: .blocks([
                DevotionalContentBlock(
                    type: .paragraph,
                    content: DevotionalAnnotatedText(text: "")
                )
            ])
        )

        saving = true
        refusal = nil
        Task {
            defer { saving = false }
            do {
                do {
                    try await store.saveNew(devotional, moduleId: moduleId, since: since)
                    onSave(devotional)
                } catch let ended as PersonalWriteEnded {
                    throw ended
                } catch {
                    let saved = try await store.recover(
                        devotional, moduleId: moduleId, over: nil, openedAfter: openedAfter, since: since, after: error,
                        stopped: { refusal = $0 }, reserving: { _ in true }
                    )
                    DevotionalView.sayRecovery(saved, moduleName: moduleName, id: saved?.writing.id ?? devotional.id)
                    if let saved, let copy = try WritingStore.entry(saved.writing).toDevotional() { onSave(copy) }
                }
                dismiss()
            } catch PersonalWriteEnded.wiped {
                dismiss()
            } catch {
                saveFailure = switch refusal {
                case .readOnly: "“\(moduleName)” is read-only now, so it can’t take a new writing."
                case .moduleDeleted: "“\(moduleName)” was deleted here, so it can’t take a new writing."
                case .writingDeleted: "This writing was deleted on \(LibrarySyncPass.here)."
                case nil: error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Category Field

/// A writing's kind, chosen from the suggestions and the kinds the library
/// already holds, or named by the writer under Custom. The list comes first:
/// picking is the usual case, and a text field here hid it behind the keyboard.
struct DevotionalCategoryField: View {
    @Binding var category: String

    @State private var offered = LampWritingCategory.suggestions
    @State private var isNamingCustom = false
    @State private var customName = ""

    private var shownName: String {
        category.isEmpty ? "None" : category
    }

    var body: some View {
        Menu {
            ForEach(offered, id: \.self) { kind in
                let name = LampWritingCategory.displayName(kind) ?? kind
                Button {
                    category = name
                } label: {
                    if LampWritingCategory.foldedKey(kind) == LampWritingCategory.foldedKey(category) {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
            Divider()
            Button("Custom\u{2026}") {
                customName = category
                isNamingCustom = true
            }
            Button("None") { category = "" }
        } label: {
            HStack {
                // A menu tints its label, relative styles included.
                Text("Category")
                    .foregroundStyle(Color.primary)
                Spacer()
                Text(shownName)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Category")
        .accessibilityValue(shownName)
        .alert("Custom Category", isPresented: $isNamingCustom) {
            TextField("Category", text: $customName)
            Button("Cancel", role: .cancel) {}
            Button("OK") {
                category = customName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        .task {
            // Every writing's category in the library, so read off the main
            // actor; the suggestions show meanwhile.
            let used = (try? await WritingStore.shared.usedCategories()) ?? []
            offered = LampWritingCategory.offered(forLibraryHolding: used)
        }
    }
}

// MARK: - Preview

#Preview {
    DevotionalPickerView(isFullScreen: true)
}

private extension View {
    func writingOpenAlert(_ message: Binding<String?>) -> some View {
        alert("Open Error", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

/// The writing list's filtered writings and what they were filtered from,
/// kept across renders.
@MainActor
private final class FilteredWritingsMemo {
    private var key: String?
    private var value: [Devotional] = []

    func result(for key: String) -> [Devotional]? {
        self.key == key ? value : nil
    }

    func store(_ value: [Devotional], for key: String) {
        self.key = key
        self.value = value
    }
}

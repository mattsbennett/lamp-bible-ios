import LampCore
import LampModuleKit
import LampPresentationUI
import SwiftUI
import UniformTypeIdentifiers

/// The decks this device can show.
///
/// Decks are authored in Slide Studio on a Mac; this is a reader. Sync mirrors
/// published decks onto the device, and a `.lampdeck` opened from Files, Mail,
/// or AirDrop is kept alongside them. A synced deck deleted here is deleted on
/// every device.
struct DeckLibraryView: View {
    var inSheet = true

    @Environment(\.dismiss) private var dismiss

    @State private var entries: [PresentationDeckEntry] = []
    /// The same decks as core lists them for the Mac's Presentations section,
    /// so a search, filter and sort leave the same decks on both.
    @State private var shelf = LampPresentationShelf(decks: [])
    @State private var query = ""
    @State private var filter: LampPresentationShelf.Filter = .all
    @AppStorage("deckLibrary.sort") private var sort: LampPresentationShelf.Sort = .recent
    @State private var loadGeneration = 0
    @State private var isImporting = false
    @State private var showingRemote = false
    @State private var problem: DeckProblem?
    @State private var deleting: DeckDeletion?
    @State private var pendingDeckID: String?
    /// The slide to open the deck at, from its outline.
    @State private var pendingSlideIndex = 0
    /// Each synced deck's videos and clips, by deck, read with the list.
    @State private var largeFiles: [String: DeckLargeFiles] = [:]
    @AppStorage(PresentationDeckStorage.downloadsLargeFilesKey) private var downloadsAllLargeFiles = false

    static let deckContentType: UTType = UTType("com.neus.lamp-bible.presentation-deck")
        ?? UTType(filenameExtension: "lampdeck", conformingTo: .json)
        ?? .json

    var body: some View {
        if inSheet {
            NavigationStack { library }
        } else {
            library
        }
    }

    private var library: some View {
        Group {
            if entries.isEmpty {
                // Pulled, as the list is, to fetch the first deck.
                emptyState
                    .scrollableForPull()
                    .refreshableBySync { await reload() }
            } else {
                deckList
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !entries.isEmpty { LampShelfSearch(text: $query, prompt: "Decks and writings") }
        }
        .lampScreenHeader("Decks", close: inSheet ? { dismiss() } : nil) {
            Button("Presentation Remote", systemImage: "av.remote") { showingRemote = true }
            if entries.count > 1 {
                Picker("Sort By", selection: $sort) {
                    ForEach(LampPresentationShelf.Sort.allCases) { sort in
                        Text(sort.rawValue).tag(sort)
                    }
                }
                .pickerStyle(.menu)
            }
            Button("Import Deck", systemImage: "square.and.arrow.down") { isImporting = true }
        }
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        // Full screen: the remote is the one thing in use while presenting.
        .fullScreenCover(isPresented: $showingRemote) {
            PresentationRemoteView()
        }
        .task {
            await reload()
            await finishDeletions()
        }
        .onReceive(NotificationCenter.default.publisher(for: .presentationDecksDidChange)) { _ in
            Task { await reload() }
        }
        // A writing renamed or deleted on another device, which the cards
        // show; a pass already running when the list was pulled ends here.
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            guard LibraryModulesChange.types(in: notification).contains(.devotional) else { return }
            Task { await reload() }
        }
        // A sync can rename a writing without touching any deck, and the
        // cards show and search their writings' titles.
        .onReceive(SyncCoordinator.shared.$syncState.dropFirst()) { state in
            if case .idle = state { Task { await reload() } }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [Self.deckContentType]
        ) { result in
            handleImport(result)
        }
        .alert(
            problem?.title ?? "",
            isPresented: Binding(
                get: { problem != nil },
                set: { if !$0 { problem = nil } }
            )
        ) {
            Button("OK", role: .cancel) { problem = nil }
        } message: {
            Text(problem?.message ?? "")
        }
    }

    // MARK: - List

    /// Each deck as its title slide, large enough to recognise, the way a
    /// presentation app shows its documents; a deck's other slides follow in
    /// a strip, so the card says what is inside before it is opened.
    private var deckList: some View {
        let entriesByID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = shelf.shown(filter: filter, sort: sort, query: query)
            .compactMap { deck in entriesByID[deck.id].map { (deck: deck, entry: $0) } }
        return List {
            filterChips
                .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 8, trailing: 20))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if shown.isEmpty {
                noMatches
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            ForEach(shown, id: \.entry.id) { deck, entry in
                Button {
                    pendingSlideIndex = 0
                    pendingDeckID = entry.id
                } label: {
                    DeckLibraryCard(
                        entry: entry,
                        listed: deck,
                        videosLeftOnServer: largeFiles[entry.id]?.isMissing == true
                    )
                }
                .buttonStyle(DeckCardButtonStyle())
                .contextMenu {
                    // With every deck's downloading, there's nothing for one
                    // to ask.
                    if !downloadsAllLargeFiles, let files = largeFiles[entry.id] {
                        largeFilesMenu(entry, files)
                        Divider()
                    }
                    if entry.origin == .synced {
                        Button("Delete Deck", systemImage: "trash", role: .destructive) {
                            askToDelete(entry, writingTitle: deck.writingTitle)
                        }
                    }
                }
                // No full swipe: a synced deck goes from every device.
                .swipeActions(edge: .trailing, allowsFullSwipe: entry.origin == .imported) {
                    if entry.origin == .imported {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            remove(entry)
                        }
                    } else {
                        // Red, but not the destructive role: the list takes
                        // that row out at the tap, and the question with it.
                        Button("Delete", systemImage: "trash") {
                            askToDelete(entry, writingTitle: deck.writingTitle)
                        }
                        .tint(.red)
                    }
                }
                .confirmationDialog(
                    deleting?.wording.title ?? "",
                    isPresented: Binding(
                        get: { deleting?.deckID == entry.id },
                        set: { if !$0, deleting?.deckID == entry.id { deleting = nil } }
                    ),
                    titleVisibility: .visible,
                    presenting: deleting
                ) { deletion in
                    Button(deletion.wording.button, role: .destructive) { delete(deletion) }
                } message: { deletion in
                    Text(deletion.wording.message)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 12, trailing: 20))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

                // A short library has room to say what is in a deck, in words
                // that can be read, and to open it at any of them.
                if shown.count <= 2, entry.visibleSlides.count > 1 {
                    DeckOutline(entry: entry) { index in
                        pendingSlideIndex = index
                        pendingDeckID = entry.id
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 12, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
            }

            libraryFooter
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 24, trailing: 20))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Pulling asks the library for decks other devices changed. A pass
        // this starts reloads the list as it ends; read here only when one
        // was already running, none could run, or there's no sync.
        .refreshable {
            let sync = SyncCoordinator.shared
            guard sync.settings.backend != .none else { return await reload() }
            do { try await sync.syncAll(waiting: false) } catch { await reload() }
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { pendingDeckID != nil },
                set: { if !$0 { pendingDeckID = nil } }
            )
        ) {
            if let entry = entries.first(where: { $0.id == pendingDeckID }) {
                DeckViewerView(entry: entry, startingAt: pendingSlideIndex)
            }
        }
    }

    /// All, From Writing and Standalone, each with how many decks it shows for
    /// the search as it stands, wrapping chip by chip at large text sizes.
    private var filterChips: some View {
        WrappingHStack(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach(LampPresentationShelf.Filter.allCases) { option in
                DeckFilterChip(
                    title: option.rawValue,
                    count: shelf.count(of: option, query: query),
                    isSelected: filter == option
                ) {
                    filter = option
                }
            }
        }
    }

    /// Nothing the search or filter leaves, said in the list so the chips
    /// above stay to change it.
    @ViewBuilder
    private var noMatches: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            ContentUnavailableView.search(text: trimmed)
        } else {
            ContentUnavailableView(
                filter == .fromWriting ? "No Decks from Writing" : "No Standalone Decks",
                systemImage: "rectangle.on.rectangle",
                description: Text(
                    filter == .fromWriting
                        ? "Decks built from a writing in Slide Studio appear here."
                        : "Decks not built from a writing appear here."
                )
            )
        }
    }

    /// Where decks come from, under the list as well as in the empty state:
    /// this is a reader, and the way to add to it is not otherwise visible.
    private var libraryFooter: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "macbook.and.iphone")
                .font(.body)
                .foregroundStyle(LampTheme.caption)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 10) {
                Text("Decks from Slide Studio on your Mac appear here after sync, or open a .lampdeck file.")
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
                // A quiet button: the accent is the play key's.
                Button {
                    isImporting = true
                } label: {
                    Label("Import a Deck…", systemImage: "square.and.arrow.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .label))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(LampTheme.tileFill, in: Capsule())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LampTheme.card, in: RoundedRectangle(cornerRadius: LampTheme.Radius.card, style: .continuous))
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Slide Decks", systemImage: "rectangle.on.rectangle")
        } description: {
            Text(
                """
                Decks built in Slide Studio on a Mac appear here once sync runs. \
                You can also open a .lampdeck file from Files, Mail, or AirDrop.
                """
            )
        } actions: {
            Button("Import Deck", systemImage: "square.and.arrow.down") {
                isImporting = true
            }
            .buttonStyle(.borderedProminent)
        }
    }

    /// A deck's videos and clips: download them for this deck, or delete
    /// this device's copies.
    @ViewBuilder
    private func largeFilesMenu(_ entry: PresentationDeckEntry, _ files: DeckLargeFiles) -> some View {
        Toggle("Download Videos", systemImage: "arrow.down.circle", isOn: Binding(
            get: { files.isDownloading },
            set: { downloads in
                PresentationDeckStorage.shared.setDownloadsLargeFiles(downloads, forDeck: entry.id)
                largeFiles[entry.id]?.isDownloading = downloads
                // Fetched by the next pull: one now, or after the one running.
                if downloads {
                    PresentationDeckSync.resetRetry()
                    SyncCoordinator.shared.syncAfterChange()
                }
            }
        ))
        if files.heldBytes > 0 {
            Button(role: .destructive) {
                // Off the main actor: the prune reads every deck.
                Task {
                    let failure = await Task.detached(priority: .userInitiated) {
                        do {
                            try PresentationDeckStorage.shared.removeDownloadedLargeFiles(forDeck: entry.id)
                            // Wherever iCloud kept copies, whatever syncs now.
                            if let icloud = ICloudModuleStorage.shared.libraryEndpoint() {
                                PresentationDeckSync.evictUnwantedICloudCopies(root: icloud.store.root)
                            }
                            return nil as String?
                        } catch {
                            return error.localizedDescription
                        }
                    }.value
                    if let failure { problem = .unavailable(failure) }
                }
            } label: {
                Label(
                    "Remove Downloaded Videos (\(files.heldBytes.formatted(.byteCount(style: .file))))",
                    systemImage: "trash"
                )
            }
        }
    }

    // MARK: - Actions

    /// The question is about the copy shown and the server chosen now, and
    /// the answer is carried out only if both still hold. A deck that can't be
    /// deleted here says so in place of the question.
    private func askToDelete(_ entry: PresentationDeckEntry, writingTitle: String?) {
        if let refusal = DeckProblem.refusal(toDelete: entry.id, titled: entry.title) {
            problem = refusal
            return
        }
        Task {
            do {
                let source = try await SyncCoordinator.shared.chosenSource()
                let asked = DeckDeletion(
                    deckID: entry.id, title: entry.title, savedAt: entry.modifiedAt, source: source,
                    wording: DeckDeletionWording(
                        deck: entry.title, isFromWriting: entry.linkedWritingID != nil, writing: writingTitle,
                        isSynced: source != nil, device: UIDevice.current.kindName
                    )
                )
                if asked.isAboutOne(of: entries) { deleting = asked }
                else { problem = .notDeleted(entry.title, DeckDeletionStopped.deckChanged) }
            } catch {
                problem = .notDeleted(entry.title, error)
            }
        }
    }

    private func delete(_ deletion: DeckDeletion) {
        Task {
            let result = await deletion.carryOut { try await SyncCoordinator.shared.chosenSource() }
            switch result {
            case .success(let ended):
                // The poll sends it too, should this pass not run.
                if deletion.source != nil { SyncCoordinator.shared.syncAfterChange() }
                problem = .unfinished(deletion.title, ended, device: UIDevice.current.kindName)
            case .failure(let error):
                problem = .notDeleted(deletion.title, error)
            }
            await reload()
        }
    }

    /// Carries out what was recorded before the app last closed, so a deck
    /// already deleted isn't listed. The list is told, as other screens are.
    private func finishDeletions() async {
        guard let source = try? await SyncCoordinator.shared.chosenSource() else { return }
        await Task.detached(priority: .userInitiated) {
            _ = PresentationDeckStorage.shared.finishDeletions(mirroring: source)
        }.value
    }

    @concurrent nonisolated static func listing(
        _ decks: PresentationDeckStorage, store: WritingStore
    ) async -> (entries: [PresentationDeckEntry], titles: WritingStore.Titles?) {
        let titles = try? await store.titles()
        // Unable to read the writings, list every deck rather than hide one.
        let entries = titles.map { names in decks.listedEntries { names[$0] != nil } } ?? decks.entries()
        return (entries, titles)
    }

    /// Reads and decodes every deck file, so off the main actor, as the
    /// writing views already read the decks. A read that a later one
    /// overtakes drops its result, so a removed deck can't come back.
    private func reload() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let (loaded, listed, large) = await Task.detached(priority: .userInitiated) {
            let decks = PresentationDeckStorage.shared
            let (entries, titles) = await Self.listing(decks, store: .shared)
            // Dated by the file date the listing already read.
            let shelf = LampPresentationShelf(decks: entries.map { entry in
                LampPresentationShelf.Deck(entry.deck, modified: entry.modifiedAt ?? .distantPast) {
                    titles?[$0]
                }
            })
            // Which synced decks have videos or clips, whether they're asked
            // for, and how much of them is here, for the decks' menus.
            // Every stored synced deck, as the prune weighs them, shown or not.
            let synced = entries.filter { $0.origin == .synced }
            let stored = decks.revisions(in: decks.syncedStore).map(\.deck)
            // How many decks keep each file, counted once for the library.
            // A copy of one made in Files keeps its own too.
            let wantedBy = Dictionary(stored.map { ($0.id, decks.wantedSyncedAssets(of: [$0])) }, uniquingKeysWith: { $0.union($1) })
            let keepers = wantedBy.values.reduce(into: [String: Int]()) { counts, names in
                for name in names { counts[name, default: 0] += 1 }
            }
            let large = synced.reduce(into: [String: DeckLargeFiles]()) { large, entry in
                let names = LampPresentationLargeAssets.largeNames(in: [entry.deck])
                guard !names.isEmpty else { return }
                let held = decks.heldLargeFiles(of: entry)
                // What removing would free: not a file another deck keeps.
                let own = wantedBy[entry.id] ?? []
                let keptByOthers: (String) -> Bool = { name in
                    (keepers[name] ?? 0) - (own.contains(name) ? 1 : 0) > 0
                }
                large[entry.id] = DeckLargeFiles(
                    isDownloading: decks.decksDownloadingLarge.contains(entry.id),
                    heldBytes: held.filter { !keptByOthers($0.name) }.reduce(0) { $0 + $1.bytes },
                    isMissing: held.count < names.count
                )
            }
            return (entries, shelf, large)
        }.value
        guard generation == loadGeneration else { return }
        entries = loaded
        shelf = listed
        largeFiles = large
        // Dropped, or it would ask by itself should the same copy return.
        if let deleting, !deleting.isAboutOne(of: loaded) { self.deleting = nil }
        if let pendingDeckID, !entries.contains(where: { $0.id == pendingDeckID }) {
            self.pendingDeckID = nil
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        _ = try PresentationDeckStorage.shared.importDeck(from: url)
                    }.value
                    await reload()
                } catch {
                    problem = .unavailable(error.localizedDescription)
                }
            }
        case .failure(let error):
            problem = .unavailable(error.localizedDescription)
        }
    }

    private func remove(_ entry: PresentationDeckEntry) {
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PresentationDeckStorage.shared.removeImportedDeck(id: entry.id) }
            }.value
            if case .failure(let error) = result { problem = .notDeleted(entry.title, error) }
            await reload()
        }
    }
}

struct DeckProblem: Equatable {
    let title: String
    let message: String

    static func unavailable(_ message: String) -> Self { .init(title: "Deck Unavailable", message: message) }
    static func notDeleted(_ deck: String, _ error: any Error) -> Self {
        let message = switch error as? DeckDeletionStopped {
        case .deckChanged: "“\(deck)” was changed while you were deciding. Look at it again before you delete it."
        case .serverChanged: "Your sync settings changed while you were deciding, so nothing was deleted. Try again."
        case nil: error.localizedDescription
        }
        return .init(title: "Couldn’t Delete “\(deck)”", message: message)
    }

    /// Why this deck can't be deleted here, where that's known unasked.
    static func refusal(toDelete id: String, titled title: String) -> Self? {
        guard !LampPresentationDeckSync.mirrorCanDelete(id) else { return nil }
        return .notDeleted(title, LampPresentationDeckSync.MirrorDeletionRefusal.unsupportedID)
    }

    /// What a deletion that went ahead left behind, if anything.
    static func unfinished(_ deck: String, _ ended: PresentationDeckStorage.SyncedDeletion, device: String) -> Self? {
        switch ended {
        case .done: nil
        case .removalPending: .init(
            title: "“\(deck)” Will Be Removed Later",
            message: "Your other devices delete it when they sync. Lamp couldn’t remove it from this \(device) yet, and will try again."
        )
        case .openedCopyStays(let reason): .init(
            title: "“\(deck)” Is Still on This \(device)",
            message: "The synced deck was removed, but not the copy opened on this \(device). \(reason)"
        )
        }
    }
}

/// What changed between the question and the answer. Nothing was deleted.
enum DeckDeletionStopped: Error {
    case deckChanged, serverChanged
}

/// A synced deck someone asked to delete: the copy shown, by the date it was
/// saved, and the server it's deleted from, or nil with sync off.
struct DeckDeletion: Sendable {
    let deckID: String
    let title: String
    let savedAt: Date?
    let source: String?
    let wording: DeckDeletionWording

    /// Whether that copy is still the one listed.
    func isAboutOne(of entries: [PresentationDeckEntry]) -> Bool {
        entries.contains { $0.origin == .synced && $0.id == deckID && $0.modifiedAt == savedAt }
    }

    /// Deletes it, if `chosenSource` still answers the server it was about.
    @MainActor
    func carryOut(
        in decks: PresentationDeckStorage = .shared, chosenSource: @MainActor () async throws -> String?
    ) async -> Result<PresentationDeckStorage.SyncedDeletion, any Error> {
        do {
            guard LampExactID.same(try await chosenSource(), source) else { throw DeckDeletionStopped.serverChanged }
        } catch { return .failure(error) }
        // Off the main actor: it reads every deck and can wait on iCloud.
        return await Task.detached(priority: .userInitiated) {
            Result { try decks.deleteSyncedDeck(id: deckID, savedAt: savedAt, source: source) }
        }.value
    }
}

/// What someone is asked before a synced deck is deleted.
struct DeckDeletionWording: Equatable, Sendable {
    let title: String
    let button: String
    let message: String

    init(deck: String, isFromWriting: Bool, writing: String?, isSynced: Bool, device: String) {
        guard isSynced else {
            title = "Remove “\(deck)”?"
            // At the largest text, a longer button, or a single long word, gets a
            // narrow popover that cuts the message off.
            button = "Remove It"
            message = "Sync is off, so it’s only removed from this \(device). It comes back if sync is turned on again."
            return
        }
        title = "Delete “\(deck)”?"
        button = "Delete Deck"
        var message = "It’s deleted on your other devices too. This can’t be undone."
        if isFromWriting {
            let name = writing?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            message += name.isEmpty ? " The writing it was made from is kept."
                : " The writing it was made from, “\(name)”, is kept."
        }
        self.message = message
    }
}

/// A synced deck's videos and clips on this device.
private struct DeckLargeFiles {
    /// Asked for for this deck alone.
    var isDownloading: Bool
    /// What this device holds of them that no other deck keeps.
    var heldBytes: Int64
    /// Some aren't here, whether or not they've been asked for.
    var isMissing: Bool
}

/// A card's press: it settles a little under the finger.
private struct DeckCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// A filter, and how many decks it shows. Chosen, it is filled and outlined
/// in the accent strongly enough to read in dark, as the Mac's are.
private struct DeckFilterChip: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? Color(uiColor: .label) : LampTheme.caption)
            }
            .font(.subheadline.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(Color(uiColor: .label))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            // Unchosen, a card on the page's ground, as the deck cards are:
            // the tile fill all but vanished against it.
            .background(
                isSelected ? Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16) : LampTheme.card,
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(isSelected ? Color.accentColor.opacity(0.85) : LampTheme.hairline)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(count == 1 ? "1 deck" : "\(count) decks")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct DeckLibraryCard: View {
    let entry: PresentationDeckEntry
    let listed: LampPresentationShelf.Deck
    /// Some of its videos and clips aren't on this device, so those slides
    /// show their pictures instead.
    var videosLeftOnServer = false

    var body: some View {
        let slides = entry.visibleSlides
        let store = PresentationDeckStorage.shared.store(for: entry)
        VStack(alignment: .leading, spacing: 0) {
            if let first = slides.first {
                // Framed inside the card rather than bled to its edges, and
                // never dimmed in dark: a dimmed cover reads as washed out.
                // A picture its canvas drew once and kept, as the slide list
                // shows its slides, so scrolling the library lays out no
                // slide.
                LampSlidePicture(slide: first, deck: entry.deck, store: store)
                    .clipShape(RoundedRectangle(cornerRadius: LampTheme.Radius.card, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: LampTheme.Radius.card, style: .continuous)
                            .strokeBorder(LampTheme.hairline)
                    }
                    .padding([.horizontal, .top], 10)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.deck.title)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        // The writing it was built from, under its title.
                        if let writingTitle = listed.writingTitle {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "pencil.line")
                                    .font(.footnote)
                                    .accessibilityHidden(true)
                                Text(writingTitle)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                        }
                        // One line of words, so it wraps rather than clips.
                        Text(detailLine)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(LampTheme.caption)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.accentColor, in: Circle())
                        .accessibilityHidden(true)
                }

            }
            .padding(16)
        }
        .background(LampTheme.card, in: RoundedRectangle(cornerRadius: LampTheme.Radius.panel, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: LampTheme.Radius.panel, style: .continuous)
                .strokeBorder(LampTheme.rule.opacity(0.6))
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the deck")
    }

    /// Its slides, when its file last changed, and whether it was opened here.
    private var detailLine: String {
        let count = entry.visibleSlides.count
        var parts = [count == 1 ? "1 slide" : "\(count) slides"]
        if listed.modified != .distantPast {
            parts.append(listed.modified.formatted(.relative(presentation: .named)))
        }
        if entry.origin == .imported {
            parts.append("On this device")
        }
        if videosLeftOnServer {
            parts.append("Videos not downloaded")
        }
        return parts.joined(separator: " · ")
    }
}

/// The slides after the title slide (which the card above already shows), by
/// title, numbered, each opening the deck there, and how many more follow.
private struct DeckOutline: View {
    let entry: PresentationDeckEntry
    let open: (Int) -> Void

    private static let shown = 5

    var body: some View {
        let slides = entry.visibleSlides
        VStack(alignment: .leading, spacing: 0) {
            Text("In This Deck")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(uiColor: .secondaryLabel))
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 6)
            let listed = Array(slides.enumerated().dropFirst().prefix(Self.shown))
            ForEach(listed, id: \.offset) { index, slide in
                Button {
                    open(index)
                } label: {
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(LampTheme.caption)
                            .frame(width: 22, alignment: .trailing)
                        Text(slide.displayTitle)
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .label))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(LampTheme.caption)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Slide \(index + 1), \(slide.displayTitle)")
                .accessibilityHint("Opens the deck at this slide")
                if index != listed.last?.offset {
                    Divider().padding(.leading, 50)
                }
            }
            if slides.count > Self.shown + 1 {
                Text("and \(slides.count - Self.shown - 1) more")
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
                    .padding(.leading, 50)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
            } else {
                Spacer().frame(height: 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LampTheme.card, in: RoundedRectangle(cornerRadius: LampTheme.Radius.card, style: .continuous))
    }
}

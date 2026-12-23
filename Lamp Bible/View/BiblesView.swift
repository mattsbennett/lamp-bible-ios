import LampCore
import LampModuleKit
import SwiftUI

struct PhoneBibles {
    let shelf: LampBibleShelf
    struct Choice {
        let translation: TranslationModule
        let counts: [Int: Int]
    }
    private let choices: [LampExactID: Choice]

    @concurrent func info(for id: LampExactID, database: TranslationDatabase = .shared) async -> DisplayModule? {
        guard let choice = choices[id] else { return nil }
        return DisplayModule(translation: choice.translation, database: database)
    }

    @concurrent static func load(
        database supplied: TranslationDatabase? = nil, hidden: String? = nil, storefront: String? = nil
    ) async throws -> Self {
        let database = supplied ?? .shared
        let stored = hidden ?? UserDatabase.shared.getSettings().hiddenTranslations
        let hiddenIDs = Set(database.held(Array(LampModuleSelection.identifiers(in: stored))).map(LampExactID.init))
        let held = try database.getAllTranslations()
        let translations = held.filter { !hiddenIDs.contains(LampExactID($0.id)) }
        var choices: [LampExactID: Choice] = [:]
        let modules = translations.map { translation in
            let id = LampExactID(translation.id)
            let counts = database.chapterCounts(translationId: translation.id)
            choices[id] = Choice(translation: translation, counts: counts)
            return LampInstalledModule(
                id: translation.id, kind: .translation, name: translation.name,
                abbreviation: translation.abbreviation, language: translation.language,
                isBundled: translation.isBundled, tagsStrongs: translation.features?.strongs == true, coveredBooks: counts
            )
        }
        let offered = LampOfferedModule.all.filter { $0.isOffered(inStorefront: storefront) }
        let shelf = LampBibleShelf(
            modules, offering: offered,
            heldIDs: held.map(\.id) + offered.filter(database.mayHold).map(\.id)
        )
        return Self(shelf: shelf, choices: choices)
    }

    /// `choosing` hears what the window's next reader shows, waiting for no
    /// other. A reader already open takes the choice itself.
    @MainActor func open(
        _ id: LampExactID, at verse: Int, in navigator: AppNavigator,
        choosing: (ReaderView.SceneTranslation) -> Void
    ) {
        guard let choice = choices[id] else { return }
        if case .passage = navigator.path.first {
            navigator.pendingBible = choice
            PhoneLibraryPlaces.open(.reader, in: navigator)
            return
        }
        let book = verse / 1_000_000
        let chapter = verse / 1_000 % 1_000
        let place = LampTranslationCoverage.landing(book: book, chapter: chapter, chapterCounts: choice.counts)
        let destination: Int
        if let place, place.book != book || place.chapter != chapter {
            destination = place.book * 1_000_000 + place.chapter * 1_000 + 1
        } else {
            destination = verse
        }
        choosing(.init(shown: choice.translation.id))
        navigator.open(.passage(.init(verseID: destination, translationID: id)))
    }
}

struct BiblesView: View {
    @Environment(AppNavigator.self) private var navigator
    @SceneStorage("readerCurrentVerseId") private var verse = 1_001_001
    @SceneStorage("readerTranslationId") private var shown = ""
    @SceneStorage("readerWaitingTranslationId") private var waiting = ""
    @State private var revision = 0
    @State private var storefront: String?
    @State private var loaded: PhoneBibles?
    @State private var failed = false
    @State private var infoID: LampExactID?
    @State private var info: DisplayModule?

    var body: some View {
        ZStack {
            if let loaded {
                if loaded.shelf.sections.isEmpty && loaded.shelf.offers.isEmpty {
                    ContentUnavailableView("No Bibles", systemImage: LampLibraryPlace.bibles.systemImage,
                                           description: Text("Add a translation in Modules or show a hidden one in Settings › Translations & Lexicons."))
                } else {
                    List {
                        ForEach(loaded.shelf.sections) { section in
                            Section(section.title) {
                                ForEach(section.rows) { row in
                                    Button {
                                        loaded.open(row.id, at: verse, in: navigator) {
                                            shown = $0.shown
                                            waiting = $0.waiting
                                        }
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(row.abbreviation ?? row.moduleID).font(.headline)
                                                Text(row.name)
                                                if let coverage = row.coverageLine {
                                                    Text(coverage).font(.subheadline).foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer()
                                            if row.tagsStrongs { StrongsBadge() }
                                        }
                                        .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("lamp.bibles." + row.moduleID)
                                    .contextMenu {
                                        Button("Get Info", systemImage: "info.circle") { infoID = row.id }
                                    }
                                }
                            }
                        }
                        if !loaded.shelf.offers.isEmpty {
                            Section("Available to Download") {
                                ForEach(loaded.shelf.offers) { module in
                                    OfferedModuleRow(download: .of(module))
                                }
                            }
                        }
                    }
                }
            } else if failed {
                Button("Retry Loading Bibles") { reload() }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        .lampScreenBar {
            LampScreenHeader {
                LampHeaderTitle(LampLibraryPlace.bibles.displayName)
            } actions: { EmptyView() }
        }
        .task(id: infoID) {
            guard let infoID else { return }
            let module = await loaded?.info(for: infoID)
            guard !Task.isCancelled, self.infoID == infoID else { return }
            self.infoID = nil
            info = module
        }
        .sheet(item: $info) { ModuleInfoSheet(module: $0) }
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in reload() }
        // Asked beside the list, which never waits for the App Store.
        .task {
            storefront = await AppStorefront.countryCode()
            if storefront != nil { reload() }
        }
        .task(id: revision) {
            let request = revision
            let result = try? await PhoneBibles.load(storefront: storefront)
            guard !Task.isCancelled, request == revision else { return }
            loaded = result
            failed = result == nil
        }
    }

    private func reload() {
        failed = false
        revision &+= 1
    }
}

import LampCore
import LampModuleKit
import SwiftUI

struct PhoneBibles {
    let shelf: LampBibleShelf
    let info: [LampExactID: DisplayModule]
    private let books: [LampExactID: [Int: Int]]

    @concurrent static func load(database supplied: TranslationDatabase? = nil, hidden: String? = nil) async throws -> Self {
        let database = supplied ?? .shared
        let stored = hidden ?? UserDatabase.shared.getSettings().hiddenTranslations
        let hiddenIDs = Set(database.held(Array(LampModuleSelection.identifiers(in: stored))).map(LampExactID.init))
        let translations = try database.getAllTranslations().filter { !hiddenIDs.contains(LampExactID($0.id)) }
        var info: [LampExactID: DisplayModule] = [:]
        var books: [LampExactID: [Int: Int]] = [:]
        let modules = translations.map { translation in
            let id = LampExactID(translation.id)
            let display = DisplayModule(translation: translation, database: database)
            let counts = database.chapterCounts(translationId: translation.id)
            info[id] = display
            books[id] = counts
            return LampInstalledModule(
                id: translation.id, kind: .translation, name: translation.name,
                abbreviation: translation.abbreviation, language: translation.language,
                isBundled: display.isBundled, tagsStrongs: display.isStrongsTagged, coveredBooks: counts
            )
        }
        return Self(shelf: LampBibleShelf(modules), info: info, books: books)
    }

    @MainActor func open(_ id: LampExactID, at verse: Int, in navigator: AppNavigator) {
        guard let counts = books[id] else { return }
        let destination: Int
        if counts[verse / 1_000_000] == nil, let first = counts.keys.min() {
            destination = first * 1_000_000 + 1_001
        } else {
            destination = verse
        }
        navigator.open(.passage(.init(verseID: destination, translationID: id)))
    }
}

struct BiblesView: View {
    @Environment(AppNavigator.self) private var navigator
    @SceneStorage("readerCurrentVerseId") private var verse = 1_001_001
    @State private var revision = 0
    @State private var loaded: PhoneBibles?
    @State private var failed = false
    @State private var info: DisplayModule?

    var body: some View {
        ZStack {
            if let loaded {
                if loaded.shelf.sections.isEmpty {
                    ContentUnavailableView("No Bibles", systemImage: LampLibraryPlace.bibles.systemImage,
                                           description: Text("Add a translation in Modules or show a hidden one in Settings › Translations & Lexicons."))
                } else {
                    List(loaded.shelf.sections) { section in
                        Section(section.title) {
                            ForEach(section.rows) { row in
                                Button {
                                    loaded.open(row.id, at: verse, in: navigator)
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
                                    Button("Get Info", systemImage: "info.circle") { info = loaded.info[row.id] }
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
        .sheet(item: $info) { ModuleInfoSheet(module: $0) }
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in reload() }
        .task(id: revision) {
            let request = revision
            let result = try? await PhoneBibles.load()
            guard !Task.isCancelled, request == revision else { return }
            loaded = result
            failed = result == nil
        }
    }

    private func reload() {
        loaded = nil
        failed = false
        revision &+= 1
    }
}

import LampCore
import LampModuleKit
import SwiftUI

struct PhoneCommentaries {
    let shelf: LampCommentaryShelf
    let info: [LampExactID: DisplayModule]

    @concurrent static func load(
        database: ModuleDatabase? = nil, includeBundle: Bool = true
    ) async throws -> Self {
        var volumes: [Volume] = []
        if includeBundle {
            let bundled = BundledModuleDatabase.shared
            let headers = try bundled.getAllBundledCommentaryModules()
            volumes = headers.isEmpty ? [] : try bundled.read { db in
                try headers.map {
                    try Task.checkCancellation()
                    return try Volume($0, in: db, bundled: true)
                }
            }
        }
        let installed = try (database ?? .shared).commentaries.shelfModules()
        volumes += installed.sorted { $0.module.name.localizedStandardCompare($1.module.name) == .orderedAscending }
        let modules = volumes.map(\.module)
        return Self(shelf: LampCommentaryShelf(modules),
                    info: Dictionary(volumes.map { ($0.info.exactID, $0.info) }, uniquingKeysWith: { first, _ in first }))
    }

    struct Selection: Identifiable {
        let row: LampCommentaryShelf.Row
        let introduction: Bool
        let lockToModule: Bool
        let id = UUID()

        init(row: LampCommentaryShelf.Row, in shelf: LampCommentaryShelf, introduction: Bool = false) {
            self.row = row
            self.introduction = introduction
            if let series = row.series {
                // A series can ship both as one file and as individual volumes.
                let books = Set(row.books)
                lockToModule = shelf.sections.contains { section in
                    section.rows.contains {
                        $0.id != row.id && LampExactID.same($0.series, series) && !books.isDisjoint(with: $0.books)
                    }
                }
            } else {
                lockToModule = true
            }
        }

        @MainActor func open(
            at verse: Int, translation: String, in navigator: AppNavigator, pane: PhoneStudyPane,
            user: UserDatabase? = nil
        ) async throws {
            let current = verse / 1_000_000
            let book = row.openingBook(current: current, introduction: introduction) ?? current
            guard book > 0, book <= (Int.max - 1_001) / 1_000_000 else { throw CocoaError(.fileReadCorruptFile) }
            let replacement = introduction ? nil : try await prepare(book, translation, user: user)
            try Task.checkCancellation()
            guard navigator.path.last == .commentaries else { return }
            if introduction {
                navigator.present(.commentary(.frontMatter(.init(moduleID: row.moduleID, bookNumber: book, sectionID: nil))))
                return
            }
            if let series = row.series {
                try await saveDefault(series, user: user)
                try Task.checkCancellation()
                guard navigator.path.last == .commentaries else { return }
            }
            pane.showCommentary(self)
            if case .passage = navigator.path.first, book == current, replacement == nil {
                PhoneLibraryPlaces.open(.reader, in: navigator)
            } else {
                let target = book == current ? verse : book * 1_000_000 + 1_001
                navigator.open(.passage(.init(verseID: target, translationID: replacement.map(LampExactID.init))))
            }
        }
    }

    @concurrent private static func prepare(
        _ book: Int, _ translation: String, user supplied: UserDatabase?
    ) async throws -> String? {
        let user = supplied ?? .shared
        let settings = user.getSettings()
        let current = translation.isEmpty ? settings.readerTranslation : translation
        let database = TranslationDatabase.shared
        var replacement: String?
        if database.covers(book, translationId: current) == false {
            let hidden = settings.hiddenTranslationIDs
            let candidates = try database.getAllTranslations().filter { !hidden.contains($0.id) }
            let language = try database.getTranslation(id: current)?.language
            replacement = LampTranslationCoverage.alternative(
                having: book, near: language, among: candidates, language: \.language,
                covers: { database.covers(book, translationId: $0.id) == true }
            )?.id
        }
        return replacement
    }

    @concurrent private static func saveDefault(_ series: String, user: UserDatabase?) async throws {
        try Task.checkCancellation()
        try (user ?? .shared).updateSettingsIfChanged { $0.defaultCommentarySeries = series }
    }
}

struct CommentariesView: View {
    @Environment(AppNavigator.self) private var navigator
    @SceneStorage("readerCurrentVerseId") private var verse = 1_001_001
    @SceneStorage("readerTranslationId") private var translation = ""
    @State private var revision = 0
    @State private var loaded: PhoneCommentaries?
    @State private var failed = false
    @State private var selection: PhoneCommentaries.Selection?
    @State private var info: DisplayModule?
    @State private var openFailed = false

    var body: some View {
        ZStack {
            if let loaded {
                if loaded.shelf.sections.isEmpty {
                    ContentUnavailableView("No Commentaries",
                                           systemImage: LampLibraryPlace.commentaries.systemImage)
                } else {
                    List(loaded.shelf.sections) { section in
                        Section(section.title) {
                            ForEach(section.rows) { row in
                                Button {
                                    selection = .init(row: row, in: loaded.shelf)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.abbreviation ?? row.moduleID).font(.headline)
                                        Text(row.name)
                                        if let coverage = row.coverageLine {
                                            Text(coverage).font(.subheadline).foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("lamp.commentaries." + row.moduleID)
                                .contextMenu {
                                    if row.hasFrontMatter {
                                        Button("Read Introduction", systemImage: "book") {
                                            selection = .init(row: row, in: loaded.shelf, introduction: true)
                                        }
                                        Divider()
                                    }
                                    Button("Get Info", systemImage: "info.circle") { info = loaded.info[row.id] }
                                }
                            }
                        }
                    }
                    .disabled(selection != nil)
                }
            } else if failed {
                Button("Retry Loading Commentaries") { reload() }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        .lampScreenBar {
            LampScreenHeader {
                LampHeaderTitle(LampLibraryPlace.commentaries.displayName).minimumScaleFactor(0.75)
            } actions: { EmptyView() }
        }
        .sheet(item: $info) { ModuleInfoSheet(module: $0) }
        .alert("Couldn’t Open Commentary", isPresented: $openFailed) { Button("OK", role: .cancel) {} }
        .task(id: selection?.id) {
            guard let selection else { return }
            do {
                try await selection.open(at: verse, translation: translation, in: navigator, pane: .shared)
            } catch {
                if !Task.isCancelled { openFailed = true }
            }
            if self.selection?.id == selection.id { self.selection = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) {
            if LibraryModulesChange.types(in: $0).contains(.commentary) { reload() }
        }
        .task(id: revision) {
            let request = revision
            let result = try? await PhoneCommentaries.load()
            guard !Task.isCancelled, request == revision else { return }
            loaded = result
            failed = result == nil
        }
    }

    private func reload() {
        selection = nil
        failed = false
        revision &+= 1
    }
}

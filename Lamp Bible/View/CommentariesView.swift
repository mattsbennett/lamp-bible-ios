import LampCore
import LampModuleKit
import SwiftUI

struct PhoneCommentaries {
    let shelf: LampCommentaryShelf
    let allHidden: Bool
    let info: [LampExactID: DisplayModule]

    @concurrent static func load(
        database: ModuleDatabase? = nil, includeBundle: Bool = true, hiddenIDs: Set<String>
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
        let shelf = LampCommentaryShelf(modules, hiddenIDs: hiddenIDs)
        let allHidden = shelf.sections.isEmpty && !LampCommentaryShelf.choices(modules).isEmpty
        return Self(shelf: shelf, allHidden: allHidden,
                    info: Dictionary(volumes.map { ($0.info.exactID, $0.info) }, uniquingKeysWith: { first, _ in first }))
    }

    struct Selection: Identifiable {
        let row: LampCommentaryShelf.Row
        var introduction = false
        let id = UUID()

        @MainActor func open(
            at verse: Int, translation: String, in navigator: AppNavigator, pane: PhoneStudyPane,
            user: UserDatabase? = nil
        ) async throws {
            let current = verse / 1_000_000
            let book = row.openingBook(current: current, introduction: introduction) ?? current
            let preferred = introduction ? nil : row.series ?? row.name
            guard book > 0, book <= (Int.max - 1_001) / 1_000_000 else { throw CocoaError(.fileReadCorruptFile) }
            let replacement = try await prepare(book, translation, preferred, user: user)
            try Task.checkCancellation()
            guard navigator.path.last == .commentaries else { return }
            let target = book == current ? verse : book * 1_000_000 + 1_001
            pane.showCommentary(row)
            navigator.open(.passage(.init(verseID: target, translationID: replacement.map(LampExactID.init))))
            if introduction {
                navigator.present(.commentary(.frontMatter(.init(moduleID: row.moduleID, bookNumber: book, sectionID: nil))))
            }
        }
    }

    @concurrent private static func prepare(
        _ book: Int, _ translation: String, _ preferred: String?, user supplied: UserDatabase?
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
        try Task.checkCancellation()
        if let preferred {
            try user.updateSettingsIfChanged { $0.defaultCommentarySeries = preferred }
        }
        return replacement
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
                    ContentUnavailableView(loaded.allHidden ? "All Commentaries Hidden" : "No Commentaries",
                                           systemImage: LampLibraryPlace.commentaries.systemImage)
                } else {
                    List(loaded.shelf.sections) { section in
                        Section(section.title) {
                            ForEach(section.rows) { row in
                                Button {
                                    selection = .init(row: row)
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
                                            selection = .init(row: row, introduction: true)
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
            var defaults = UserDefaults.standard
            #if DEBUG && targetEnvironment(simulator)
            if StudyUITestLibrary.current != nil { defaults = StudyUITestLibrary.preferences }
            #endif
            let hidden = Set(defaults.stringArray(forKey: "modules.hiddenIDs") ?? [])
            let result = try? await PhoneCommentaries.load(hiddenIDs: hidden)
            guard !Task.isCancelled, request == revision else { return }
            loaded = result
            failed = result == nil
        }
    }

    private func reload() {
        selection = nil
        loaded = nil
        failed = false
        revision &+= 1
    }
}

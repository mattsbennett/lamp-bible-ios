import LampCore
import LampModuleKit
import SwiftUI
import UniformTypeIdentifiers

struct QuizLibraryItem: Identifiable, Sendable {
    let module: QuizModule
    let bundled: Bool
    var id: LampExactID { LampExactID(module.id) }
    var reads: QuizReads { bundled ? .bundled : ModuleDatabase.shared.quizzes }

    @concurrent static func load(database: ModuleDatabase? = nil, includeBundle: Bool = true) async throws -> [Self] {
        let bundled = includeBundle ? try QuizReads.bundled.getAllQuizModules() : []
        let installed = try (database ?? .shared).quizzes.getAllQuizModules()
        return merge(bundled: bundled, installed: installed)
    }

    static func merge(bundled: [QuizModule], installed: [QuizModule]) -> [Self] {
        // The library sheet reads days and questions from the source shown here.
        let installedIDs = Set(installed.map { LampExactID($0.id) })
        let rows = bundled.filter { !installedIDs.contains(LampExactID($0.id)) }
            .map { Self(module: $0, bundled: true) }
            + installed.map { Self(module: $0, bundled: false) }
        return rows.sorted {
            $0.module.name.localizedStandardCompare($1.module.name) == .orderedAscending
        }
    }
}

@MainActor @Observable
final class QuizLibrary {
    private(set) var rows: [QuizLibraryItem]?
    private(set) var failed = false
    private var generation = 0
    private let database: ModuleDatabase?
    private let includeBundle: Bool

    init(database: ModuleDatabase? = nil, includeBundle: Bool = true) {
        self.database = database
        self.includeBundle = includeBundle
    }

    func reload() async {
        generation &+= 1
        let request = generation
        failed = false
        do {
            let loaded = try await QuizLibraryItem.load(database: database, includeBundle: includeBundle)
            guard request == generation, !Task.isCancelled else { return }
            rows = loaded
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            failed = true
        }
    }

    func install(_ document: ModuleDocument) async throws {
        try await ModuleSyncManager.forPass(in: database ?? .shared).importDocument(document)
        await reload()
    }
}

struct QuizLibraryView: View {
    #if DEBUG && targetEnvironment(simulator)
    @State private var library = QuizLibrary(includeBundle: StudyUITestLibrary.current == nil
        || !ProcessInfo.processInfo.arguments.contains("-lamp-empty-quizzes"))
    #else
    @State private var library = QuizLibrary()
    #endif
    @State private var showingImporter = false
    @State private var importing = false
    @State private var pending: ModuleDocument?
    @State private var duplicateName = ""
    @State private var importError: String?
    @State private var selection: QuizLibraryItem?
    @State private var revision = 0

    var body: some View {
        ZStack {
            if library.failed {
                ContentUnavailableView {
                    Label("Couldn’t Load Quizzes", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again") { revision &+= 1 }
                }
            } else if let rows = library.rows {
                if rows.isEmpty {
                    ContentUnavailableView {
                        Label("No Quizzes Yet", systemImage: LampLibraryPlace.quizzes.systemImage)
                    } description: {
                        Text("Import a .lamp quiz file to answer questions about each day’s reading.")
                    } actions: {
                        Button("Import Quiz…", action: importQuiz).buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("lamp.quizzes.empty.import")
                    }
                } else {
                    List(rows) { row in
                        Button { selection = row } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.module.name).font(.headline)
                                if let detail = row.module.description, !detail.isEmpty {
                                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                                }
                                if row.bundled {
                                    Text("Included with Lamp").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                ProgressView("Loading Quizzes…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        .lampScreenHeader("Quizzes") {
            Button("Import Quiz…", systemImage: "square.and.arrow.down", action: importQuiz)
        }
        .lampSheet(item: $selection) { QuizLibrarySheet(item: $0) }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { change in
            if LibraryModulesChange.types(in: change).contains(.quiz) { revision &+= 1 }
        }
        .task(id: revision) { await library.reload() }
        .disabled(importing)
        .overlay { if importing { ProgressView("Importing Quiz…") } }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.lampFile]) { result in
            let since = ModuleDatabase.shared.personalWrites.count
            Task {
                importing = true
                defer { importing = false }
                do {
                    let document = try await ModuleSyncManager.readDocument(at: result.get(), since: since)
                    guard document.type == .quiz else {
                        importError = "Choose a .lamp quiz file."
                        return
                    }
                    if let name = await ModuleSyncManager.shared.existingModuleName(of: document) {
                        duplicateName = name
                        pending = document
                    } else {
                        try await library.install(document)
                    }
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
        .alert("Module Already Exists", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { document in
            Button("Overwrite", role: .destructive) {
                Task {
                    importing = true
                    defer { importing = false }
                    do { try await library.install(document) }
                    catch { importError = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("“\(duplicateName)” is already installed. Overwrite it?")
        }
        .alert("Couldn’t Import Quiz", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(importError ?? "")
        }
    }

    private func importQuiz() {
        showingImporter = true
    }
}

private struct QuizLibrarySheet: View {
    let item: QuizLibraryItem
    @State private var days: [Int]?
    @State private var day = 1

    var body: some View {
        ZStack {
            if let days {
                if days.isEmpty {
                    ContentUnavailableView("No Questions Available", systemImage: LampLibraryPlace.quizzes.systemImage)
                } else {
                    QuizSheetView(quizModule: item.module, day: day, readingDescription: item.module.name,
                                  scope: .library(days: days, selection: $day, bundled: item.bundled))
                        .id(day)
                }
            } else {
                ProgressView()
            }
        }
        .task {
            let available = await Task.detached { [item] in
                (try? item.reads.getQuizDays(moduleId: item.module.id)) ?? []
            }.value
            guard !Task.isCancelled else { return }
            let today = LampPlanCalendar.dayNumber(for: Date())
            day = available.contains(today) ? today : available.first ?? 1
            days = available
        }
    }
}

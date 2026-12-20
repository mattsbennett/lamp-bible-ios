import LampCore
import LampModuleKit
import SwiftUI

struct QuizLibraryItem: Identifiable, Sendable {
    struct ID: Hashable {
        let module: LampExactID
        let bundled: Bool
    }

    let module: QuizModule
    let bundled: Bool
    var id: ID { ID(module: LampExactID(module.id), bundled: bundled) }
    var reads: QuizReads { bundled ? .bundled : ModuleDatabase.shared.quizzes }

    @concurrent static func load(database: ModuleDatabase? = nil, includeBundle: Bool = true) async throws -> [Self] {
        let bundled = includeBundle ? try QuizReads.bundled.getAllQuizModules() : []
        let installed = try (database ?? .shared).quizzes.getAllQuizModules()
        let rows = bundled.map { Self(module: $0, bundled: true) }
            + installed.map { Self(module: $0, bundled: false) }
        return rows.sorted {
            $0.module.name.localizedStandardCompare($1.module.name) == .orderedAscending
        }
    }
}

struct QuizLibraryView: View {
    @Environment(AppNavigator.self) private var navigator
    @State private var rows: [QuizLibraryItem]?
    @State private var selection: QuizLibraryItem?
    @State private var revision = 0
    @State private var failed = false

    var body: some View {
        ZStack {
            if failed {
                ContentUnavailableView {
                    Label("Couldn’t Load Quizzes", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again") { revision &+= 1 }
                }
            } else if let rows {
                if rows.isEmpty {
                    ContentUnavailableView {
                        Label("No Quizzes Yet", systemImage: LampLibraryPlace.quizzes.systemImage)
                    } description: {
                        Text("Import a .lamp quiz file to answer questions about each day’s reading.")
                    } actions: {
                        Button("Import Quiz…", action: importQuiz).buttonStyle(.borderedProminent)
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
        .lampScreenHeader("Quizzes") {
            Button("Import Quiz…", systemImage: "square.and.arrow.down", action: importQuiz)
        }
        .sheet(item: $selection) { QuizLibrarySheet(item: $0) }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { change in
            if LibraryModulesChange.types(in: change).contains(.quiz) { revision &+= 1 }
        }
        .task(id: revision) {
            failed = false
            do {
                #if DEBUG && targetEnvironment(simulator)
                let includeBundle = StudyUITestLibrary.current == nil
                    || !ProcessInfo.processInfo.arguments.contains("-lamp-empty-quizzes")
                #else
                let includeBundle = true
                #endif
                let loaded = try await QuizLibraryItem.load(includeBundle: includeBundle)
                guard !Task.isCancelled else { return }
                rows = loaded
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }

    private func importQuiz() {
        navigator.open(.modules(.importModule))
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

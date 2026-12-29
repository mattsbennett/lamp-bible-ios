import LampCore
import LampModuleKit
import SwiftUI

extension Notification {
    func marksChanged(in database: ModuleDatabase) -> Bool {
        object as? ModuleDatabase === database
    }
}

extension LampNotesAndHighlights.Item {
    private var chapterNote: Bool {
        kind == .note && LampBibleReferenceFormatter.components(of: reference).verse == 0
    }

    var referenceLabel: String {
        if chapterNote {
            let place = LampBibleReferenceFormatter.components(of: reference)
            return "\(LampBibleReferenceFormatter.bookName(place.book)) \(place.chapter)"
        }
        return LampBibleReferenceFormatter.describeRange(from: reference, to: endReference)
    }

    @MainActor func open(
        in navigator: AppNavigator, pane: PhoneStudyPane,
        resolve: (String) async -> String? = PhoneNotesAndHighlights.heldTranslation
    ) async {
        var passage = AppNavigator.Passage(verseID: chapterNote ? reference + 1 : reference)
        if kind == .note {
            let personal = !isInstalled && LampExactID.same(moduleID, LampPersonalModule.notes.id)
            passage.notesModule = LampExactID(personal ? LampSyncLocalDeletion.notesCollectionID : moduleID)
            pane.showNotes()
        } else if let translationID {
            let held = await resolve(translationID)
            guard !Task.isCancelled else { return }
            passage.translationID = held.map { LampExactID($0) }
        }
        navigator.open(.passage(passage))
    }
}

enum PhoneNotesAndHighlights {
    typealias Query = LampNotesAndHighlights

    @concurrent static func heldTranslation(_ id: String) async -> String? {
        TranslationDatabase.shared.held([id]).first
    }

    @concurrent static func read(_ query: Query, after cursor: Query.Cursor?, limit: Int) async throws -> Query.Page {
        try await read(query, after: cursor, limit: limit, in: .shared)
    }

    @concurrent static func read(
        _ query: Query, after cursor: Query.Cursor?, limit: Int, in database: ModuleDatabase
    ) async throws -> Query.Page {
        // Before highlights have moved, the list has none of them.
        let ready = (try? database.requireClaimed(.highlights)) != nil
        let page = try await page(ready ? query : withoutHighlights(query), after: cursor, limit: limit,
                                  notesClaimed: database.isClaimed(.notes), highlightsClaimed: true) { part, after, size in
            try await database.phone.library.notesAndHighlights(part, after: after, limit: size)
        } local: { part, after, size in
            try database.read { try part.page(in: $0, after: after, limit: size) }
        }
        let missing = page.items.filter { $0.kind == .highlight && $0.excerpt.isEmpty }
        guard !missing.isEmpty else { return page }
        return try page.resolvingHighlights { translation, _ in
            try Task.checkCancellation()
            let refs = Set(missing.filter { LampExactID.same($0.translationID, translation) }.map(\.reference))
            guard !refs.isEmpty else { return [:] }
            return (try? TranslationDatabase.shared.getVerseTexts(translationId: translation, refs: refs)) ?? [:]
        }
    }

    /// The same list with no highlights in it.
    private static func withoutHighlights(_ query: Query) -> Query {
        var notes = query
        // No note has a colour, so a list of highlights alone comes back empty.
        if query.kind == .highlight { notes.color = query.color ?? "" }
        notes.kind = .note
        return notes
    }

    static func page(
        _ query: Query, after cursor: Query.Cursor?, limit: Int, notesClaimed: Bool, highlightsClaimed: Bool,
        library: (Query, Query.Cursor?, Int) async throws -> Query.Page,
        local: (Query, Query.Cursor?, Int) throws -> Query.Page
    ) async throws -> Query.Page {
        if notesClaimed == highlightsClaimed {
            if notesClaimed { return try await library(query, cursor, limit) }
            return try local(query, cursor, limit)
        }
        var notes = query
        notes.kind = .note
        var marks = query
        marks.kind = .highlight
        let claimed = notesClaimed ? notes : marks
        let unclaimed = notesClaimed ? marks : notes
        if query.kind == unclaimed.kind { return try local(query, cursor, limit) }
        let first = try await library(claimed, cursor, limit)
        if query.kind == claimed.kind { return first }
        return try first.merging(local(unclaimed, cursor, limit))
    }
}

@MainActor @Observable
final class NotesAndHighlightsList {
    typealias Query = LampNotesAndHighlights

    var query = Query() {
        didSet {
            guard query != oldValue else { return }
            if query.text != oldValue.text { pendingSearch = true }
            listedIDs.removeAll()
            reload()
        }
    }
    private(set) var request = 0
    struct Row: Identifiable, Sendable {
        let item: Query.Item
        let prose: String
        var id: Query.ID { item.id }

        @concurrent static func prepare(_ items: [Query.Item]) async throws -> [Row] {
            try items.map { item in
                try Task.checkCancellation()
                guard item.kind == .note, let markdown = try? AttributedString(
                    markdown: item.excerpt, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                ) else { return Row(item: item, prose: item.excerpt) }
                return Row(item: item, prose: String(markdown.characters))
            }
        }
    }

    private(set) var items: [Row]?
    private(set) var displayedSearch = ""
    private(set) var next: Query.Cursor?
    private(set) var failure: String?
    @ObservationIgnored private var listedIDs = Set<Query.ID>()
    private var pendingSearch = false
    private var appending = false
    private let limit: Int
    private let debounce: @MainActor () async throws -> Void

    init(limit: Int = 50, debounce: @escaping @MainActor () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(250))
    }) {
        self.debounce = debounce
        self.limit = limit
    }

    private var completed: Int?

    func changed(_ kinds: Set<ModuleType>) {
        guard !kinds.isDisjoint(with: [.notes, .highlights]) else { return }
        reload()
    }

    func reload() {
        next = nil
        appending = false
        failure = nil
        request += 1
    }

    // The list owns the read so scrolling the progress row away doesn't cancel it.
    func reachedEnd(at cursor: Query.Cursor) {
        guard cursor == next, !appending else { return }
        appending = true
        request += 1
    }

    func load(read: (Query, Query.Cursor?, Int) async throws -> Query.Page) async {
        guard completed != request else { return }
        let ticket = request
        do {
            if pendingSearch {
                try await debounce()
                guard !Task.isCancelled, request == ticket else { return }
                pendingSearch = false
            }
            if appending, let next {
                let page = try await read(query, next, limit)
                guard !Task.isCancelled, request == ticket else { return }
                let prepared = try await Row.prepare(page.items)
                guard !Task.isCancelled, request == ticket else { return }
                completed = ticket
                items?.append(contentsOf: prepared.filter { listedIDs.insert($0.id).inserted })
                self.next = page.next
                appending = false
                return
            }

            // Keep the existing rows in place until the whole visible range is fresh.
            var rows: [Row] = []
            var cursor: Query.Cursor?
            let target = listedIDs.isEmpty ? limit : listedIDs.count
            var seen = Set<Query.ID>()
            repeat {
                let page = try await read(query, cursor, min(500, target - rows.count))
                guard !Task.isCancelled, request == ticket else { return }
                let fresh = page.items.filter { seen.insert($0.id).inserted }
                rows.append(contentsOf: try await Row.prepare(fresh))
                guard !Task.isCancelled, request == ticket else { return }
                cursor = page.next
            } while rows.count < target && cursor != nil
            completed = ticket
            displayedSearch = query.text
            items = rows
            listedIDs = seen
            next = cursor
        } catch {
            guard !Task.isCancelled, request == ticket else { return }
            next = nil
            appending = false
            failure = error.localizedDescription
        }
    }
}

struct NotesAndHighlightsView: View {
    @Environment(AppNavigator.self) private var navigator
    @State private var list = NotesAndHighlightsList()
    @State private var selection: LampNotesAndHighlights.Item?
    private let place = LampLibraryPlace.notesAndHighlights

    var body: some View {
        @Bindable var list = list
        VStack(spacing: 0) {
            LampShelfSearch(text: $list.query.text, prompt: "Search notes")
                .disabled(list.query.kind == .highlight || list.query.color != nil)
            Picker("Show", selection: Binding(
                get: { list.query.kind },
                set: { kind in
                    var query = list.query
                    if kind == .note { query.color = nil }
                    if kind == .highlight { query.text = "" }
                    query.kind = kind
                    list.query = query
                }
            )) {
                Text("All").tag(LampNotesAndHighlights.Kind?.none)
                Text("Notes").tag(LampNotesAndHighlights.Kind.note)
                Text("Highlights").tag(LampNotesAndHighlights.Kind.highlight)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.bottom, 8)
            if list.query.order == .dateChanged {
                Text("Sorted by Date Changed")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.bottom, 4)
            }
            if let hex = list.query.color {
                Button("Clear \(HighlightColor(hex: hex).name) Filter", systemImage: "xmark.circle") {
                    list.query.color = nil
                }
                .font(.caption)
                .padding(.bottom, 4)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        .lampScreenBar {
            LampScreenHeader {
                LampHeaderTitle(place.displayName).minimumScaleFactor(0.75)
            } actions: {
                LampHeaderMore { options }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) {
            list.changed(LibraryModulesChange.types(in: $0))
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalMarksChanged)
            .filter { $0.marksChanged(in: ModuleDatabase.shared) }
            .receive(on: RunLoop.main)) { _ in
            list.reload()
        }
        .task(id: selection?.id) {
            guard let selection else { return }
            await selection.open(in: navigator, pane: .shared)
        }
        .task(id: list.request) { await list.load(read: PhoneNotesAndHighlights.read) }
    }

    @ViewBuilder private var options: some View {
        @Bindable var list = list
        Picker("Sort by", selection: $list.query.order) {
            Text("Bible Order").tag(LampNotesAndHighlights.Order.canonical)
            Text("Date Changed").tag(LampNotesAndHighlights.Order.dateChanged)
        }
        Picker("Highlight Color", selection: $list.query.color) {
            Text("All Colors").tag(String?.none)
            ForEach(LampHighlightPalette.all, id: \.hex) { entry in
                Text(entry.name).tag(entry.hex)
            }
        }
        .disabled(list.query.kind == .note || !list.query.text.isEmpty)
    }

    @ViewBuilder private var content: some View {
        if let failure = list.failure {
            ContentUnavailableView {
                Label("Couldn’t Load Notes & Highlights", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("Try Again") { list.reload() }
            }
        } else if let items = list.items {
            if items.isEmpty {
                if list.query.kind != nil || list.query.color != nil || !list.query.text.isEmpty {
                    ContentUnavailableView {
                        Label("No Matches", systemImage: "magnifyingglass")
                    } actions: {
                        Button("Clear Filters") { list.query = .init(order: list.query.order) }
                    }
                } else {
                    ContentUnavailableView(
                        "No Notes or Highlights", systemImage: place.systemImage,
                        description: Text("In Reader, choose a verse to add a note or select words to highlight them.")
                    )
                }
            } else {
                List {
                    ForEach(items) { row in
                        let item = row.item
                        Button { selection = item } label: {
                            NoteOrHighlightRow(item: item, prose: row.prose, search: list.displayedSearch)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(item.kind == .note ? "lamp.marks.note" : "lamp.marks.highlight")
                    }
                    if let cursor = list.next {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .task(id: cursor) { list.reachedEnd(at: cursor) }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        } else {
            ProgressView()
        }
    }
}

private struct NoteOrHighlightRow: View {
    let item: LampNotesAndHighlights.Item
    let prose: String
    let search: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let hex = item.color {
                let swatch = HighlightColor(hex: hex)
                Circle().fill(swatch.color)
                    .overlay(Circle().stroke(.secondary, lineWidth: 0.5))
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("\(swatch.name) highlight")
            } else {
                Image(systemName: "note.text").foregroundStyle(.secondary)
                    .frame(width: 18).accessibilityLabel("Note")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.referenceLabel)
                    .font(.headline).foregroundStyle(Color.lampLink)
                excerpt.lineLimit(2)
                HStack {
                    Text(item.moduleName).lineLimit(1)
                    Spacer()
                    if let date = item.lastModified {
                        Text(date, format: .dateTime.month(.abbreviated).day().year())
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var excerpt: Text {
        if item.kind == .highlight {
            return Text(item.excerpt.isEmpty ? "Verse text unavailable" : item.excerpt)
        }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, let range = prose.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
        else { return Text(verbatim: prose) }
        return Text(prose[..<range.lowerBound]) + Text.findMatch(prose[range]) + Text(prose[range.upperBound...])
    }
}

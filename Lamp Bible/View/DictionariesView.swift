import LampCore
import LampModuleKit
import SwiftUI

struct DictionariesView: View {
    typealias Scope = LampDictionaryShelf.Scope
    var place: DictionaryArticlePlace?
    var selection: DictionaryEntrySelection? = nil
    var close: (() -> Void)?
    @Environment(AppNavigator.self) private var navigator
    @AppStorage("dictionaries.scope") private var stored: String?
    @AppStorage("dictionaries.article") private var lastArticle = ""
    @State private var catalog: PhoneDictionaryCatalog?
    @State private var revision = 0
    @State private var failed = false
    @State private var title: String?
    /// Back already leads to the list an entry was opened from.
    @State private var listIsBeneath = false

    private func scope(in catalog: PhoneDictionaryCatalog) -> Scope {
        // A fresh install opens the first lexicon. All remains selectable
        // even when the user has no Bible dictionaries yet.
        let preferred = Scope(stored: stored ?? "")
        if let place, preferred != .allDictionaries || catalog.shelf.lexicons.contains(where: { $0.id == place.moduleID }) {
            return .source(place.moduleID)
        }
        if stored == "" { return .allDictionaries }
        return catalog.shelf.resolved(preferred) ?? .allDictionaries
    }

    var body: some View {
        ZStack {
            if let place {
                LinkedReferenceSheet { reader in
                    DictionaryArticleSheet(
                        root: .article(place), translationID: reader, readerTranslationID: reader,
                        onNavigateToVerse: { navigator.open(.passage(.init(verseID: $0, translationID: LampExactID(reader)))) },
                        screenNavigator: navigator, selection: selection,
                        onTitle: { title = $0 }, opensBooksInSheet: close != nil
                    )
                }
                .id(revision)
            } else if let catalog {
                let scope = scope(in: catalog)
                DictionaryIndexView(catalog: catalog, scope: scope, lastArticle: lastArticle) { entry, selection in
                    lastArticle = entry.link.placeURL?.absoluteString ?? ""
                    navigator.open(.dictionaryEntry(entry, selection: selection))
                }
                .id(scope)
            } else if failed {
                ContentUnavailableView {
                    Label("Couldn’t Read Dictionaries", systemImage: "character.book.closed")
                } actions: {
                    Button("Retry") { refresh() }
                }
            } else {
                ProgressView()
            }
        }
        .lampScreenBar {
            LampScreenHeader(close: close) {
                if let catalog {
                    sourceMenu(catalog)
                } else {
                    LampHeaderTitle(title ?? "Dictionaries & Lexicons")
                }
            } actions: {
                if place != nil && !listIsBeneath {
                    Button { navigator.open(.dictionaries) } label: {
                        Text("A–Z").font(.headline)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .modifier(HeaderGlass(shape: Circle()))
                    .accessibilityLabel("Browse Entries")
                    .accessibilityIdentifier("lamp.dictionary.browse")
                }
            }
        }
        .onAppear { listIsBeneath = close == nil && navigator.path.contains(.dictionaries) }
        .task(id: revision) {
            do {
                let result = try await PhoneDictionaryCatalog.load()
                guard !Task.isCancelled else { return }
                catalog = result
                if let current = selection?.place ?? place { lastArticle = current.link.placeURL?.absoluteString ?? "" }
                let selected = scope(in: result)
                if result.choices.contains(where: { $0.id == selected }), !LampExactID.same(stored, selected.stored) {
                    stored = selected.stored
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onChange(of: selection?.place) {
            if let current = selection?.place { lastArticle = current.link.placeURL?.absoluteString ?? "" }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notice in
            if Self.shouldRefresh(for: notice) { refresh() }
        }
    }

    nonisolated static func shouldRefresh(for notice: Notification) -> Bool {
        LibraryModulesChange.types(in: notice).contains(.dictionary)
    }

    private func refresh() {
        title = nil
        catalog = nil
        failed = false
        revision &+= 1
    }

    private func sourceMenu(_ catalog: PhoneDictionaryCatalog) -> some View {
        let scope = scope(in: catalog)
        let choices = catalog.choices
        let choice = choices.first { $0.id == scope }
        let label = choice?.title ?? "Dictionaries & Lexicons"
        return Menu {
            ForEach(choices.filter { $0.kind == nil }) {
                sourceButton($0, scope: scope)
                    .accessibilityIdentifier("lamp.dictionary.source.all")
            }
            if !catalog.shelf.dictionaries.isEmpty {
                Section("Bible Dictionaries") {
                    ForEach(choices.filter { $0.kind == .dictionary }) { sourceButton($0, scope: scope) }
                }
            }
            if !catalog.shelf.lexicons.isEmpty {
                Section("Lexicons") {
                    ForEach(choices.filter { $0.kind == .lexicon }) { sourceButton($0, scope: scope) }
                }
            }
        } label: {
            VStack(spacing: 0) {
                if let title { Text(title).font(.subheadline.bold()) }
                HStack(spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        Text(label).fixedSize(horizontal: true, vertical: false)
                        Text(choice?.abbreviation ?? label)
                    }
                    .font(title == nil ? .headline : .caption)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
            }
            .padding(.horizontal, 12).frame(height: 44)
            .contentShape(Capsule())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Source, \(label)")
    }

    private func sourceButton(_ item: PhoneDictionaryCatalog.Choice, scope: Scope) -> some View {
        Button {
            stored = item.id.stored
            if place != nil { navigator.open(.dictionaries) }
        } label: {
            if item.id == scope { Label(item.title, systemImage: "checkmark") }
            else { Text(item.title) }
        }
    }
}

private struct DictionaryGroup: Identifiable {
    struct Row: Identifiable {
        let title: String
        let words: [LampDictionaryIndex.Headword]
        var id: DictionaryArticlePlace {
            DictionaryArticlePlace(moduleID: words[0].moduleID, key: words[0].key)
        }
    }

    let id: Int
    let letter: String
    let block: LampDictionaryReader.EntryBlock?
    let startsBlock: Bool
    let rows: [Row]

    @concurrent static func groups(_ listing: PhoneDictionaryCatalog.Listing, filter: String) async throws -> [Self] {
        switch listing {
        case .dictionaries(let index):
            return try index.sections(matching: filter).enumerated().map { offset, section in
                let rows = try section.entries.map {
                    try Task.checkCancellation()
                    return Row(title: $0.title, words: $0.headwords)
                }
                return Self(id: offset, letter: section.id, block: nil, startsBlock: false, rows: rows)
            }
        case .lexicon(let list):
            let needle = LampDictionaryIndex.folded(filter)
            var previous: LampDictionaryReader.EntryBlock?
            return try list.sections.enumerated().compactMap { offset, section in
                let rows = try section.entries.compactMap { word -> Row? in
                    try Task.checkCancellation()
                    guard needle.isEmpty || LampDictionaryIndex.folded(word.key).contains(needle)
                        || LampDictionaryIndex.folded(word.title).contains(needle) else { return nil }
                    return Row(title: word.title, words: [word])
                }
                guard !rows.isEmpty else { return nil }
                defer { previous = section.block }
                return Self(id: offset, letter: section.letter, block: section.block,
                            startsBlock: previous != section.block, rows: rows)
            }
        }
    }
}

private struct DictionaryIndexView: View {
    let catalog: PhoneDictionaryCatalog
    let scope: LampDictionaryShelf.Scope
    let lastArticle: String
    let open: (DictionaryArticlePlace, DictionaryEntrySelection?) -> Void
    @State private var filter = ""
    @State private var submitted = false
    @State private var listing: PhoneDictionaryCatalog.Listing?
    @State private var groups: [DictionaryGroup]?
    @State private var results: [PhoneDictionaryCatalog.Match]?
    @State private var failed = false
    @State private var topGroup: Int?
    @State private var resume: Target?
    @FocusState private var focused: Bool

    private struct Query: Hashable {
        let filter: LampExactID
        let submitted: Bool
        let ready: Bool
    }

    private var query: Query { .init(filter: LampExactID(filter), submitted: submitted, ready: listing != nil) }
    private var choice: PhoneDictionaryCatalog.Choice? { catalog.choices.first { $0.id == scope } }
    private var isLexicon: Bool {
        if case .lexicon = listing { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            LampShelfSearch(text: $filter, prompt: "Search \(choice?.title ?? "Entries")")
                .focused($focused)
                .textInputAutocapitalization(.never)
                .onSubmit { submitted = !filter.isEmpty }
                .onChange(of: filter) { submitted = false }
            notices.font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            if !filter.isEmpty {
                let searchLabel = isLexicon ? "Search Definitions" : "Search Definitions and Articles"
                Button(submitted ? "Filter Entries" : searchLabel) {
                    focused = false
                    submitted.toggle()
                }
                .font(.subheadline).padding(.bottom, 6)
            }
            if scope == .allDictionaries && catalog.shelf.dictionaries.isEmpty {
                ContentUnavailableView("No Bible Dictionaries", systemImage: "character.book.closed",
                                       description: Text("Choose a lexicon from the title menu."))
            } else if failed {
                ContentUnavailableView("Couldn’t Read Entries", systemImage: "exclamationmark.triangle")
            } else if submitted, let results {
                if results.isEmpty { empty } else { matches(results) }
            } else if !submitted, let groups {
                if groups.isEmpty { empty } else { entries(groups) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            do {
                let value = try await catalog.listing(scope)
                guard !Task.isCancelled else { return }
                listing = value
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .task(id: query) { [query] in
            guard let listing, query == self.query, !Task.isCancelled else { return }
            failed = false
            results = nil
            do {
                if query.submitted {
                    let hits = try await catalog.search(query.filter.string, in: scope)
                    guard !Task.isCancelled, query == self.query else { return }
                    results = hits
                } else {
                    let matches = try await DictionaryGroup.groups(listing, filter: query.filter.string)
                    guard !Task.isCancelled, query == self.query else { return }
                    let target = query.filter.string.isEmpty ? await Self.target(for: lastArticle, in: matches) : nil
                    guard !Task.isCancelled, query == self.query else { return }
                    resume = target
                    groups = matches
                }
            } catch {
                if !Task.isCancelled, query == self.query { failed = true }
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if !catalog.unreadable.isEmpty || catalog.bundleUnavailable {
            Text("Couldn’t read " + (catalog.unreadable.map(\.string) + (catalog.bundleUnavailable ? ["bundled lexicons"] : [])).joined(separator: ", "))
        }
        if case .dictionaries(let index) = listing {
            if index.isTruncated { Text("Showing the first part of this index.") }
            if !index.unreadable.isEmpty { Text("Some dictionaries couldn’t be read.") }
        }
    }

    private var empty: some View {
        ContentUnavailableView("No Matching Entries", systemImage: "magnifyingglass")
    }

    private func matches(_ results: [PhoneDictionaryCatalog.Match]) -> some View {
        List {
            ForEach(results) { hit in
                Button {
                    if case .dictionaries(let index) = listing, let entry = index.entry(named: hit.title) {
                        open(hit.id, DictionaryEntrySelection(entry.headwords, opening: hit.id, sources: catalog.shelf.dictionaries))
                    } else {
                        open(hit.id, nil)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hit.source).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            if isLexicon { marked(hit.id.key.string).monospacedDigit() }
                            marked(hit.title).font(.headline)
                        }
                        .foregroundStyle(isLexicon ? Color.lampOriginalLanguage : Color.primary)
                        SearchResultRow.snippetText(fromMarked: hit.snippet, limit: 160).font(.subheadline)
                    }
                }
                .buttonStyle(.plain)
            }
            if results.count == 100 { Text("Showing the first 100 matches.").foregroundStyle(.secondary) }
        }
        .listStyle(.plain)
    }

    private func marked(_ text: String) -> Text {
        guard !filter.isEmpty, let range = text.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
        else { return Text(verbatim: text) }
        return Text(text[..<range.lowerBound]) + Text.findMatch(text[range]) + Text(text[range.upperBound...])
    }

    private struct Target: Hashable {
        let group: Int
        let place: DictionaryArticlePlace
    }

    @concurrent private static func target(for saved: String, in groups: [DictionaryGroup]) async -> Target? {
        guard let url = URL(string: saved), let link = LampApplicationLink(url: url),
              let place = DictionaryArticlePlace(link) else { return nil }
        for group in groups {
            if Task.isCancelled { return nil }
            if let row = group.rows.first(where: { row in
                row.words.contains { LampExactID($0.moduleID) == place.moduleID && LampExactID($0.key) == place.key }
            }) {
                return Target(group: group.id, place: row.id)
            }
        }
        return nil
    }

    private func entries(_ groups: [DictionaryGroup]) -> some View {
        let starts = groups.filter(\.startsBlock)
        let current = starts.last { $0.id <= (topGroup ?? 0) } ?? starts.first
        let letters = groups.filter { $0.block == current?.block }
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if starts.count > 1, let block = current?.block {
                    Menu {
                        ForEach(starts) { group in
                            if let range = group.block {
                                Button(range.title) { proxy.scrollTo(group.id, anchor: .top) }
                            }
                        }
                    } label: {
                        HStack {
                            Text(block.title).monospacedDigit()
                            Image(systemName: "chevron.down").font(.caption)
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(LampTheme.tileFill, in: Capsule())
                    }
                    .tint(.primary)
                    .accessibilityLabel("Number range, \(block.title)")
                }
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(groups) { group in
                                Section {
                                    ForEach(group.rows) { row in
                                        entry(row).id(Target(group: group.id, place: row.id))
                                    }
                                } header: {
                                    heading(group).id(group.id)
                                }
                            }
                        }
                        .scrollTargetLayout(isEnabled: starts.count > 1)
                    }
                    .onAppear {
                        if let resume { proxy.scrollTo(resume, anchor: .center) }
                    }
                    // The rows stay while a new filter is worked out, so the
                    // list starts again from its top as the filter changes:
                    // left where it was, a narrowed list opened partway down.
                    .onChange(of: query.filter.string) {
                        if let first = groups.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                    // Clearing the filter finds the entry last opened again.
                    .onChange(of: resume) {
                        if let resume { proxy.scrollTo(resume, anchor: .center) }
                    }
                    .scrollDismissesKeyboard(.immediately)
                    .onScrollTargetVisibilityChange(idType: Target.self, threshold: 0.01) { visible in
                        topGroup = visible.lazy.map(\.group).min()
                    }
                    if letters.count > 1 {
                        letterIndex(letters, proxy: proxy)
                    }
                }
            }
        }
    }

    private func heading(_ group: DictionaryGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if group.startsBlock, let block = group.block {
                Text(block.title).font(.headline).monospacedDigit()
            }
            Text(group.letter).font(.headline)
                .foregroundStyle(isLexicon ? Color.lampOriginalLanguage : Color.secondary)
        }
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, 20).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LampTheme.tileFill)
    }

    private func entry(_ row: DictionaryGroup.Row) -> some View {
        Button {
            open(row.id, DictionaryEntrySelection(row.words, opening: row.id, sources: catalog.shelf.dictionaries))
        } label: {
            HStack(spacing: 12) {
                if isLexicon {
                    marked(row.id.key.string).monospacedDigit().foregroundStyle(Color.lampOriginalLanguage)
                }
                marked(row.title)
                    .font(isLexicon ? .system(size: 20, design: .serif) : .body)
                    .foregroundStyle(isLexicon ? Color.lampOriginalLanguage : Color.primary)
                Spacer(minLength: 0)
                if row.words.count > 1 { Text("\(row.words.count)").foregroundStyle(.secondary) }
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
            }
            .lineLimit(1)
            .padding(.leading, 20).padding(.trailing, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("lamp.dictionary.entry.\(row.id.moduleID.string).\(row.id.key.string)")
    }

    private func letterIndex(_ letters: [DictionaryGroup], proxy: ScrollViewProxy) -> some View {
        GeometryReader { geometry in
            let slots = min(letters.count, max(2, Int(geometry.size.height / 15)))
            let step = min(23, geometry.size.height / CGFloat(slots))
            VStack(spacing: 0) {
                ForEach(0..<slots, id: \.self) { index in
                    let group = letters[index * (letters.count - 1) / (slots - 1)]
                    Button {
                        proxy.scrollTo(group.id, anchor: .top)
                    } label: {
                        Text(group.letter)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 32, height: step)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Jump to \(group.letter)")
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { value in
                guard step > 0 else { return }
                // Sliding reaches every heading even when only a sample fits.
                let fraction = value.location.y / (step * CGFloat(slots))
                let index = min(letters.count - 1, max(0, Int(fraction * CGFloat(letters.count))))
                proxy.scrollTo(letters[index].id, anchor: .top)
            })
            .foregroundStyle(isLexicon ? Color.lampOriginalLanguage : Color.lampLink)
            .frame(maxHeight: .infinity)
        }
        .frame(width: 32)
    }
}

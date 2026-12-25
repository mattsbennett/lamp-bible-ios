import SwiftUI
import UniformTypeIdentifiers
import LampCore
import LampModuleKit

struct BookLibraryView: View {
    /// How the shelf is divided: by genre, the bundle's catalog, or not at all.
    enum Grouping: String {
        case genre
        case none
    }

    @State private var books: [BookLibraryItem] = []
    @State private var genres: [LampBookGenre] = []
    @AppStorage("books.grouping") private var grouping: Grouping = .genre
    @State private var positions: [LampExactID: LampBookReadingPosition] = [:]
    @State private var sectionTitles: [LampExactID: String] = [:]
    @Environment(AppNavigator.self) private var navigator
    @State private var searchText = ""
    @State private var showingImporter = false
    @State private var isImporting = false
    @State private var alertMessage: String?
    @State private var showingDuplicateAlert = false
    @State private var duplicateBookName = ""
    /// A book file read and waiting on the overwrite question.
    @State private var pendingImport: ModuleDocument?
    @State private var pendingImportHasSecurityScope = false
    @State private var toast: LampToast?
    @State private var hasLoaded = false
    @State private var loadGeneration = 0
    @State private var positionsGeneration = 0
    /// Counts the reloads that changed the books or their genres, so the
    /// shelves can tell they need drawing again without comparing every book.
    @State private var shelfRevision = 0

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredBooks: [BookLibraryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return books }
        return books.filter { item in
            [item.book.title, item.book.subtitle, item.book.author, item.book.description]
                .compactMap { $0 }
                .contains { $0.localizedCaseInsensitiveContains(query) }
                || item.book.tags.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        Group {
            if !hasLoaded {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty {
                // In a scroll view, so the pull that fetches a book another
                // device added reaches it too.
                ContentUnavailableView {
                    Label("No Books Installed", systemImage: "books.vertical")
                } description: {
                    Text("Install a compiled .lamp book or its source JSON to begin reading.")
                } actions: {
                    Button("Import Book…") { showingImporter = true }
                        .buttonStyle(.borderedProminent)
                }
                .scrollableForPull()
                .refreshableBySync { await loadBooks() }
            } else if filteredBooks.isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .scrollableForPull()
                    .refreshableBySync { await loadBooks() }
            } else {
                // A shelf of covers, as a bookshop or Apple Books lays one out.
                ScrollView {
                    BookShelves(
                        revision: shelfRevision,
                        query: isSearching ? searchText : nil,
                        books: books,
                        found: isSearching ? filteredBooks : nil,
                        genres: genres,
                        grouping: grouping,
                        positions: positions,
                        sectionTitles: sectionTitles,
                        isImporting: isImporting,
                        onSelect: { navigator.open(.book(LampExactID($0.book.id))) },
                        onImport: { showingImporter = true }
                    )
                    .equatable()
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
                .refreshableBySync { await loadBooks() }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            LampShelfSearch(text: $searchText, prompt: "Title, author, or tag")
        }
        .lampScreenHeader("Books") {
            Picker("Group By", selection: $grouping) {
                Text("Genre").tag(Grouping.genre)
                Text("None").tag(Grouping.none)
            }
            .pickerStyle(.menu)
            .disabled(books.isEmpty)
            Button("Import Book", systemImage: "square.and.arrow.down") { showingImporter = true }
                .disabled(isImporting)
        }
        .overlay {
            if isImporting {
                ProgressView("Importing Book…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.lampFile, .json],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else {
                if case .failure(let error) = result { alertMessage = error.localizedDescription }
                return
            }
            prepareBookImport(from: url)
        }
        .alert("Book Already Exists", isPresented: $showingDuplicateAlert) {
            Button("Overwrite") {
                guard let document = pendingImport else { return }
                performBookImport(
                    document,
                    hasSecurityScope: pendingImportHasSecurityScope
                )
            }
            Button("Cancel", role: .cancel) {
                releasePendingImport()
            }
        } message: {
            Text("\"\(duplicateBookName)\" is already installed. Overwrite it?")
        }
        .alert("Books", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK") { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .lampToast($toast)
        .task { await loadBooks() }
        .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in
            Task { await loadBooks() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookReadingDidChange)) { _ in
            Task { await loadPositions() }
        }
        // A book added or removed on another device, taken in by a sync pass.
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            guard LibraryModulesChange.types(in: notification).contains(.book) else { return }
            Task { await loadBooks() }
        }
    }

    /// Reads the shelf off the main actor: every book row, with its
    /// footnote and media JSON, from both databases is too much to fetch
    /// while the screen slides in.
    private func loadBooks() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let (shown, shownGenres) = (books, genres)
        let (loaded, loadedGenres, changed) = await Task.detached(priority: .userInitiated) {
            var byID: [LampExactID: BookLibraryItem] = [:]
            if let bundled = try? BundledModuleDatabase.shared.getBookModules() {
                for book in bundled {
                    byID[LampExactID(book.id)] = BookLibraryItem(book: book, isBundled: true)
                }
            }
            if let installed = try? ModuleDatabase.shared.books.getBookModules() {
                for book in installed {
                    byID[LampExactID(book.id)] = BookLibraryItem(book: book, isBundled: false)
                }
            }
            // Two books of one title in the same order every read, or an
            // unchanged shelf would read as changed.
            let sorted = byID.values.sorted {
                let order = $0.book.title.localizedStandardCompare($1.book.title)
                return order == .orderedSame
                    ? $0.book.id.utf8.lexicographicallyPrecedes($1.book.id.utf8)
                    : order == .orderedAscending
            }
            let genres = BundledModuleDatabase.shared.bookGenres()
            // Compared here, off the main actor: a book's whole row, its
            // footnotes too, is compared.
            let changed = !BookLibraryItem.sameShelf(sorted, shown) || genres != shownGenres
            return (sorted, genres, changed)
        }.value
        // A read that a later one overtook would hide a book just imported.
        guard generation == loadGeneration else { return }
        // Only what changed: a sync pass's poll reloads the shelf every time
        // the user database is written, nearly always to the same books, and
        // setting them anew had the shelf laid out again under the reader's
        // finger, which threw the scroll thousands of points back up.
        if changed {
            books = loaded
            genres = loadedGenres
            shelfRevision &+= 1
        }
        if !hasLoaded { hasLoaded = true }
        await loadPositions()
    }

    private func loadPositions() async {
        positionsGeneration &+= 1
        let generation = positionsGeneration
        let shelf = loadGeneration
        let installed = Set(books.map(\.id))
        let saved = Dictionary(uniqueKeysWithValues: BookReadingState.store().positions().compactMap { id, position in
            installed.contains(LampExactID(id)) ? (LampExactID(id), position) : nil
        })
        let titles = await Task.detached(priority: .userInitiated) {
            let reads = ModuleDatabase.shared.books
            var titles: [LampExactID: String] = [:]
            for (id, position) in saved {
                titles[id] = (try? reads.getBookSectionTitle(id: position.sectionID, moduleId: id.string))
                    ?? (try? BundledModuleDatabase.shared.getBookSectionTitle(id: position.sectionID))
            }
            return titles
        }.value
        guard generation == positionsGeneration else { return }
        guard shelf == loadGeneration else { return }
        if saved != positions { positions = saved }
        if titles != sectionTitles { sectionTitles = titles }
    }

    private func prepareBookImport(from url: URL) {
        isImporting = true
        let since = ModuleDatabase.shared.personalWrites.count
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            do {
                // Read once, named by what it holds.
                let document = try await ModuleSyncManager.readDocument(at: url, since: since)
                guard document.type == .book else {
                    throw BookJSONImportError.notABook
                }
                if let existingName = await ModuleSyncManager.shared.existingModuleName(of: document) {
                    pendingImport = document
                    pendingImportHasSecurityScope = accessing
                    duplicateBookName = existingName
                    showingDuplicateAlert = true
                    isImporting = false
                    return
                }
                let media = try await ModuleSyncManager.shared.importDocument(document)
                let name = await ModuleSyncManager.shared.existingModuleName(of: document)
                if accessing { url.stopAccessingSecurityScopedResource() }
                await loadBooks()
                isImporting = false
                announceImport(name: name, replaced: false, media: media)
            } catch {
                if accessing { url.stopAccessingSecurityScopedResource() }
                isImporting = false
                alertMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    private func performBookImport(_ document: ModuleDocument, hasSecurityScope: Bool) {
        pendingImport = nil
        pendingImportHasSecurityScope = false
        isImporting = true
        Task {
            let url = document.source
            let accessing = hasSecurityScope ? false : url.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope || accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let media = try await ModuleSyncManager.shared.importDocument(document)
                let name = await ModuleSyncManager.shared.existingModuleName(of: document)
                await loadBooks()
                isImporting = false
                announceImport(name: name, replaced: true, media: media)
            } catch {
                isImporting = false
                alertMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    /// Says the import finished, without an alert to dismiss.
    private func announceImport(name: String?, replaced: Bool, media: LampModuleMediaReport = .init()) {
        let verb = replaced ? "Updated" : "Imported"
        toast = .imported(
            title: name.map { "\(verb) “\($0)”" } ?? "Book \(verb)",
            message: "Book · now on your shelf",
            media: media
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func releasePendingImport() {
        if pendingImportHasSecurityScope {
            pendingImport?.source.stopAccessingSecurityScopedResource()
        }
        pendingImport = nil
        pendingImportHasSecurityScope = false
    }
}

/// The shelves themselves, apart from the screen that holds them, and redrawn
/// only when what they show changes. The screen is redrawn by much that isn't
/// the shelves: its grouping is kept with the app's settings, so any setting
/// a sync pass writes redraws it, as does the plan screen beneath it whenever
/// the user database changes. Each redraw laid the shelves' lazy grids out
/// again, and under a finger mid-scroll that threw the list thousands of
/// points back up.
///
/// A change the shelves do show still lays them out again, as when another
/// device updates a reading position while the reader scrolls. This can
/// still move the list because the ScrollView holds several lazy grids in
/// a plain VStack. We leave it as is because a real change rarely arrives
/// mid-scroll.
private struct BookShelves: View, Equatable {
    /// The screen's count of reloads that changed the books or genres.
    let revision: Int
    /// The search, or nil while there is none.
    let query: String?
    let books: [BookLibraryItem]
    /// The books the search found, or nil while there is no search.
    let found: [BookLibraryItem]?
    let genres: [LampBookGenre]
    let grouping: BookLibraryView.Grouping
    let positions: [LampExactID: LampBookReadingPosition]
    let sectionTitles: [LampExactID: String]
    let isImporting: Bool
    let onSelect: (BookLibraryItem) -> Void
    let onImport: () -> Void

    /// What is shown, by what it comes from: the books and genres by the
    /// screen's revision of them and the search by its text, not compared
    /// book by book on every redraw. The actions are the screen's and never
    /// change what is shown.
    static func == (lhs: BookShelves, rhs: BookShelves) -> Bool {
        lhs.revision == rhs.revision && lhs.query == rhs.query
            && lhs.grouping == rhs.grouping && lhs.positions == rhs.positions
            && lhs.sectionTitles == rhs.sectionTitles && lhs.isImporting == rhs.isImporting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            if let found {
                shelf(nil, found, showsImport: false)
            } else {
                if !recentBooks.isEmpty {
                    shelf("Continue Reading", recentBooks, showsImport: false)
                }
                genreShelves
            }
        }
    }

    /// The books read most recently: a way back into them once the library is
    /// long enough that finding one means scrolling for it.
    private var recentBooks: [BookLibraryItem] {
        guard books.count > 3 else { return [] }
        return books
            .compactMap { item in positions[item.id].map { (item: item, readAt: $0.updatedAt) } }
            .sorted { $0.readAt > $1.readAt }
            .prefix(3)
            .map(\.item)
    }

    /// The whole library, a shelf to each genre in the catalog's order with
    /// its group named over the first of the group's genres, or one shelf.
    /// While no book has a genre, as books installed before genres don't,
    /// it is one shelf rather than a lone "Other Books".
    @ViewBuilder
    private var genreShelves: some View {
        let sections = grouping == .genre
            ? LampBookGenre.grouped(books, genre: { $0.book.genre }, catalog: genres)
            : []
        if sections.count > 1 || sections.first.map({ $0.group != nil }) == true {
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                let opensGroup = section.group != nil && (index == 0 || sections[index - 1].group != section.group)
                shelf(
                    section.title,
                    section.books,
                    group: opensGroup ? section.group : nil,
                    showsImport: index == sections.count - 1
                )
            }
        } else {
            shelf(recentBooks.isEmpty ? nil : "All Books", books, showsImport: true)
        }
    }

    private func shelf(
        _ title: String?,
        _ items: [BookLibraryItem],
        group: String? = nil,
        showsImport: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                VStack(alignment: .leading, spacing: 2) {
                    if let group {
                        Text(group)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(LampTheme.caption)
                    }
                    Text(title)
                        .font(.title3.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                }
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150, maximum: 210), spacing: 20, alignment: .top)],
                alignment: .leading,
                spacing: 28
            ) {
                ForEach(items) { row(for: $0) }
                // The library's last place is the way to add to it, named, as
                // well as the toolbar's import button.
                if showsImport {
                    importTile
                }
            }
        }
    }

    private var importTile: some View {
        Button {
            onImport()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(LampTheme.caption.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .background(LampTheme.tileFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .overlay {
                        VStack(spacing: 10) {
                            Image(systemName: "plus")
                                .font(.system(size: 28, weight: .medium))
                            Text("Import a Book")
                                .font(.subheadline.weight(.semibold))
                            Text(".lamp or JSON")
                                .font(.caption)
                                .foregroundStyle(LampTheme.caption)
                        }
                        .foregroundStyle(Color.primary.opacity(0.75))
                    }
                Text(" ")
                    .font(.subheadline)
                    .lineLimit(2, reservesSpace: true)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(BookCoverButtonStyle())
        .disabled(isImporting)
        .accessibilityLabel("Import a Book")
    }

    private func row(for item: BookLibraryItem) -> some View {
        Button {
            onSelect(item)
        } label: {
            BookLibraryRow(item: item, position: positions[item.id], sectionTitle: sectionTitles[item.id])
        }
        .accessibilityIdentifier("lamp.books.item")
        .buttonStyle(BookCoverButtonStyle())
    }
}

private struct BookLibraryItem: Identifiable, Equatable {
    let book: BookModule
    let isBundled: Bool
    var id: LampExactID { LampExactID(book.id) }

    /// Whether two reads of the shelf hold the same books, to the byte where
    /// a byte matters: an id and a cover's reference name files and URLs, and
    /// search matches what a shelf shows, none of which two spellings that
    /// compare equal as text reach alike.
    static func sameShelf(_ a: [BookLibraryItem], _ b: [BookLibraryItem]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in x == y && x.sameBytes(as: y) }
    }

    private func sameBytes(as other: BookLibraryItem) -> Bool {
        let mine: [String?] = [
            book.id, book.title, book.subtitle, book.author, book.description,
            book.tagsJson, book.coverMediaId, book.mediaJson,
        ]
        let theirs: [String?] = [
            other.book.id, other.book.title, other.book.subtitle, other.book.author, other.book.description,
            other.book.tagsJson, other.book.coverMediaId, other.book.mediaJson,
        ]
        return zip(mine, theirs).allSatisfy { m, t in
            (m ?? "").utf8.elementsEqual((t ?? "").utf8)
        }
    }
}

/// A book on the shelf: its cover, then its title, author, and where the
/// reader left it.
private struct BookLibraryRow: View {
    let item: BookLibraryItem
    let position: LampBookReadingPosition?
    let sectionTitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            BookCover(book: item.book)
                .aspectRatio(2 / 3, contentMode: .fit)
                .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 3) {
                // Two lines kept for every title, so the lines beneath sit
                // level across the shelf.
                Text(item.book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2, reservesSpace: true)
                if let author = item.book.author, !author.isEmpty {
                    Text(author)
                        .font(.footnote)
                        .foregroundStyle(LampTheme.caption)
                        .lineLimit(1)
                }
                // Where the reader stands in it, which the cover can't say.
                Group {
                    if position != nil {
                        Label(sectionTitle ?? "Continue reading", systemImage: "bookmark.fill")
                            .foregroundStyle(.tint)
                    } else {
                        Label(item.isBundled ? "Included · Not started" : "Not started", systemImage: "sparkle")
                            .foregroundStyle(LampTheme.caption)
                    }
                }
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .padding(.top, 2)
            }
            .labelStyle(BookRowLabelStyle())
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct BookCoverButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

private struct BookRowLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            configuration.title
        }
    }
}

/// A book's cover: its own image, or one set from its title and author.
private struct BookCover: View {
    let book: BookModule
    /// A thumbnail: a hairline and the faintest shadow, not a shelf's.
    var compact = false
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                // Filled within the space the cover is given, so an image of
                // another shape is cropped to it: filled by itself, it takes
                // its own larger size, and the clip below goes round that.
                Color.clear.overlay {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            } else {
                LampGeneratedCover(id: book.id, title: book.title, author: book.author)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(LampTheme.hairline)
        }
        .shadow(color: .black.opacity(compact ? 0.08 : 0.14), radius: compact ? 1.5 : 6, x: 0, y: compact ? 1 : 4)
        .onAppear {
            guard image == nil, let cover = book.coverMediaReference,
                  let url = ModuleMediaStorage.shared.bookMediaURL(for: cover, moduleId: book.id) else { return }
            // One kept here is shown at once, as before; one on the web when it comes.
            if url.isFileURL {
                image = UIImage(contentsOfFile: url.path)
            } else {
                Task { image = await ModuleMediaStorage.bookImage(at: url) }
            }
        }
        .accessibilityHidden(true)
    }
}


// MARK: - Text Style

/// How a book's text is set: under the Mac's keys, in the scales both apps
/// share (`LampTextScale`), so a size means the same on both.
struct BookTextStyle: Equatable {
    static let fontSizeKey = "books.fontSize"
    static let lineSpacingKey = "books.lineSpacing"
    static let typefaceKey = "books.typeface"

    var fontSize: Double
    var lineSpacing: Double
    var typeface: LampProseTypeface

    init(fontSize: Double, lineSpacing: Double, typeface: LampProseTypeface) {
        self.init(
            unclampedFontSize: LampTextScale.bookText.clamped(fontSize),
            lineSpacing: LampTextScale.bookLineSpacing.clamped(lineSpacing),
            typeface: typeface
        )
    }

    private init(unclampedFontSize fontSize: Double, lineSpacing: Double, typeface: LampProseTypeface) {
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.typeface = typeface
    }

    /// A book's blocks set as the tool panel sets its text: in its size,
    /// typeface and line spacing as `LampToolText` gives them, never clamped
    /// to a book's scales, whose smallest size (13) is larger than the
    /// panel's (12).
    static func tool(_ text: LampToolText) -> BookTextStyle {
        BookTextStyle(
            unclampedFontSize: Double(text.size), lineSpacing: Double(text.lineSpacing), typeface: text.typeface
        )
    }

    func font(_ scale: Double = 1, weight: Font.Weight = .regular) -> Font {
        .system(size: fontSize * scale, weight: weight, design: typeface.design)
    }

    var paragraphSpacing: Double { fontSize * 0.8 }
}

extension LampProseTypeface {
    var title: String {
        switch self {
        case .serif: "Serif"
        case .sansSerif: "Sans Serif"
        }
    }

    var design: Font.Design {
        switch self {
        case .serif: .serif
        case .sansSerif: .default
        }
    }
}

// MARK: - Reader

private enum BookReaderLayout {
    /// The page and its text: the reader's own (`LampTheme.readerBackground`,
    /// `LampTheme.readerText`), softer than pure black or white, which glare
    /// over a long read.
    static let paper = Color(uiColor: UIColor { traits in
        // White in light, as the reader's page; in dark a near black, which
        // pure black behind off-white text makes halo over a long read.
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.07, green: 0.07, blue: 0.075, alpha: 1)
            : .systemBackground
    })
    static let ink = LampTheme.readerText
    /// A book's margins, a little wider than the Bible reader's, as a
    /// printed page's are.
    static let margin: CGFloat = 26
    /// The widest the text runs, about 70 characters at the default size.
    static let measure: CGFloat = 680
}

/// Reference labels and translation aliases used by the reader and its
/// footnotes. Either cache can need a database read after a library change.
private struct BookReaderReferences {
    var names: [Int: String] = [:]
    var preferred = UserSettings().readerTranslationId

    func held(_ id: String) -> String {
        TranslationDatabase.shared.held(id)
    }

    @concurrent static func load() async -> Self {
        let books = (try? BundledModuleDatabase.shared.getAllBooks()) ?? []
        return Self(names: Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0.name) }),
                    preferred: UserDatabase.shared.getSettings().readerTranslation)
    }
}

/// Reader for bundled and user-installed long-form book modules.
struct BookModuleView: View {
    let moduleId: String
    var initialSectionId: String? = nil
    /// A place a link in another book opened this one at: a section by its
    /// declared ID, and a block in it by its block id.
    var initialPlace: BookPlaceLink? = nil
    /// A book opened inside a preview keeps that preview's own stack.
    var screenNavigator: AppNavigator? = nil

    @Environment(\.dismiss) private var dismiss
    @AppStorage(BookTextStyle.fontSizeKey) private var fontSize = LampTextScale.bookText.defaultValue
    @AppStorage(BookTextStyle.lineSpacingKey) private var lineSpacing = LampTextScale.bookLineSpacing.defaultValue
    @AppStorage(BookTextStyle.typefaceKey) private var typeface = LampProseTypeface.serif

    @State private var book: BookModule?
    @State private var sections: [BookSection] = []
    @State private var footnotesByID: [String: BookFootnote] = [:]
    @State private var footnoteNumbers: [String: Int] = [:]
    @State private var mediaByID: [String: MediaReference] = [:]
    @State private var selectedSectionId: String?
    @State private var bookmarkIDs: Set<String> = []
    @State private var document: BookSectionDocument?
    /// Where to put the reader once the selected section is ready.
    @State private var landingBlock = -1
    /// Which of the landing block's children the scroll goes on to: a
    /// figure's, that a link named.
    @State private var landingChild: Int?
    /// The place the book was left, when it opens there: its block is found
    /// again once the section's blocks are decoded, in case a rebuild of the
    /// book has moved them.
    @State private var resumedPosition: LampBookReadingPosition?
    /// A block a link opened a section at, by its block id: found once the
    /// section's blocks are decoded.
    @State private var pendingBlock: BookPendingBlock?
    /// A place in the open footnote's text, opened once its sheet is gone.
    @State private var placeAfterFootnote: BookPlaceLink?
    /// Another book a link opened.
    @State private var linkedBook: BookLinkedBook?
    /// A link's place that isn't here: its book, or its section.
    @State private var placeAlert: BookPlaceAlert?
    /// A later link or section picked supersedes any pending place.
    @State private var places = ModulePlaceOpener()
    /// The note sheet a commentary link opened.
    @State private var linkPage: CommentaryLinkPage?
    @State private var articlePlace: DictionaryArticlePlace?
    /// The first block on screen, or -1 for the section's heading.
    @State private var topBlock = -1
    @State private var scrollRequest: BookScrollRequest?
    @State private var landedSerial = 0
    /// While a jump is under way, what scrolls past isn't where the reader is.
    @State private var isLanding = false
    @State private var loadError: String?
    @State private var showingContents = false
    @State private var showingTextSettings = false
    @Environment(\.readerLexicon) private var readerLexicon
    @Environment(\.leaveStudySheet) private var leaveStudySheet
    @State private var selectedStrongs: BookStrongsDestination?
    @State private var selectedFootnote: BookFootnote?
    @State private var preview: PreviewSheetState?
    @State private var navigationPath = NavigationPath()
    @State private var readerDate = Date()

    private var style: BookTextStyle {
        BookTextStyle(fontSize: fontSize, lineSpacing: lineSpacing, typeface: typeface)
    }

    private var selectedSection: BookSection? {
        sections.first { LampExactID.same($0.id, selectedSectionId) }
    }

    private var selectedIndex: Int? {
        sections.firstIndex { LampExactID.same($0.id, selectedSectionId) }
    }

    private var previousSection: BookSection? {
        guard let selectedIndex, selectedIndex > sections.startIndex else { return nil }
        return sections[sections.index(before: selectedIndex)]
    }

    private var nextSection: BookSection? {
        guard let selectedIndex else { return nil }
        let nextIndex = sections.index(after: selectedIndex)
        return sections.indices.contains(nextIndex) ? sections[nextIndex] : nil
    }

    @State private var references = BookReaderReferences()
    @State private var referenceGeneration = 0
    private var translationID: String { references.held(references.preferred) }

    @ViewBuilder private var bookStack: some View {
        if screenNavigator != nil {
            page
        } else {
            NavigationStack(path: $navigationPath) {
                page.navigationDestination(for: BookScriptureDestination.self) { destination in
                    SplitReaderView(
                        date: $readerDate,
                        initialVerseId: destination.reference,
                        initialTranslationId: destination.translationID.map(references.held)
                    )
                    .environment(nil as AppNavigator?)
                }
            }
        }
    }

    var body: some View {
        bookStack
        .lampSheet(isPresented: $showingContents) {
            if let book {
                BookContentsView(
                    book: book,
                    sections: sections,
                    currentSectionID: selectedSectionId,
                    headings: document?.headings ?? [],
                    currentBlock: topBlock,
                    bookmarkIDs: bookmarkIDs
                ) { sectionID, block in
                    showingContents = false
                    select(sectionID: sectionID, block: block)
                }
            }
        }
        .lampSheet(item: $selectedStrongs) { destination in
            LexiconSheetView(
                lookup: destination.lookup(translationID),
                translationId: translationID
            )
        }
        .lampSheet(item: $selectedFootnote, onDismiss: {
            guard let place = placeAfterFootnote else { return }
            placeAfterFootnote = nil
            openPlace(place)
        }) { footnote in
            BookFootnoteSheet(
                footnote: footnote,
                number: footnoteNumbers[footnote.id],
                styler: BookTextStyler(footnoteNumbers: footnoteNumbers, fontSize: style.fontSize, moduleID: moduleId),
                style: style,
                references: references,
                openReader: { verseID in
                    selectedFootnote = nil
                    openReader(at: verseID)
                },
                openPlace: { place in
                    placeAfterFootnote = place
                    selectedFootnote = nil
                }
            )
        }
        .dictionaryArticleSheet($articlePlace) { openReader(at: $0) }
        .lampSheet(item: $linkPage) { page in
            CommentaryLinkSheet(root: page, translationID: translationID) { openReader(at: $0) }
        }
        .lampCover(item: $linkedBook) { linked in
            BookModuleView(moduleId: linked.moduleID, initialPlace: linked.place)
        }
        .alert(
            placeAlert?.title ?? "",
            isPresented: Binding(get: { placeAlert != nil }, set: { if !$0 { placeAlert = nil } }),
            presenting: placeAlert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .lampSheet(item: $preview) { _ in
            PreviewSheet(
                state: $preview,
                translationId: translationID,
                onNavigateToVerse: { openReader(at: $0) },
                // A book cites in the English scheme, and the reader it
                // opens shows `translationID`.
                namedByLamp: true
            )
        }
        .background { if screenNavigator == nil { LinkedSheetHost() } }
        .task(id: LampExactID(moduleId)) { await loadBook() }
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in
            referenceGeneration &+= 1
        }
        .task(id: referenceGeneration) {
            let loaded = await BookReaderReferences.load()
            guard !Task.isCancelled else { return }
            references = loaded
        }
        .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in
            referenceGeneration &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            if LibraryModulesChange.types(in: notification).contains(.translation) { referenceGeneration &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookReadingDidChange)) { _ in
            bookmarkIDs = BookReadingState.store().bookmarkIDs(for: moduleId)
        }
        .task(id: BookDocumentKey(moduleID: LampExactID(moduleId), sectionID: selectedSectionId.map(LampExactID.init), fontSize: style.fontSize)) {
            await prepareDocument()
        }
        .onChange(of: style) { _, _ in
            // Text set larger or looser moves everything below it, so the
            // reader would otherwise lose their place by changing it.
            requestScroll(to: topBlock)
        }
        .onDisappear { places.cancel() }
        .environment(\.openURL, OpenURLAction { open($0) })
    }

    private func reader(
        book: BookModule,
        section: BookSection,
        document: BookSectionDocument
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Lazy: some books are a single section thousands of blocks long.
                LazyVStack(alignment: .leading, spacing: style.paragraphSpacing) {
                    BookSectionHeader(section: section, bookTitle: book.title, style: style, names: references.names)
                        .id(-1)

                    if document.blocks.isEmpty {
                        emptySection(section)
                    }

                    ForEach(document.blocks.indices, id: \.self) { index in
                        BookContentBlockView(
                            index: index,
                            document: document,
                            moduleId: book.id,
                            mediaByID: mediaByID,
                            style: style
                        )
                        .equatable()
                        .id(index)
                    }

                    if !document.footnoteIDs.isEmpty {
                        BookSectionFootnotesView(
                            document: document,
                            footnotesByID: footnotesByID,
                            style: style
                        )
                    }

                    if sections.count > 1 {
                        sectionNavigationFooter
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: BookReaderLayout.measure, alignment: .leading)
                .foregroundStyle(BookReaderLayout.ink)
                .padding(.horizontal, BookReaderLayout.margin)
                .padding(.top, 28)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
                .textSelection(.enabled)
            }
            .id(LampExactID(section.id))
            .background(BookReaderLayout.paper.ignoresSafeArea())
            .environment(\.layoutDirection, book.textDirection == "rtl" ? .rightToLeft : .leftToRight)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.1) { visible in
                guard !isLanding, let first = visible.min(), first != topBlock else { return }
                topBlock = first
                savePosition()
            }
            .task(id: scrollRequest) {
                defer { isLanding = false }
                guard let scrollRequest, LampExactID.same(scrollRequest.sectionID, section.id),
                      scrollRequest.serial != landedSerial else { return }
                await landOnBlock(scrollRequest.block, child: scrollRequest.child, with: proxy) {
                    landedSerial = scrollRequest.serial
                }
            }
        }
    }

    @ViewBuilder
    private func emptySection(_ section: BookSection) -> some View {
        let children = sections.filter { LampExactID.same($0.parentId, section.id) }
        if children.isEmpty {
            Text("This section has no text of its own.")
                .font(style.font())
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(children) { child in
                    Button {
                        select(sectionID: child.id)
                    } label: {
                        HStack {
                            Text(child.title)
                                .font(style.font())
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider()
                }
            }
        }
    }

    private var page: some View {
        Group {
            if let loadError {
                ContentUnavailableView(
                    "Unable to Open Book",
                    systemImage: "book.closed",
                    description: Text(loadError)
                )
            } else if let book, LampExactID.same(book.id, moduleId), let section = selectedSection,
                      let document, LampExactID.same(document.sectionID, section.id) {
                reader(book: book, section: section, document: document)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .lampScreenBar {
            LampScreenHeader(close: screenNavigator == nil ? { dismiss() } : nil) {
                LampHeaderTitle(book?.title ?? "Book")
            } actions: {
                LampHeaderMore {
                    Button("Text Settings", systemImage: "textformat.size") { showingTextSettings = true }
                    Button(isBookmarked ? "Remove Bookmark" : "Bookmark Section",
                           systemImage: isBookmarked ? "bookmark.fill" : "bookmark") {
                        guard let selectedSectionId else { return }
                        BookReadingState.store().toggleBookmark(sectionID: selectedSectionId, for: moduleId)
                        bookmarkIDs = BookReadingState.store().bookmarkIDs(for: moduleId)
                    }
                    .disabled(selectedSectionId == nil)
                    Button("Contents", systemImage: "list.bullet") { showingContents = true }
                        .disabled(book == nil)
                }
                .popover(isPresented: $showingTextSettings) {
                    BookTextSettingsView(fontSize: $fontSize, lineSpacing: $lineSpacing, typeface: $typeface)
                        .presentationCompactAdaptation(.popover)
                }
            }
        }
    }

    private var isBookmarked: Bool {
        selectedSectionId.map(bookmarkIDs.contains) ?? false
    }

    private var sectionNavigationFooter: some View {
        VStack(spacing: 12) {
            Divider()
            if let selectedIndex {
                Text("Section \(selectedIndex + 1) of \(sections.count)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 12) {
                navigationCard(to: previousSection, isNext: false)
                navigationCard(to: nextSection, isNext: true)
            }
        }
        .padding(.top, 24)
    }

    @ViewBuilder
    private func navigationCard(to section: BookSection?, isNext: Bool) -> some View {
        if let section {
            Button {
                select(sectionID: section.id)
            } label: {
                VStack(alignment: isNext ? .trailing : .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        if !isNext { Image(systemName: "chevron.left") }
                        Text(isNext ? "Next" : "Previous")
                        if isNext { Image(systemName: "chevron.right") }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(isNext ? .trailing : .leading)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: isNext ? .trailing : .leading)
                .padding(14)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isNext ? "Next" : "Previous") section, \(section.title)")
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
        }
    }

    // MARK: Moving

    private func select(sectionID: String, block: Int = -1, child: Int? = nil) {
        // Going somewhere outruns another book's lookup still pending, from
        // Contents or the footer as from a link. Found by Codex.
        places.cancel()
        resumedPosition = nil
        pendingBlock = nil
        if LampExactID.same(sectionID, selectedSectionId) {
            requestScroll(to: block, child: child)
        } else {
            landingBlock = block
            landingChild = child
            selectedSectionId = sectionID
        }
        topBlock = block
        savePosition()
    }

    private func requestScroll(to block: Int, child: Int? = nil) {
        guard let sectionID = selectedSectionId else { return }
        isLanding = true
        scrollRequest = BookScrollRequest(
            sectionID: sectionID,
            block: block,
            child: child,
            serial: (scrollRequest?.serial ?? 0) + 1
        )
    }

    private func savePosition() {
        guard let selectedSectionId else { return }
        // Anchored to the block's opening words, which find it again after a
        // rebuild; a section not yet decoded has only its top to give.
        let blocks = LampExactID.same(document?.sectionID, selectedSectionId) ? document?.blocks ?? [] : []
        BookReadingState.store().save(
            position: LampBookReadingPosition(sectionID: selectedSectionId, blockIndex: topBlock, in: blocks),
            for: moduleId
        )
    }

    private func openReader(at verseID: Int) {
        if let screenNavigator {
            screenNavigator.open(.passage(.init(verseID: verseID)))
        } else {
            navigationPath.append(BookScriptureDestination(reference: verseID, translationID: nil))
        }
    }

    // MARK: Links

    /// A link tapped in the section, read as every module's text reads one
    /// (`ModuleTextLink`): only a web link leaves the app.
    private func open(_ url: URL) -> OpenURLAction.Result {
        places.cancelDictionary()
        let link = ModuleTextLink(url)
        switch link {
        case .footnote(let id):
            // A marker whose note the book doesn't hold opens nothing.
            if let footnote = footnotesByID[id] { selectedFootnote = footnote }
        case .bookPlace(let place):
            openPlace(place)
        case .passage(let reference, let endReference, let translationID):
            showPassage(reference, through: endReference, translationID: translationID.map(references.held))
        case .dictionaryPlace(let link):
            places.openDictionary(link, url: url, local: { articlePlace = $0 }, web: { UIApplication.shared.open($0) })
        case .commentaryPlace(let place):
            openCommentaryPlace(place)
        case .strongs(let key):
            let destination = BookStrongsDestination(key: key)
            readerLexicon.open(destination.lookup(translationID), leaving: leaveStudySheet) { selectedStrongs = destination }
        case .writing, .nothing:
            // A book can't name one reader's own writing.
            break
        case .web:
            return .systemAction
        }
        return .handled
    }

    /// Opens a place a link names: a section of this book, at a block if it
    /// names one (at the section's top if the block isn't there), or another
    /// book. A book or section that isn't here is said to be
    /// missing, rather than the link opening somewhere else or nothing.
    private func openPlace(_ place: BookPlaceLink) {
        if BookPlaces.otherBook(of: place, from: moduleId) != nil {
            places.books.open(place) { opening in
                switch opening {
                case .book(let linked):
                    if let screenNavigator {
                        screenNavigator.open(.book(LampExactID(linked.moduleID), place: linked.place))
                    } else {
                        linkedBook = linked
                    }
                case .alert(let alert): placeAlert = alert
                }
            }
            return
        }
        places.cancel()
        switch BookPlaces.resolve(place, in: sections.map(BookSectionKey.init)) {
        case .section(let rowID, let blockID):
            if let document, LampExactID.same(document.sectionID, rowID) {
                let anchor = BookPlaces.anchor(of: blockID, in: document.blocks)
                select(sectionID: rowID, block: anchor.block, child: anchor.child)
            } else {
                select(sectionID: rowID)
                pendingBlock = blockID.map { BookPendingBlock(sectionID: rowID, blockID: $0) }
            }
        case .missingSection:
            placeAlert = .missingSection(in: book?.title ?? "this book")
        case .book, .missingBook:
            break
        }
    }

    /// Opens a commentary place a link names ("see note on…"): its note, or
    /// a section of front matter, in the link sheet over the book, or P1's
    /// alert for a section the volume lacks; its passage, where the commentary has
    /// no unit there or isn't installed, in the verse preview, in Lamp's
    /// numbering, as the book's own citations open.
    private func openCommentaryPlace(_ link: LampApplicationLink) {
        places.commentaries.open(link, fontSize: Double(LampToolText.current.size)) { opening in
            if let page = opening.page {
                linkPage = page
            } else if let alert = opening.alert {
                placeAlert = alert
            } else if case .passage(let reference, let endReference) = opening {
                showPassage(reference, through: endReference, translationID: nil)
            }
        }
    }

    /// Opens a cited passage in the verse preview, stepping from it through
    /// the section's other citations.
    private func showPassage(_ reference: Int, through endReference: Int?, translationID: String?) {
        let references = document?.references ?? []
        let cited = references.first { item in
            guard case .verse(let start, let end, _, _) = item.type else { return false }
            return start == reference && end == endReference
        }
        if let cited, translationID == nil {
            preview = PreviewSheetState(currentItem: cited, allItems: references)
        } else {
            let item = PreviewItem.verse(
                index: 0,
                verseId: reference,
                endVerseId: endReference,
                displayText: "",
                translationId: translationID
            )
            preview = PreviewSheetState(currentItem: item, allItems: [item])
        }
    }

    // MARK: Loading

    /// A book as the reader opens it: every section with its text, and the
    /// footnotes and media decoded from the module's JSON.
    struct LoadedBook {
        let book: BookModule
        let sections: [BookSection]
        let footnotesByID: [String: BookFootnote]
        let footnoteNumbers: [String: Int]
        let mediaByID: [String: MediaReference]
    }

    /// Reads the whole book, every section's text included, so it runs off
    /// the main actor: on the main actor it held up the push into the reader.
    @concurrent nonisolated static func readBook(
        moduleId: String, user: ModuleDatabase = .shared
    ) async throws -> LoadedBook? {
        let reads = user.books
        let loaded: BookModule
        let loadedSections: [BookSection]
        if let userBook = try reads.getBookModule(id: moduleId) {
            loaded = userBook
            loadedSections = try reads.getBookSections(moduleId: moduleId)
        } else if let bundledBook = try BundledModuleDatabase.shared.getBookModule(id: moduleId) {
            loaded = bundledBook
            loadedSections = try BundledModuleDatabase.shared.getBookSections(moduleId: moduleId)
        } else {
            return nil
        }
        let footnotes = loaded.footnotes
        return LoadedBook(
            book: loaded,
            sections: loadedSections,
            footnotesByID: Dictionary(footnotes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            footnoteNumbers: Dictionary(
                footnotes.enumerated().map { ($0.element.id, $0.offset + 1) },
                uniquingKeysWith: { first, _ in first }
            ),
            mediaByID: Dictionary(
                loaded.mediaReferences.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        )
    }

    private func loadBook() async {
        let moduleId = self.moduleId
        book = nil
        loadError = nil
        sections = []
        selectedSectionId = nil
        document = nil
        do {
            let result = try await Self.readBook(moduleId: moduleId)
            guard !Task.isCancelled else { return }
            guard let result else {
                loadError = "The book module is no longer available."
                return
            }
            let loadedSections = result.sections
            book = result.book
            sections = loadedSections
            footnotesByID = result.footnotesByID
            footnoteNumbers = result.footnoteNumbers
            mediaByID = result.mediaByID
            guard !loadedSections.isEmpty else {
                loadError = "This book does not contain any sections."
                return
            }
            loadError = nil

            let store = BookReadingState.store()
            let saved = store.position(for: moduleId)
            bookmarkIDs = store.bookmarkIDs(for: moduleId)
            func exists(_ id: String?) -> Bool {
                id.map { id in loadedSections.contains { LampExactID.same($0.id, id) } } ?? false
            }
            resumedPosition = nil
            pendingBlock = nil
            landingChild = nil
            let linked = initialPlace.map { BookPlaces.resolve($0, in: loadedSections.map(BookSectionKey.init)) }
            if case .section(let rowID, let blockID)? = linked {
                selectedSectionId = rowID
                landingBlock = -1
                pendingBlock = blockID.map { BookPendingBlock(sectionID: rowID, blockID: $0) }
            } else if exists(initialSectionId) {
                selectedSectionId = initialSectionId
                landingBlock = -1
            } else if let saved, exists(saved.sectionID) {
                selectedSectionId = saved.sectionID
                landingBlock = saved.blockIndex
                resumedPosition = saved
            } else {
                selectedSectionId = loadedSections.first?.id
                landingBlock = -1
            }
            topBlock = landingBlock
            // Gone since the link was followed: the book opens as it would,
            // and says the section isn't there rather than seeming to land.
            if linked == .missingSection {
                placeAlert = .missingSection(in: result.book.title)
            }
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func prepareDocument() async {
        guard let section = selectedSection else { return }
        let fontSize = style.fontSize
        if let document, LampExactID.same(document.sectionID, section.id), document.fontSize == fontSize { return }
        let keepsPlace = LampExactID.same(document?.sectionID, section.id)
        let sectionID = section.id
        let contentJSON = section.contentJson
        let keyScriptures = section.keyScriptures
        let numbers = footnoteNumbers
        let moduleID = moduleId
        let prepared = await Task.detached(priority: .userInitiated) {
            BookSectionDocument(
                sectionID: sectionID,
                contentJSON: contentJSON,
                keyScriptures: keyScriptures,
                footnoteNumbers: numbers,
                fontSize: fontSize,
                moduleID: moduleID
            )
        }.value
        guard !Task.isCancelled, LampExactID.same(selectedSectionId, sectionID) else { return }
        if !keepsPlace, let resumed = resumedPosition, LampExactID.same(resumed.sectionID, sectionID) {
            landingBlock = resumed.blockIndex(in: prepared.blocks)
            topBlock = landingBlock
            resumedPosition = nil
        }
        var landsOnLinkedBlock = false
        if !keepsPlace, let pending = pendingBlock, LampExactID.same(pending.sectionID, sectionID) {
            let anchor = BookPlaces.anchor(of: pending.blockID, in: prepared.blocks)
            landingBlock = anchor.block
            landingChild = anchor.child
            topBlock = landingBlock
            pendingBlock = nil
            landsOnLinkedBlock = true
        }
        document = prepared
        if landsOnLinkedBlock { savePosition() }
        let child = keepsPlace ? nil : landingChild
        landingChild = nil
        requestScroll(to: keepsPlace ? topBlock : landingBlock, child: child)
    }
}

private struct BookScriptureDestination: Hashable {
    let reference: Int
    let translationID: String?
}

/// A block a link opened a section at, before the section is decoded.
private struct BookPendingBlock: Equatable {
    /// The section's row ID.
    let sectionID: String
    let blockID: String
}

private struct BookStrongsDestination: Identifiable {
    func lookup(_ translationID: String) -> PhoneWordLookup {
        PhoneWordLookup(word: AnnotatedWord(text: key, strongs: [key], morphology: nil, isAnnotated: true),
                        sourceTranslationID: translationID)
    }

    let key: String
    var id: String { key }
}

private struct BookDocumentKey: Equatable {
    let moduleID: LampExactID
    let sectionID: LampExactID?
    let fontSize: Double
}

/// A jump within the open section. The serial tells a fresh request from one
/// already carried out, which a view coming back on screen would otherwise
/// carry out again, taking the reader away from where they had scrolled since.
private struct BookScrollRequest: Equatable {
    let sectionID: String
    let block: Int
    /// Which of the block's children to go on to: a figure's.
    var child: Int? = nil
    let serial: Int
}

/// Scrolls a lazily drawn page of blocks, each `.id(index)`, to `block`
/// (-1 its heading), and for one of a figure's children on to it, as a
/// link's place lands: `landed` is called once the block is scrolled to.
/// Returns once the jump's own visibility changes have gone by.
@MainActor
func landOnBlock(_ block: Int, child: Int?, with proxy: ScrollViewProxy, landed: () -> Void = {}) async {
    await Task.yield()
    proxy.scrollTo(block, anchor: .top)
    landed()
    if let child {
        // The figure is drawn once scrolled to, lazily; then its child has
        // a place to go on to.
        try? await Task.sleep(for: .milliseconds(50))
        guard !Task.isCancelled else { return }
        proxy.scrollTo(BookChildScrollID(block: block, child: child), anchor: .top)
    }
    // Let the jump's own visibility changes go by.
    try? await Task.sleep(for: .milliseconds(150))
}

// MARK: - Section Document

typealias BookSectionHeading = LampBookSectionIndex.Heading

/// A section made ready to read: its blocks decoded and their text set once,
/// rather than on every redraw. Also a commentary unit's blocks, read under
/// the commentary's kind (`BookTextStyler.containingKind`).
final class BookSectionDocument: Sendable {
    let sectionID: String
    let fontSize: Double
    let blocks: [BookContentBlock]
    /// The headings the contents lists, down to level 3.
    let headings: [BookSectionHeading]
    /// The section's key passages, then each passage it cites, once, in the
    /// order first cited: what the verse preview steps through.
    let references: [PreviewItem]
    /// The footnotes it cites, in the order first cited.
    let footnoteIDs: [String]
    let styler: BookTextStyler
    private let texts: [BookAnnotatedText: AttributedString]

    /// A book's section from its stored JSON: the blocks that decode, as
    /// `init(sectionID:blocks:…)` takes them.
    convenience init(
        sectionID: String,
        contentJSON: String,
        keyScriptures: [BookScriptureRange],
        footnoteNumbers: [String: Int],
        fontSize: Double,
        moduleID: String
    ) {
        self.init(
            sectionID: sectionID,
            blocks: LampPortableBookJSON.decodeArray(contentJSON, as: BookContentBlock.self).items,
            keyScriptures: keyScriptures,
            footnoteNumbers: footnoteNumbers,
            fontSize: fontSize,
            moduleID: moduleID
        )
    }

    /// Blocks already decoded: a section's, or a commentary unit's.
    /// `footnoteNumbers` are what each marker reads, `[1]`, by its note's id:
    /// a book's position in its footnotes, a commentary unit's its own
    /// (core's `LampCommentaryUnit.footnoteNumbers`); a marker whose note has
    /// none reads `[•]`. `moduleID` and `containingKind` are what a link's
    /// target that names no module or kind means.
    init(
        sectionID: String,
        blocks: [BookContentBlock],
        keyScriptures: [BookScriptureRange] = [],
        footnoteNumbers: [String: Int],
        fontSize: Double,
        moduleID: String,
        containingKind: String = "book"
    ) {
        self.sectionID = sectionID
        self.fontSize = fontSize
        let styler = BookTextStyler(
            footnoteNumbers: footnoteNumbers, fontSize: fontSize, moduleID: moduleID, containingKind: containingKind
        )
        self.styler = styler
        self.blocks = blocks

        let index = LampBookSectionIndex(blocks: blocks)
        headings = index.headings.filter { $0.level <= 3 }
        footnoteIDs = index.footnoteIDs
        var passages = keyScriptures.map { (LampBookPassage(start: $0.sv, end: $0.ev), $0.label ?? "") }
        for passage in index.passages where !passages.contains(where: { $0.0 == passage }) {
            passages.append((passage, ""))
        }
        // An empty label lets the preview name the passage itself.
        references = passages.enumerated().map { index, cited in
            .verse(index: index, verseId: cited.0.start, endVerseId: cited.0.end, displayText: cited.1)
        }

        var texts: [BookAnnotatedText: AttributedString] = [:]
        for content in index.annotatedTexts where texts[content] == nil {
            texts[content] = styler.text(content)
        }
        // The index reads a figure as its stored `content`, which the reader
        // doesn't draw, and no table's legend: so the texts of what is drawn
        // instead, here too, rather than at draw.
        for block in blocks where BookFigureParts.drawsMoreThanIndexed(block) {
            for content in BookFigureParts.drawnTexts(of: block) where texts[content] == nil {
                texts[content] = styler.text(content)
            }
        }
        self.texts = texts
    }

    func text(for content: BookAnnotatedText?) -> AttributedString {
        guard let content else { return AttributedString() }
        return texts[content] ?? styler.text(content)
    }

    /// Whether `content` was styled ahead, off the main thread, rather than
    /// being left to style at draw.
    func isStyledAhead(_ content: BookAnnotatedText) -> Bool {
        texts[content] != nil
    }
}

// MARK: - Section Views

private struct BookSectionHeader: View {
    let section: BookSection
    let bookTitle: String
    let style: BookTextStyle
    let names: [Int: String]

    /// A chapter opens as a printed one does: the book's name as a running
    /// head, then the number large in the text's face, the title centred
    /// beneath it, and a short rule before the text.
    var body: some View {
        // Decoded from the section's JSON, so once a render.
        let keyScriptures = section.keyScriptures
        VStack(spacing: style.fontSize * 0.5) {
            Text(bookTitle.uppercased())
                .font(.footnote.weight(.semibold))
                .tracking(1.4)
                .foregroundStyle(Color.primary.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.bottom, style.fontSize * 0.5)
            if let number = section.number, !number.isEmpty {
                Text(number.uppercased())
                    .font(style.font(1.7, weight: .regular))
                    .foregroundStyle(.tint)
            }
            Text(section.title)
                .font(style.font(1.5, weight: .bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let subtitle = section.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(style.font(1.05).italic())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 32, height: 2)
                .padding(.top, style.fontSize * 0.3)
                .accessibilityHidden(true)
            if !keyScriptures.isEmpty {
                WrappingHStack(alignment: .center, horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(keyScriptures, id: \.self) { reference in
                        if let url = Self.url(for: reference) {
                            Link(destination: url) {
                                Label(
                                    reference.label ?? formatReference(reference),
                                    systemImage: "book.pages"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, style.fontSize * 0.2)
        .padding(.bottom, style.fontSize * 0.6)
    }

    private static func url(for range: BookScriptureRange) -> URL? {
        let end = range.ev.map { "/\($0)" } ?? ""
        return URL(string: "lampbible://verse/\(range.sv)\(end)")
    }

    private func formatReference(_ range: BookScriptureRange) -> String {
        func components(_ value: Int) -> (String, Int, Int) {
            let bookNumber = value / 1_000_000
            let chapter = (value % 1_000_000) / 1_000
            let verse = value % 1_000
            let name = names[bookNumber] ?? "Book \(bookNumber)"
            return (name, chapter, verse)
        }

        let start = components(range.sv)
        guard let endValue = range.ev, endValue != range.sv else {
            return "\(start.0) \(start.1):\(start.2)"
        }
        let end = components(endValue)
        if start.0 == end.0 && start.1 == end.1 {
            return "\(start.0) \(start.1):\(start.2)–\(end.2)"
        }
        return "\(start.0) \(start.1):\(start.2)–\(end.0) \(end.1):\(end.2)"
    }
}

/// One block of a section. Equatable on what it draws, so that scrolling,
/// which changes the reader's state as each block passes, redraws none of them.
struct BookContentBlockView: View, Equatable {
    let index: Int
    let document: BookSectionDocument
    let moduleId: String
    let mediaByID: [String: MediaReference]
    let style: BookTextStyle

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index && lhs.document === rhs.document
            && LampExactID.same(lhs.moduleId, rhs.moduleId) && lhs.style == rhs.style
    }

    var body: some View {
        BookBlockView(
            block: document.blocks[index],
            document: document,
            moduleId: moduleId,
            mediaByID: mediaByID,
            style: style,
            leadIn: index == 0,
            blockIndex: index
        )
    }
}

/// A block drawn by its type: a section's, or one of a figure's children,
/// which go through the same switch.
struct BookBlockView: View {
    @Environment(\.moduleMediaLookup) private var mediaLookup
    let block: BookContentBlock
    let document: BookSectionDocument
    let moduleId: String
    let mediaByID: [String: MediaReference]
    let style: BookTextStyle
    /// Whether a paragraph may open with a small-capital lead-in: only the
    /// section's first block.
    var leadIn = false
    /// Nil for a section's block; for a figure's child, the figure's legend
    /// its table's labels resolve against after its own.
    var figureScope: BookLegend.Scope? = nil
    /// The section's block this is, for a figure to give its children ids
    /// a link's scroll goes on to; nil for a figure's child.
    var blockIndex: Int? = nil

    @ViewBuilder
    var body: some View {
        switch block.type {
        case "heading":
            prose(block.content, scale: headingScale, weight: (block.level ?? 2) <= 2 ? .bold : .semibold)
                .padding(.top, style.fontSize * 0.5)
                .accessibilityAddTraits(.isHeader)
        case "blockquote":
            HStack(alignment: .top, spacing: 14) {
                // The accent itself, as the chapter number is, so the page
                // has one red rather than a red and a pink.
                RoundedRectangle(cornerRadius: 1.25)
                    .fill(Color.accentColor)
                    .frame(width: 2.5)
                // Primary, not the secondary of a caption: in some of these
                // books quotations, mostly of scripture, outnumber the
                // author's own paragraphs.
                prose(block.content, scale: 0.94)
            }
            .padding(.leading, 4)
        case "list":
            VStack(alignment: .leading, spacing: style.fontSize * 0.45) {
                ForEach(Array(block.items.enumerated()), id: \.offset) { itemIndex, item in
                    BookListItemView(
                        item: item,
                        marker: BookListMarker.text(label: item.label, index: itemIndex, numbered: block.listType == "numbered"),
                        document: document,
                        style: style
                    )
                }
            }
        case "table":
            BookTableView(block: block, document: document, style: style, scope: figureScope ?? .section)
        case "figure":
            // By its parts, never its `content`: that is the projection a
            // compiler writes for readers that know no figures.
            if LampBookDrawnText.drawsContentInstead(block) {
                // A figure stored before the projection, with only its
                // authored `content`: drawn as the default case draws one.
                prose(block.content, leadIn: leadIn)
            } else {
                BookFigureView(
                    block: block, document: document, moduleId: moduleId, mediaByID: mediaByID, style: style,
                    blockIndex: blockIndex
                )
            }
        case "thematic-break":
            Capsule()
                .fill(.separator)
                .frame(width: 64, height: 1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, style.fontSize * 0.6)
                .accessibilityHidden(true)
        case "image", "audio":
            let mediaRef = block.mediaID.flatMap { mediaLookup.reference(for: $0, in: mediaByID) }
            switch BookMediaCaption.of(block, mediaCaption: mediaRef?.caption, inFigure: figureScope != nil) {
            case .onMedia(let caption):
                media(mediaRef, caption: caption)
            case .beneath(let caption):
                VStack(alignment: .leading, spacing: 8) {
                    media(mediaRef, caption: nil)
                    if let caption {
                        BookInlineText(text: document.text(for: caption), style: style, scale: 0.85)
                            .lineSpacing(style.lineSpacing * 0.8)
                            .tint(.lampLink)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        default:
            if leadIn {
                prose(block.content, leadIn: true)
            } else {
                prose(block.content)
            }
        }
    }

    /// A picture or recording, with `caption` as the media view's own line,
    /// or the reader's placeholder for one the book doesn't hold.
    @ViewBuilder
    private func media(_ mediaRef: MediaReference?, caption: String?) -> some View {
        if let mediaRef {
            ModuleMediaView(
                mediaRef: mediaRef,
                moduleId: moduleId,
                caption: caption,
                alignment: block.alignment.flatMap(MediaAlignment.init(rawValue:)) ?? .center
            )
        } else {
            MissingBookMediaView(
                icon: block.type == "image" ? "photo" : "waveform",
                label: caption ?? (block.type == "image" ? "Image unavailable" : "Audio unavailable")
            )
        }
    }

    /// A first word printed in capitals ("IN this, a man…"), as old books
    /// open a chapter, set in small capitals so it reads as the lead-in it
    /// is rather than as shouting.
    private func withSmallCapLeadIn(_ text: AttributedString) -> AttributedString {
        var text = text
        let characters = text.characters
        var end = characters.startIndex
        var letters = 0
        while end < characters.endIndex, characters[end].isLetter {
            guard characters[end].isUppercase else { return text }
            letters += 1
            end = characters.index(after: end)
        }
        guard letters >= 2, end < characters.endIndex, characters[end] == " " else { return text }
        // Only a lead-in if the sentence goes on in lower case.
        let rest = characters[end...].dropFirst().prefix(12)
        guard rest.contains(where: { $0.isLowercase }) else { return text }
        let range = text.startIndex..<end
        text[range].font = style.font().uppercaseSmallCaps()
        text[range].kern = 0.6
        return text
    }

    private func prose(
        _ content: BookAnnotatedText?,
        scale: Double = 1,
        weight: Font.Weight = .regular,
        leadIn: Bool = false
    ) -> some View {
        // Each link run that names its own colour keeps it; the tint covers
        // any that doesn't, which would otherwise take the accent.
        let text = document.text(for: content)
        return BookInlineText(text: leadIn ? withSmallCapLeadIn(text) : text, style: style, scale: scale, weight: weight)
            .lineSpacing(style.lineSpacing * (scale > 1 ? 0.5 : 1))
            .tint(.lampLink)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headingScale: Double {
        switch block.level ?? 2 {
        case 1: 1.45
        case 2: 1.25
        case 3: 1.1
        default: 1.02
        }
    }
}

enum BookListMarker {
    /// Nested items have no top-level index.
    static func text(label: String?, index: Int? = nil, numbered: Bool = false) -> String {
        if let label { return label }
        guard let index else { return "◦" }
        return numbered ? "\(index + 1)." : "•"
    }
}

private struct BookListItemView: View {
    let item: BookListItem
    let marker: String
    let document: BookSectionDocument
    let style: BookTextStyle

    var body: some View {
        VStack(alignment: .leading, spacing: style.fontSize * 0.4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: marker)
                    .font(style.font())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: style.fontSize * 1.2, alignment: .trailing)
                BookInlineText(text: document.text(for: item.content), style: style)
                    .lineSpacing(style.lineSpacing)
                    .tint(.lampLink)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in
                BookListItemView(item: child, marker: BookListMarker.text(label: child.label), document: document, style: style)
                    .padding(.leading, style.fontSize * 1.4)
            }
        }
    }
}

/// A table at the reading width when its columns fit there, with its text
/// wrapping in them. Wider tables scroll sideways, a fixed width to a column:
/// in a sideways scroll a cell would otherwise run its text out on one line.
/// Each cell sits at the column it names (`LampBookTableLayout`), so a row
/// missing a cell keeps the rest under their headings, and reaches down the
/// rows its `rowSpan` names, as far as core's grid lets it. Its legend is
/// drawn under it as a key, and a cell its legend, or its figure's, names
/// by label is tinted with that entry's colour.
private struct BookTableView: View {
    let block: BookContentBlock
    let document: BookSectionDocument
    let style: BookTextStyle
    var scope: BookLegend.Scope = .section

    /// The bands of a wide table near enough the reader's view to draw, and
    /// the height each drawn band came to. A wide table scrolls sideways
    /// inside its own scroll view, where a lazy stack can't see the page's
    /// scroll and builds every band: 593 rows of five stopped the page for
    /// 2.5 s. So its bands are drawn by hand as the page brings them near.
    @State private var reach: Range<Int>?
    @State private var bandHeights: [Int: CGFloat] = [:]
    @State private var plan = BookTablePlan()

    private var key: [BookLegend.Entry] {
        BookLegend.key(block.legend, firstColor: scope.firstColor)
    }

    private var columnCount: Int {
        LampBookTableLayout.resolvedColumnCount(declared: block.columnCount, rows: block.rows)
    }

    /// The narrowest each column can be without breaking a word: its longest
    /// word, measured in the cell's face and a little bolder for headers, and
    /// the cell's padding.
    private var minimumWidths: [CGFloat] {
        let base = UIFont.systemFont(ofSize: style.fontSize * 0.88, weight: .semibold)
        let font = style.typeface == .serif
            ? base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: 0) } ?? base
            : base
        var widths = Array(repeating: CGFloat(0), count: columnCount)
        for row in block.rows {
            for cell in row.cells where cell.columnSpan == 1 && widths.indices.contains(cell.column) {
                for word in cell.content.text.split(whereSeparator: \.isWhitespace) {
                    let width = (String(word) as NSString).size(withAttributes: [.font: font]).width
                    widths[cell.column] = max(widths[cell.column], width.rounded(.up))
                }
            }
        }
        return widths.map { $0 + 20 }
    }

    var body: some View {
        let key = key
        VStack(alignment: .leading, spacing: style.fontSize * 0.6) {
            if columnCount <= 3 {
                grid(.shares(
                    LampBookTableLayout.columnWeights(rows: block.rows, columnCount: columnCount),
                    minimums: minimumWidths
                ), keys: [key, scope.outer])
            } else {
                ScrollView(.horizontal) {
                    grid(.fixed(Self.wideColumn), keys: [key, scope.outer], windowed: true)
                }
                // Drawn on into the margin, so that a table cut off at the edge
                // reads as one that scrolls.
                .scrollClipDisabled()
            }
            if !key.isEmpty {
                BookLegendKeyView(entries: key, document: document, style: style)
            }
        }
    }

    /// Rows drawn together in a long table. Each band is its own grid, so
    /// only the bands on screen are built; the columns, worked out from the
    /// whole table and the width alone, line up from band to band.
    private static let bandRows = 20

    /// Each column of a table too wide to share out the reader's width.
    private static let wideColumn: CGFloat = 200

    /// `windowed` for a table in its own sideways scroll view, whose bands
    /// are drawn as the page brings them near rather than by a lazy stack.
    private func grid(
        _ columns: BookTableGrid.Columns, keys: [[BookLegend.Entry]], windowed: Bool = false
    ) -> some View {
        let columnCount = columnCount
        let made = plan.made(rows: block.rows, columnCount: columnCount, document: document, bandRows: Self.bandRows)
        let bands = made.bands
        return Group {
            if bands.count <= 1 {
                band(made.drawn, from: 0, columns: columns, columnCount: columnCount, keys: keys)
            } else if windowed {
                windowedBands(bands, slices: made.slices, columns: columns, columnCount: columnCount, keys: keys)
            } else {
                // Spaced as the grid spaces its rows, for the same line.
                let slices = made.slices
                LazyVStack(alignment: .leading, spacing: 1) {
                    // Each by its rows, never an Int, which would answer the
                    // reader's jump to a block of that number (Codex).
                    ForEach(Array(zip(bands, slices)), id: \.0) { rows, cells in
                        band(
                            Array(cells),
                            from: rows.lowerBound, columns: columns, columnCount: columnCount, keys: keys
                        )
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
    }

    /// A wide table's bands, those within a screen of the reader's view
    /// drawn and the rest held open at the height each came to, or the
    /// height its rows are likely to come to.
    private func windowedBands(
        _ bands: [Range<Int>],
        slices: [ArraySlice<BookTableFrames.Drawn>],
        columns: BookTableGrid.Columns,
        columnCount: Int,
        keys: [[BookLegend.Entry]]
    ) -> some View {
        let width = CGFloat(columnCount) * Self.wideColumn + CGFloat(max(columnCount - 1, 0))
        // Row by row, never from what other bands came to: a guess that
        // moved as bands were measured moved every band not yet drawn, and
        // with them the rows a reader coming back up the table was reading
        // (Codex). What still moves is one band, by how far its own guess
        // was out, when it is first drawn above the view; LazyVStack keeps
        // a block's top where it was, not the row within it. A jump landing
        // within a screen below such a table may move by the same (Codex):
        // only after a wide table of more than 20 rows, its bands there not
        // yet drawn, and by no more than their guesses were out.
        let likely = plan.likelyRowHeights(
            columnWidth: Self.wideColumn,
            padding: 16 + 1,
            characterWidth: style.fontSize * 0.88 * 0.5,
            lineHeight: style.fontSize * 0.88 * 1.25 + style.lineSpacing * 0.6
        )
        let heights = bands.indices.map { index in
            bandHeights[index] ?? likely[bands[index]].reduce(0, +) - 1
        }
        let reach = reach ?? 0..<1
        return VStack(alignment: .leading, spacing: 1) {
            // By its rows, never an Int (see `grid`).
            ForEach(Array(bands.enumerated()), id: \.element) { index, rows in
                if reach.contains(index) {
                    band(
                        Array(slices[index]),
                        from: rows.lowerBound, columns: columns, columnCount: columnCount, keys: keys
                    )
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bandHeights[index] = $0 }
                } else {
                    Color.clear.frame(width: width, height: heights[index])
                }
            }
        }
        // Only a change in the bands within reach redraws the table, not
        // each step of the page's scroll.
        .onGeometryChange(for: Range<Int>.self) { proxy in
            guard let seen = proxy.bounds(of: .scrollView(axis: .vertical)) else { return 0..<heights.count }
            return BookTableFrames.bands(
                reaching: seen.minY - seen.height, to: seen.maxY + seen.height, heights: heights, spacing: 1
            )
        } action: { self.reach = $0 }
        // Any change of style, not the size alone: spacing and face wrap
        // a cell's words too (Codex).
        .onChange(of: style) { bandHeights = [:] }
    }

    /// Cells of the rows from `first` on, placed as if `first` were the top
    /// row.
    private func band(
        _ drawn: [BookTableFrames.Drawn],
        from first: Int,
        columns: BookTableGrid.Columns,
        columnCount: Int,
        keys: [[BookLegend.Entry]]
    ) -> some View {
        let labelled = keys.contains { !$0.isEmpty }
        return BookTableBand(
            cells: drawn,
            entries: drawn.map { drawn in
                labelled && block.rows.indices.contains(drawn.slot.row)
                    ? BookLegend.entry(for: drawn.cell, in: block.rows[drawn.slot.row], keys: keys)
                    : nil
            },
            first: first,
            columns: columns,
            columnCount: columnCount,
            document: document,
            style: style
        )
        .equatable()
    }
}

/// Some of a book table's rows, drawn as a grid of their own.
///
/// Compared, so that a table redrawn for a band coming into reach, or one
/// measured, leaves the bands already drawn alone: rebuilt each time, the
/// hundred cells of each stopped the page for a third of a second.
private struct BookTableBand: View, Equatable {
    let cells: [BookTableFrames.Drawn]
    /// The legend's entry for each of `cells`, tinting it.
    let entries: [BookLegend.Entry?]
    let first: Int
    let columns: BookTableGrid.Columns
    let columnCount: Int
    let document: BookSectionDocument
    let style: BookTextStyle

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.first == rhs.first && lhs.columnCount == rhs.columnCount && lhs.columns == rhs.columns
            && lhs.style == rhs.style && lhs.document === rhs.document
            && lhs.cells == rhs.cells && lhs.entries == rhs.entries
    }

    var body: some View {
        BookTableGrid(columns: columns, columnCount: columnCount) {
            // By slot, not the cell's Int id, which would answer a jump to a
            // block of that number.
            ForEach(Array(zip(cells, entries)), id: \.0.slot) { drawn, entry in
                let slot = drawn.slot
                cellView(drawn.cell, entry: entry)
                    .layoutValue(key: BookTableSlotKey.self, value: BookTableFrames.Slot(
                        row: slot.row - first, column: slot.column,
                        columnSpan: slot.columnSpan, rowSpan: slot.rowSpan
                    ))
            }
        }
    }

    private func cellView(_ cell: LampBookTableCell?, entry: BookLegend.Entry?) -> some View {
        let isHeader = cell?.isHeader == true
        return BookInlineText(
            text: cell.map { document.text(for: $0.content) } ?? AttributedString(),
            style: style, scale: 0.88, weight: isHeader ? .semibold : .regular
        )
            .lineSpacing(style.lineSpacing * 0.6)
            .tint(.lampLink)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                ZStack {
                    Color(uiColor: isHeader ? .secondarySystemFill : .tertiarySystemFill)
                    // Over the cell's own fill, so a header keeps its shade.
                    if let entry { BookLegendKeyView.tint(for: entry) }
                }
            }
            // What the tint means, for a reader who doesn't see colour.
            .accessibilityValue(entry?.title ?? "")
    }
}

/// A book table cell's slot in its table, for `BookTableGrid` to place it by.
private struct BookTableSlotKey: LayoutValueKey {
    static let defaultValue = BookTableFrames.Slot(row: 0, column: 0, columnSpan: 1, rowSpan: 1)
}

/// A book table's cells at the frames `BookTableFrames` works out, each
/// reaching across its columns and down its rows, with a line between.
private struct BookTableGrid: Layout {
    enum Columns: Equatable {
        /// Shares of the width proposed, each column at least as wide as its
        /// longest word, as far as `BookTableFrames.columnWidths` allows.
        case shares([Double], minimums: [CGFloat])
        /// The same width to every column, whatever is proposed.
        case fixed(CGFloat)
    }

    let columns: Columns
    let columnCount: Int
    var spacing: CGFloat = 1

    /// The narrowest a column is drawn, so that a squeezed one still holds
    /// a letter or two.
    private static let narrowestColumn: CGFloat = 44

    struct Solve {
        let columnWidths: [CGFloat]
        let frames: [CGRect]
        let size: CGSize
    }

    /// A few solves by the width they were made for: a layout pass asks
    /// for the table's size and then places it at the same width, and a
    /// reader turning sideways asks at two.
    struct Cache {
        var solves: [(width: CGFloat?, solve: Solve)] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        solve(width: proposal.width, subviews: subviews, cache: &cache).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let solve = solve(width: proposal.width, subviews: subviews, cache: &cache)
        for (subview, frame) in zip(subviews, solve.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func solve(width proposed: CGFloat?, subviews: Subviews, cache: inout Cache) -> Solve {
        let width = proposed.flatMap { $0.isFinite ? $0 : nil }
        if let cached = cache.solves.first(where: { $0.width == width }) { return cached.solve }

        let columnWidths: [CGFloat]
        switch columns {
        case .fixed(let fixed):
            columnWidths = Array(repeating: fixed, count: columnCount)
        case .shares(let shares, let minimums):
            if let width {
                let available = max(width - spacing * CGFloat(max(shares.count - 1, 0)), 0)
                columnWidths = BookTableFrames.columnWidths(
                    available: available, shares: shares, minimums: minimums, narrowest: Self.narrowestColumn
                )
            } else {
                // Nothing to share out: each column at its longest word.
                columnWidths = minimums.map { max($0, Self.narrowestColumn) }
            }
        }
        let slots = subviews.map { $0[BookTableSlotKey.self] }
        let heights = zip(subviews, slots).map { subview, slot in
            subview.sizeThatFits(ProposedViewSize(
                width: BookTableFrames.width(of: slot, columnWidths: columnWidths, spacing: spacing),
                height: nil
            )).height
        }
        let rowHeights = BookTableFrames.rowHeights(slots: slots, heights: heights, spacing: spacing)
        let solve = Solve(
            columnWidths: columnWidths,
            frames: BookTableFrames.frames(
                slots: slots, columnWidths: columnWidths, rowHeights: rowHeights, spacing: spacing
            ),
            size: BookTableFrames.size(columnWidths: columnWidths, rowHeights: rowHeights, spacing: spacing)
        )
        cache.solves.append((width, solve))
        if cache.solves.count > 4 { cache.solves.removeFirst() }
        return solve
    }
}

/// The section's footnotes at its end, folded away until wanted, for reading
/// them through rather than one marker at a time.
private struct BookSectionFootnotesView: View {
    let document: BookSectionDocument
    let footnotesByID: [String: BookFootnote]
    let style: BookTextStyle
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(document.footnoteIDs, id: \.self) { id in
                    if let footnote = footnotesByID[id] {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(document.styler.footnoteNumbers[id].map { "\($0)." } ?? "•")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: style.fontSize * 1.6, alignment: .trailing)
                            BookInlineText(text: document.styler.text(footnote.content.annotatedText), style: style, scale: 0.85)
                                .lineSpacing(style.lineSpacing * 0.8)
                                .tint(.lampLink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(style.font(0.85))
                    }
                }
            }
            .padding(.top, 12)
        } label: {
            Text("Footnotes (\(document.footnoteIDs.count))")
                .font(style.font(0.94, weight: .semibold))
        }
        // Not the accent: this is the book's apparatus, not a control the
        // reader is being pointed to.
        .tint(Color.primary)
        .padding(.top, 12)
    }
}

private struct MissingBookMediaView: View {
    let icon: String
    let label: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Text Settings

private struct BookTextSettingsView: View {
    @Binding var fontSize: Double
    @Binding var lineSpacing: Double
    @Binding var typeface: LampProseTypeface

    private let sizes = LampTextScale.bookText
    private let spacings = LampTextScale.bookLineSpacing

    private var isDefault: Bool {
        fontSize == sizes.defaultValue && lineSpacing == spacings.defaultValue && typeface == .serif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker("Typeface", selection: $typeface) {
                ForEach(LampProseTypeface.allCases, id: \.self) { typeface in
                    Text(typeface.title).tag(typeface)
                }
            }
            .pickerStyle(.segmented)

            Stepper(value: $fontSize, in: sizes.range, step: sizes.step) {
                LabeledContent("Text Size", value: "\(Int(fontSize.rounded())) pt")
            }
            Stepper(value: $lineSpacing, in: spacings.range, step: spacings.step) {
                LabeledContent("Line Spacing", value: "\(Int(lineSpacing.rounded()))")
            }

            Button("Reset to Defaults") {
                fontSize = sizes.defaultValue
                lineSpacing = spacings.defaultValue
                typeface = .serif
            }
            .disabled(isDefault)
            .frame(maxWidth: .infinity)
        }
        .padding(20)
        .frame(width: 320)
    }
}

// MARK: - Contents

private struct BookContentsView: View {
    let book: BookModule
    let sections: [BookSection]
    let currentSectionID: String?
    /// The open section's headings.
    let headings: [BookSectionHeading]
    let currentBlock: Int
    let bookmarkIDs: Set<String>
    let onSelect: (_ sectionID: String, _ block: Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    /// An unnumbered section's headings (front matter: edition notes,
    /// copyright lines) start folded away, so the chapters lead the list.
    @State private var showsUnnumberedHeadings = false

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The heading the reader is under: the last at or before the first
    /// block on screen.
    private var currentHeading: BookSectionHeading? {
        headings.last { $0.blockIndex <= currentBlock }
    }

    private var bookmarkedSections: [BookSection] {
        sections.filter { bookmarkIDs.contains($0.id) }
    }

    private var minimumDepth: Int { sections.map(\.depth).min() ?? 0 }
    /// Whether any section is numbered, so the number column is kept.
    private var hasNumbers: Bool { sections.contains { !($0.number ?? "").isEmpty } }
    private var minimumLevel: Int { headings.map(\.level).min() ?? 1 }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    Section {
                        NavigationLink {
                            BookDetailsList(book: book)
                        } label: {
                            BookContentsHeader(book: book)
                        }
                        .listRowSeparator(.hidden, edges: .top)
                    }
                    if query.isEmpty {
                        if !bookmarkedSections.isEmpty {
                            Section("Bookmarks") {
                                ForEach(bookmarkedSections) { bookmarkRow($0) }
                            }
                        }
                        // No "Contents" header: the sheet's title already says it.
                        Section {
                            ForEach(sections) { section in
                                sectionRow(section, snippet: nil)
                                if LampExactID.same(section.id, currentSectionID), !headings.isEmpty {
                                    if Self.isNumbered(section) {
                                        ForEach(headings, id: \.blockIndex) { headingRow($0) }
                                    } else {
                                        DisclosureGroup(isExpanded: $showsUnnumberedHeadings) {
                                            ForEach(headings, id: \.blockIndex) { headingRow($0) }
                                        } label: {
                                            Text(headings.count == 1 ? "Show its heading" : "Show its \(headings.count) headings")
                                                .font(.footnote.weight(.medium))
                                                .foregroundStyle(Color.primary.opacity(0.7))
                                        }
                                        .tint(Color.primary.opacity(0.7))
                                        .listRowSeparator(.hidden, edges: .top)
                                        .padding(.leading, 36)
                                        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + 36 }
                                    }
                                }
                            }
                        }
                    } else {
                        searchResults
                    }
                }
                .listStyle(.plain)
                .onAppear {
                    let headingsShown = sections.first { LampExactID.same($0.id, currentSectionID) }.map(Self.isNumbered) ?? false
                    let target = (headingsShown ? currentHeading.map { "heading-\($0.blockIndex)" } : nil) ?? currentSectionID
                    guard let target else { return }
                    DispatchQueue.main.async { proxy.scrollTo(LampExactID(target), anchor: .center) }
                }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            // An opaque bar in the sheet's own colour, so rows scrolled under
            // the title and search field are hidden rather than ghosting.
            .toolbarBackground(LampTheme.sheetBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            // At the top, under the title, so the field never floats over
            // the last chapters of the list.
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search this book")
            .environment(\.defaultMinListRowHeight, 30)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        let headingMatches = headings.filter { $0.title.localizedCaseInsensitiveContains(query) }
        let sectionMatches = sections.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.subtitle?.localizedCaseInsensitiveContains(query) == true
                || $0.searchText.localizedCaseInsensitiveContains(query)
        }
        if headingMatches.isEmpty && sectionMatches.isEmpty {
            ContentUnavailableView.search(text: query)
        }
        if !headingMatches.isEmpty {
            Section("Headings") {
                ForEach(headingMatches, id: \.blockIndex) { headingRow($0) }
            }
        }
        if !sectionMatches.isEmpty {
            Section("Sections") {
                ForEach(sectionMatches) { section in
                    let titleMatches = section.title.localizedCaseInsensitiveContains(query)
                    sectionRow(section, snippet: titleMatches ? nil : Self.snippet(in: section.searchText, matching: query))
                }
            }
        }
    }

    private func sectionRow(_ section: BookSection, snippet: AttributedString?) -> some View {
        let isCurrent = LampExactID.same(section.id, currentSectionID)
        return Button {
            onSelect(section.id, -1)
        } label: {
            // The number in a column of its own, so titles align and a row
            // is one line tall rather than two.
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if hasNumbers || isCurrent {
                    // Where the reader is: a small marker in the number's
                    // place, not a coloured band that reads as a selection.
                    Group {
                        if isCurrent {
                            Image(systemName: "book.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tint)
                                .accessibilityLabel("Reading")
                        } else {
                            Text(section.number ?? "")
                                .font(.subheadline.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(LampTheme.caption)
                        }
                    }
                    .frame(minWidth: 24, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(section.title)
                        .font(.body.weight(isCurrent || section.sectionType == "part" ? .semibold : .regular))
                        .foregroundStyle(Color.primary)
                    if let subtitle = section.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let snippet {
                        Text(snippet)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                Spacer(minLength: 0)
                if bookmarkIDs.contains(section.id) {
                    Image(systemName: "bookmark.fill")
                        .font(.caption)
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Bookmarked")
                }
            }
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, CGFloat(max(section.depth - minimumDepth, 0)) * 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(LampExactID(section.id))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    static func isNumbered(_ section: BookSection) -> Bool {
        !(section.number ?? "").isEmpty
    }

    /// Without the row ID the contents scrolls to: the section's own row has
    /// it.
    private func bookmarkRow(_ section: BookSection) -> some View {
        Button {
            onSelect(section.id, -1)
        } label: {
            Label {
                Text(section.title).foregroundStyle(.primary)
            } icon: {
                Image(systemName: "bookmark.fill").foregroundStyle(.tint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func headingRow(_ heading: BookSectionHeading) -> some View {
        let isCurrent = heading.blockIndex == currentHeading?.blockIndex
        // A heading within the open section: smaller, set in from a rule,
        // so it reads as part of the section above and not as a chapter.
        return Button {
            if let currentSectionID { onSelect(currentSectionID, heading.blockIndex) }
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(isCurrent ? Color.accentColor : Color.secondary.opacity(0.35))
                    .frame(width: 2)
                Text(heading.title)
                    .font(.footnote.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.accentColor : LampTheme.caption)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 30)
            .padding(.leading, (hasNumbers ? 36 : 0) + CGFloat(max(heading.level - minimumLevel, 0)) * 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Tight and unruled, so a section's headings hang from it as one
        // block rather than standing as chapters of their own.
        .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 2, trailing: 20))
        .listRowSeparator(.hidden)
        .id(LampExactID("heading-\(heading.blockIndex)"))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    /// A line of a section's text around the first match, the match in bold.
    private static func snippet(in text: String, matching query: String) -> AttributedString? {
        guard let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return nil
        }
        let start = text.index(match.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 90, limitedBy: text.endIndex) ?? text.endIndex
        func plain(_ part: Substring) -> AttributedString {
            AttributedString(part.replacingOccurrences(of: "\n", with: " "))
        }
        var result = AttributedString(start > text.startIndex ? "…" : "")
        result += plain(text[start..<match.lowerBound])
        var found = plain(text[match])
        found.inlinePresentationIntent = .stronglyEmphasized
        found.foregroundColor = Color.primary
        result += found
        result += plain(text[match.upperBound..<end])
        if end < text.endIndex { result += AttributedString("…") }
        return result
    }
}

private struct BookContentsHeader: View {
    let book: BookModule

    var body: some View {
        HStack(spacing: 12) {
            BookCover(book: book, compact: true)
                .frame(width: 36, height: 54)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                if let author = book.author, !author.isEmpty {
                    Text(author)
                        .font(.footnote)
                        .foregroundStyle(LampTheme.caption)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
            Text("Details")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.primary.opacity(0.7))
        }
        .padding(.vertical, 2)
    }
}

private struct BookDetailsList: View {
    let book: BookModule

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 7) {
                    Text(book.title).font(.title2.bold())
                    if let subtitle = book.subtitle { Text(subtitle).foregroundStyle(.secondary) }
                    if let description = book.description { Text(description).padding(.top, 4) }
                }
                .padding(.vertical, 5)
            }
            Section("Publication") {
                detail("Author", book.author)
                detail("Editor", book.editor)
                detail("Publisher", book.publisher)
                detail("Year", book.year.map(String.init))
                detail("Edition", book.edition)
                detail("ISBN", book.isbn)
                detail("Language", book.language)
            }
            if !book.tags.isEmpty {
                Section("Tags") { Text(book.tags.joined(separator: " • ")) }
            }
            if book.copyright != nil || book.license != nil {
                Section("Rights") {
                    if let copyright = book.copyright { Text(copyright) }
                    if let license = book.license { Text(license).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle("About This Book")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func detail(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(label, value: value)
        }
    }
}

// MARK: - Footnote

private struct BookFootnoteSheet: View {
    let footnote: BookFootnote
    let number: Int?
    let styler: BookTextStyler
    let style: BookTextStyle
    let references: BookReaderReferences
    private var translationID: String { references.held(references.preferred) }
    let openReader: (Int) -> Void
    /// Hands a place a link in the footnote names to the reader, which
    /// closes the sheet to open it.
    let openPlace: (BookPlaceLink) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var preview: PreviewSheetState?
    @Environment(\.readerLexicon) private var readerLexicon
    @Environment(\.leaveStudySheet) private var leaveStudySheet
    @State private var strongs: BookStrongsDestination?
    @State private var places = ModulePlaceOpener()
    /// The note sheet a commentary link in the footnote opened, over it.
    @State private var linkPage: CommentaryLinkPage?
    @State private var articlePlace: DictionaryArticlePlace?
    /// A front-matter section a link names that isn't here.
    @State private var placeAlert: BookPlaceAlert?

    var body: some View {
        NavigationStack {
            ScrollView {
                BookInlineText(text: styler.text(footnote.content.annotatedText), style: style, scale: 0.94)
                    .lineSpacing(style.lineSpacing)
                    .tint(.lampLink)
                    .textSelection(.enabled)
                    .frame(maxWidth: 680, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .navigationTitle(number.map { "Footnote \($0)" } ?? "Footnote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onDisappear { places.cancel() }
        .environment(\.openURL, OpenURLAction { url in
            places.cancelDictionary()
            let link = ModuleTextLink(url)
            switch link {
            case .bookPlace(let place):
                openPlace(place)
            case .passage(let reference, let endReference, let translationID):
                showPassage(reference, through: endReference, translationID: translationID.map(references.held))
            case .dictionaryPlace(let link):
                places.openDictionary(link, url: url, local: { articlePlace = $0 }, web: { UIApplication.shared.open($0) })
            case .commentaryPlace(let place):
                // Its note over the footnote; its passage in the footnote's
                // preview, in Lamp's numbering.
                places.commentaries.open(place, fontSize: Double(LampToolText.current.size)) { opening in
                    if let page = opening.page {
                        linkPage = page
                    } else if let alert = opening.alert {
                        placeAlert = alert
                    } else if case .passage(let reference, let endReference) = opening {
                        showPassage(reference, through: endReference, translationID: nil)
                    }
                }
            case .strongs(let key):
                let destination = BookStrongsDestination(key: key)
                readerLexicon.open(destination.lookup(translationID), leaving: leaveStudySheet) { strongs = destination }
            case .footnote, .writing, .nothing:
                // A marker for another footnote, inside this one, goes nowhere.
                break
            case .web:
                return .systemAction
            }
            return .handled
        })
        .lampSheet(item: $preview) { _ in
            PreviewSheet(state: $preview, translationId: translationID, onNavigateToVerse: openReader, namedByLamp: true)
        }
        .dictionaryArticleSheet($articlePlace, translationID: translationID, onNavigateToVerse: openReader)
        .lampSheet(item: $linkPage) { page in
            CommentaryLinkSheet(root: page, translationID: translationID, onNavigateToVerse: openReader)
        }
        .bookPlaceAlert($placeAlert)
        .lampSheet(item: $strongs) { destination in
            LexiconSheetView(
                lookup: destination.lookup(translationID),
                translationId: translationID
            )
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func showPassage(_ reference: Int, through endReference: Int?, translationID: String?) {
        let item = PreviewItem.verse(
            index: 0,
            verseId: reference,
            endVerseId: endReference,
            displayText: "",
            translationId: translationID
        )
        preview = PreviewSheetState(currentItem: item, allItems: [item])
    }
}

// MARK: - Generated Cover

/// A cover for a book without a cover image, set as a printed cloth cover
/// is: its colours, a spine shadow, the title in serif and the author below.
/// At small sizes only the title's initial fits, so that is all it shows.
struct LampGeneratedCover: View {
    let id: String
    let title: String
    let author: String?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let pair = LampArtPalette.pair(for: id)
            let isSmall = width < 90
            ZStack {
                LinearGradient(colors: [pair.top, pair.bottom], startPoint: .top, endPoint: .bottom)
                // The spine: a darker edge and a highlight beside it.
                HStack(spacing: 0) {
                    LinearGradient(
                        colors: [.black.opacity(0.28), .black.opacity(0.0)],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: max(width * 0.07, 3))
                    Rectangle().fill(.white.opacity(0.10)).frame(width: 1)
                    Spacer(minLength: 0)
                }
                if isSmall {
                    Text(String(title.prefix(1)))
                        .font(.system(size: width * 0.46, weight: .semibold, design: .serif))
                        .foregroundStyle(Color(red: 0.98, green: 0.95, blue: 0.88))
                } else {
                    VStack(spacing: width * 0.05) {
                        Rectangle()
                            .fill(Color(red: 0.98, green: 0.92, blue: 0.78).opacity(0.7))
                            .frame(width: width * 0.22, height: 1)
                        Text(title)
                            .font(.system(size: width * 0.115, weight: .semibold, design: .serif))
                            .multilineTextAlignment(.center)
                            .lineLimit(5)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(Color(red: 0.99, green: 0.96, blue: 0.89))
                        Rectangle()
                            .fill(Color(red: 0.98, green: 0.92, blue: 0.78).opacity(0.7))
                            .frame(width: width * 0.22, height: 1)
                        Spacer(minLength: 0)
                        if let author, !author.isEmpty {
                            Text(author.uppercased())
                                .font(.system(size: width * 0.062, weight: .medium, design: .serif))
                                .tracking(width * 0.008)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .foregroundStyle(Color(red: 0.98, green: 0.92, blue: 0.78).opacity(0.9))
                        }
                    }
                    .padding(.top, width * 0.2)
                    .padding(.bottom, width * 0.12)
                    .padding(.leading, width * 0.13)
                    .padding(.trailing, width * 0.09)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

extension View {
    /// Pull to refresh that first asks the library for what other devices
    /// changed, waiting for that pass (`syncForRefresh`), then reads the list
    /// again.
    func refreshableBySync(then reload: @escaping () async -> Void) -> some View {
        refreshable {
            await SyncCoordinator.shared.syncForRefresh()
            // A pull let go of reads nothing; its pass goes on.
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    /// An empty state the pull to refresh can reach: in a scroll view, as
    /// tall as the screen.
    func scrollableForPull() -> some View {
        ScrollView {
            containerRelativeFrame([.horizontal, .vertical])
        }
    }
}

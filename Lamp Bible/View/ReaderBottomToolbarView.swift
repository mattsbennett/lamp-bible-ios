//
//  ReaderPlanToolbar.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2024-01-08.
//

import SwiftUI

enum BottomToolbarMode: String {
    case navigation = "navigation"
    case history = "history"
    case search = "search"
    case plan = "plan"

    var label: String {
        switch self {
        case .navigation: return "Navigate"
        case .history: return "History"
        case .search: return "Search"
        case .plan: return "Plan"
        }
    }

    var icon: String {
        switch self {
        case .navigation: return "book.pages"
        case .history: return "clock.arrow.circlepath"
        case .search: return "magnifyingglass"
        case .plan: return "book.fill"
        }
    }
}

//// MARK: - Reading Plan Toolbar

struct ReadingPlanToolbarView: ToolbarContent {
    @Binding var readingMetaData: [ReadingMetaData]
    @Binding var currentReadingIndex: Int
    @Binding var date: Date

    var body: some ToolbarContent {
        if readingMetaData.count > 1 {
            ToolbarItem(placement: .bottomBar) {
                Button(action: {
                    currentReadingIndex -= 1
                }) {
                    Image(systemName: "chevron.left")
                }
                .frame(width: 36, height: 36)
                .disabled(currentReadingIndex == 0)
            }
        }
        ToolbarItem(placement: .bottomBar) {
            Spacer()
        }
        ToolbarItem(placement: .bottomBar) {
            VStack {
                HStack {
                    Text(date, format: .dateTime.weekday().day().month())
                    Divider()
                    Text("Portion")
                        .padding(.trailing, -3)
                    ForEach(0..<currentReadingIndex + 1, id: \.self) { _ in
                        Image("lampflame.fill")
                            .font(.system(size: 11))
                            .padding(.trailing, -11)
                            .padding(.leading, -3)
                    }
                }
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .frame(maxWidth: .infinity)
                Text(readingMetaData[currentReadingIndex].description)
                    .font(.system(size: 16))
            }
            .padding(.top, 2.5)
            .padding(.bottom, 2.5)
        }
        ToolbarItem(placement: .bottomBar) {
            Spacer()
        }
        if readingMetaData.count > 1 {
            ToolbarItem(placement: .bottomBar) {
                Button(action: {
                    currentReadingIndex += 1
                }) {
                    Image(systemName: "chevron.right")
                }
                .frame(width: 36, height: 36)
                .disabled(currentReadingIndex == readingMetaData.count - 1)
            }
        }
    }
}

/// MARK: - Mode Button Toolbar Item

struct ModeMenuButton: View {
    @Binding var toolbarMode: BottomToolbarMode
    let translationAbbreviation: String
    let hasPlanReadings: Bool
    let date: Date

    private func menuLabel(for mode: BottomToolbarMode) -> String {
        switch mode {
        case .navigation: return "Navigate Chapter/Book"
        case .history: return "History"
        case .search: return "Search \(translationAbbreviation)"
        case .plan:
            if Calendar.current.isDateInToday(date) {
                return "Readings (Today)"
            } else {
                let formatter = DateFormatter()
                formatter.dateFormat = "MMM d"
                return "Readings (\(formatter.string(from: date)))"
            }
        }
    }

    private var availableModes: [BottomToolbarMode] {
        // Menu displays bottom-to-top, so reverse order for: Search, History, Navigate, Readings
        var modes: [BottomToolbarMode] = []
        if hasPlanReadings {
            modes.append(.plan)  // Readings at bottom of menu
        }
        modes.append(contentsOf: [.navigation, .history, .search])  // Search at top
        return modes
    }

    var body: some View {
        Menu {
            ForEach(availableModes, id: \.self) { mode in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        toolbarMode = mode
                    }
                } label: {
                    Label(menuLabel(for: mode), systemImage: mode.icon)
                }
            }
        } label: {
            Image(systemName: toolbarMode.icon)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .frame(width: 36, height: 36)
    }
}

// MARK: - Search Mode Toolbar


// MARK: - Inline Search Bar

struct InlineSearchBar: View {
    @Binding var text: String
    let placeholder: String
    let onSubmit: () -> Void
    /// Told whether the field has the keyboard, for a bar that has to rise
    /// over it itself.
    var isFocused: Binding<Bool> = .constant(false)
    @State private var isKeyboardVisible: Bool = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField(text: $text, prompt: Text(placeholder).foregroundStyle(LampTheme.caption)) {
                Text(placeholder)
            }
                .focused($fieldFocused)
                .onChange(of: fieldFocused) { _, focused in isFocused.wrappedValue = focused }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    if !text.isEmpty {
                        onSubmit()
                    }
                }

            // Show clear button when keyboard is open, search button when not
            if isKeyboardVisible {
                Button {
                    text = ""
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 15))
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    onSubmit()
                } label: {
                    Image(systemName: "arrow.down.left.and.arrow.up.right")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 15))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isKeyboardVisible = false
        }
    }
}

// MARK: - Navigation Mode Toolbar


// MARK: - History Mode Toolbar


// MARK: - Navigation Toolbar Content

struct NavigationToolbarContent: View {
    let currentBook: Int
    let currentChapter: Int
    let firstBook: Int
    let firstChapter: Int
    let lastBook: Int
    let lastChapter: Int
    let loadPrev: () -> Void
    let loadNext: () -> Void
    let loadPrevBook: () -> Void
    let loadNextBook: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Chapter navigation (up/down)
            Button(action: loadPrev) {
                Image(systemName: "chevron.up")
                    .frame(width: 36, height: 36)
            }
            .disabled(currentBook == firstBook && currentChapter == firstChapter)

            Text("Ch.")
                .font(.caption)
                .fixedSize()

            Button(action: loadNext) {
                Image(systemName: "chevron.down")
                    .frame(width: 36, height: 36)
            }
            .disabled(currentBook == lastBook && currentChapter == lastChapter)

            Spacer()

            // Book navigation (left/right)
            Button(action: loadPrevBook) {
                Image(systemName: "chevron.left")
                    .frame(width: 36, height: 36)
            }
            .disabled(currentBook == firstBook)

            Text("Bk.")
                .font(.caption)
                .fixedSize()

            Button(action: loadNextBook) {
                Image(systemName: "chevron.right")
                    .frame(width: 36, height: 36)
            }
            .disabled(currentBook == lastBook)
        }
        .frame(height: 36)
    }
}

// MARK: - History Toolbar Content

struct HistoryToolbarContent: View {
    let currentVerseId: Int
    /// The translation being read, whose book names the list uses.
    var translationId: String? = nil
    let navigateToVerseId: (Int) -> Void
    @ObservedObject private var history = NavigationHistory.shared
    @State private var showingHistoryList: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if let verseId = history.goBack(savingPosition: currentVerseId) {
                    navigateToVerseId(verseId)
                }
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 36, height: 36)
            }
            .disabled(!history.canGoBack)

            Spacer()

            // History indicator - tap to show full list
            if history.history.count > 0 {
                Button {
                    showingHistoryList = true
                } label: {
                    Text("\(history.currentIndex + 1) of \(history.history.count)")
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                }
                .popover(isPresented: $showingHistoryList) {
                    HistoryListPopover(
                        currentVerseId: currentVerseId,
                        translationId: translationId,
                        navigateToVerseId: { verseId in
                            showingHistoryList = false
                            navigateToVerseId(verseId)
                        }
                    )
                }
            }

            Spacer()

            Button {
                if let verseId = history.goForward(savingPosition: currentVerseId) {
                    navigateToVerseId(verseId)
                }
            } label: {
                Image(systemName: "chevron.right")
                    .frame(width: 36, height: 36)
            }
            .disabled(!history.canGoForward)
        }
        .frame(height: 36)
    }
}

// MARK: - History List Popover

struct HistoryListPopover: View {
    let currentVerseId: Int
    var translationId: String? = nil
    let navigateToVerseId: (Int) -> Void
    @ObservedObject private var history = NavigationHistory.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("History")
                .font(.headline)
                .padding()

            Divider()

            if history.history.isEmpty {
                Text("No history yet")
                    .foregroundStyle(.secondary)
                    .padding()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(history.allHistory(translationId: translationId), id: \.index) { item in
                                Button {
                                    if let verseId = history.goToIndex(item.index, savingPosition: currentVerseId) {
                                        navigateToVerseId(verseId)
                                    }
                                } label: {
                                    HStack {
                                        Text(item.description)
                                            .foregroundStyle(item.index == history.currentIndex ? .primary : .secondary)
                                        Spacer()
                                        if item.index == history.currentIndex {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(.tint)
                                        }
                                    }
                                    .padding(.horizontal)
                                    .padding(.vertical, 10)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(item.index)

                                if item.index < history.history.count - 1 {
                                    Divider()
                                        .padding(.leading)
                                }
                            }
                        }
                    }
                    .onAppear {
                        // Scroll to current position
                        proxy.scrollTo(history.currentIndex, anchor: .center)
                    }
                }
            }
        }
        .frame(minWidth: 200, maxWidth: 280)
        .frame(maxHeight: 300)
        .presentationCompactAdaptation(.popover)
    }
}

// MARK: - Plan Data for Toolbar

struct PlanWithReadings: Equatable {
    let id: String
    let name: String
    let readings: [ReadingMetaData]

    static func == (lhs: PlanWithReadings, rhs: PlanWithReadings) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Plan Mode Toolbar Items


/// The reader's bottom bar in the system's bottom toolbar, where it sits when
/// nothing lies beside the reader. The whole bar is one `ToolbarItem`.
///
/// Split across several items it could not be sized: each is laid out at its
/// ideal size, so a `TextField` came out narrow and `maxWidth: .infinity` was
/// discarded. Giving one of them an explicit width instead pushed the row past
/// what the bar could fit, and the system collapsed the lot into an overflow
/// menu. As a single item there is one width to set, and a plain `HStack`
/// distributes it.
struct ReaderBottomToolbarView: ToolbarContent {
    let bar: ReaderBottomBar

    var body: some ToolbarContent {
        // The toolbar's own glass, over the verses: an opaque capsule of the
        // bar's own read as a slab across the page.
        ToolbarItem(placement: .bottomBar) {
            bar
        }
    }
}

/// The reader's bottom bar: the mode button and what the mode shows.
struct ReaderBottomBar: View {
    @Binding var readingMetaData: [ReadingMetaData]?
    @Binding var date: Date
    @Binding var translationId: String
    @Binding var translationAbbreviation: String
    @Binding var currentVerseId: Int
    @Binding var showingSearch: Bool
    @Binding var searchText: String
    @Binding var toolbarMode: BottomToolbarMode
    let plansWithReadings: [PlanWithReadings]
    let availableWidth: CGFloat
    let loadPrev: () -> Void
    let loadNext: () -> Void
    let loadPrevBook: () -> Void
    let loadNextBook: () -> Void
    let navigateToVerseId: (Int) -> Void
    /// The narrowest the bar is laid out. The system's toolbar needs a floor;
    /// in the reader's column beside a panel it fits the column instead.
    var minimumWidth: CGFloat = 240
    /// Whether the search field has the keyboard.
    var searchFocused: Binding<Bool> = .constant(false)

    private var hasPlanReadings: Bool {
        !plansWithReadings.isEmpty
    }

    private var currentBook: Int { currentVerseId / 1000000 }
    private var currentChapter: Int { (currentVerseId % 1000000) / 1000 }
    /// The first and last books the translation has: Genesis to Malachi in
    /// the Brenton Septuagint, Matthew to Revelation in TAGNT.
    private var coverage: [Int: Int] {
        TranslationDatabase.shared.chapterCounts(translationId: translationId)
    }
    private var firstBook: Int { coverage.keys.min() ?? 1 }
    private var firstChapter: Int { 1 }
    private var lastBook: Int { coverage.keys.max() ?? 66 }
    private var lastChapter: Int { coverage[lastBook] ?? 22 }

    var body: some View {
        HStack(spacing: 8) {
            ModeMenuButton(
                toolbarMode: $toolbarMode,
                translationAbbreviation: translationAbbreviation,
                hasPlanReadings: hasPlanReadings,
                date: date
            )

            modeSpecificContent
        }
        .frame(width: barWidth)
    }

    /// Width for the bar's contents. Deliberately conservative: overshooting does
    /// not merely look wrong, it makes the system hide every control behind an
    /// overflow menu, so the reserve covers the bar's own insets with room spare.
    private var barWidth: CGFloat {
        min(max(availableWidth - 64, minimumWidth), 620)
    }

    @ViewBuilder
    private var modeSpecificContent: some View {
        switch toolbarMode {
        case .navigation:
            NavigationToolbarContent(
                currentBook: currentBook,
                currentChapter: currentChapter,
                firstBook: firstBook,
                firstChapter: firstChapter,
                lastBook: lastBook,
                lastChapter: lastChapter,
                loadPrev: loadPrev,
                loadNext: loadNext,
                loadPrevBook: loadPrevBook,
                loadNextBook: loadNextBook
            )
            .frame(maxWidth: .infinity)
        case .history:
            HistoryToolbarContent(
                currentVerseId: currentVerseId,
                translationId: translationId,
                navigateToVerseId: navigateToVerseId
            )
            .frame(maxWidth: .infinity)
        case .search:
            InlineSearchBar(
                text: $searchText,
                placeholder: "Search \(translationAbbreviation)",
                onSubmit: { showingSearch = true },
                isFocused: searchFocused
            )
            .frame(maxWidth: .infinity)
        case .plan:
            // The bar is hidden in plan mode; the reader's title carries
            // the plan's controls (`PlanReadingSheet`).
            EmptyView()
        }
    }
}

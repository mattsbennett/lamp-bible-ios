//
//  SplitReaderView.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-27.
//

import Foundation
import SwiftUI
import GRDB

extension View {
    @MainActor
    func localStudySheet(_ navigator: AppNavigator, lexicon: PhoneLexiconRoute) -> some View {
        navigates(with: navigator)
            .environment(\.readerLexicon, lexicon)
            .environment(\.leaveStudySheet, StudySheetExit { navigator.popToRoot() })
    }
}

/// Tracks who initiated the most recent scroll to prevent feedback loops
/// Used by ReaderView for legacy compatibility
enum ScrollOrigin: Equatable {
    case none
    case bible
    case toolPanel
}

/// Preference key to track divider position for overlay alignment
struct DividerPositionKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct SplitReaderView: View {
    @Binding var date: Date
    var readingMetaData: [ReadingMetaData]?
    @State var openingNotesModule: String? = nil
    var initialVerseId: Int? = nil
    var initialTranslationId: String? = nil  // GRDB translation ID
    var initialToolbarMode: BottomToolbarMode? = nil
    /// The reading `initialVerseId` was chosen from, in plan mode: plans can
    /// share a passage, and the reading opens in the one it was tapped in.
    var initialReading: PlanReadingLink? = nil

    @State private var requestScrollToVerseId: Int? = nil
    @State private var requestScrollAnimated: Bool = true
    @SceneStorage("readerCurrentVerseId") private var currentVerseId: Int = 1001001
    @SceneStorage("readerTranslationId") private var currentTranslationId: String = ""
    @AppStorage("toolPanelScrollLinked") private var isScrollLinked: Bool = true
    @AppStorage("notesPanelVisible") private var notesPanelVisible: Bool = false
    @AppStorage("notesPanelOrientation") private var notesPanelOrientation: String = "bottom"
    private let pane = PhoneStudyPane.shared
    @State private var verseSource = PhoneVerseSource()
    /// This reader's own highlights, which both panes draw. Another window,
    /// or a reader beneath this one, has another.
    @StateObject private var highlightManager = HighlightManager(writes: .shared)
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @State private var localStudy = AppNavigator()
    @AppStorage("toolFontSize") private var toolFontSize: Int = 16
    @AppStorage("selectedNotesModuleId") private var notesModuleId: String = "notes"
    @AppStorage("selectedCommentarySeries") private var selectedCommentarySeries: String = ""
    @State private var hasUserScrolled: Bool = false
    @State private var toolbarsHidden: Bool = false
    /// Shared by both panes so a scroll in either collapses both headers.
    @State private var toolbarsCollapsed: Bool = false
    /// The verse, by its whole reference, the tool panel is to open a note on.
    @State private var pendingAddNoteVerse: Int? = nil
    @State private var highlightError: String?

    // Available modules for tool selection in horizontal split
    @State private var notesModules: [Module] = []
    @State private var commentarySeries: [String] = []
    @State private var toolRevision = 0

    // Derived from currentVerseId - always in sync
    private var currentBook: Int {
        currentVerseId / 1000000
    }
    private var currentChapter: Int {
        (currentVerseId % 1000000) / 1000
    }
    private var currentVerse: Int {
        currentVerseId % 1000
    }

    /// Chapter range for multi-chapter plan readings (same book only).
    /// Returns (startChapter, endChapter) when the current reading spans multiple chapters.
    private var currentReadingChapterRange: (start: Int, end: Int)? {
        guard let readings = readingMetaData else { return nil }
        for reading in readings {
            if currentVerseId >= reading.sv && currentVerseId <= reading.ev {
                let startChapter = (reading.sv % 1000000) / 1000
                let endChapter = (reading.ev % 1000000) / 1000
                let startBook = reading.sv / 1000000
                let endBook = reading.ev / 1000000
                // Only for same-book, multi-chapter readings
                if startBook == endBook && endChapter > startChapter {
                    return (start: startChapter, end: endChapter)
                }
                return nil
            }
        }
        return nil
    }

    // Resizable panel state - persisted across sessions
    @SceneStorage("toolPanelBottomHeightV2") private var storedBottomPanelHeight: Double = 0
    @SceneStorage("toolPanelRightWidthV2") private var storedRightPanelWidth: Double = 0
    @State private var bottomPanelHeight: CGFloat = 0
    @State private var rightPanelWidth: CGFloat = 350

    // Divider position tracking for overlay alignment
    @State private var dividerY: CGFloat = 0
    /// The divider is dragged far enough that letting go closes the panel.
    @State private var panelDragWouldClose = false
    /// While a note or Chat is being typed with the keyboard up, the space
    /// above the keyboard is too little for both panes, and the panel takes it.
    @StateObject private var noteEditorFocus = NoteEditorFocus()
    @ObservedObject private var noteKeyboard = NoteKeyboard.shared
    @State private var keyboardHeight: CGFloat = 0
    /// A request in the chat waits on the reader (`AgentRequestWaitingKey`):
    /// the bottom panel is raised for its card while it does.
    @State private var requestWaits = false
    /// The bottom panel's height before a waiting request raised it, and the
    /// height it was raised to: put back once nothing waits, unless dragged
    /// since.
    @State private var raisedForRequest: (from: CGFloat, to: CGFloat)?

    /// The bottom panel takes the whole space above the keyboard: the split
    /// then lays itself out around the keyboard, so the panel inside it does
    /// not make room for the keyboard a second time.
    private var notesTakeTheSpace: Bool {
        notesPanelVisible
            && noteEditorFocus.takesTheSpace(keyboardIsUp: keyboardHeight > 0, isOnScreen: noteKeyboard.isOnScreen)
            && effectiveOrientation != "right"
    }

    private var showsRightPanel: Bool { notesPanelVisible && effectiveOrientation == "right" }
    private var showsBottomPanel: Bool { notesPanelVisible && effectiveOrientation != "right" }

    @Environment(\.horizontalSizeClass) var horizontalSizeClass

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    private var effectiveOrientation: String {
        // On iPhone (compact), always use bottom
        if isCompact {
            return "bottom"
        }
        return notesPanelOrientation
    }

    /// True when tool panel is visible and in horizontal (right-side) split mode
    private var isHorizontalSplit: Bool {
        notesPanelVisible && effectiveOrientation == "right"
    }

    /// Display name for current tool panel mode
    private var currentToolDisplayName: String {
        switch pane.mode {
        case .pinned: return pane.study.pinned?.title ?? "Pin"
        case .verse: return "Verse"
        case .lexicon: return "Lexicon"
        case .notes:
            return "Notes"
        case .commentary:
            return selectedCommentarySeries.isEmpty ? "Commentary" : selectedCommentarySeries
        }
    }

    // Minimum and maximum sizes for panels
    private let minPanelSize: CGFloat = 150
    private let maxPanelRatio: CGFloat = 0.7

    var body: some View {
        // One layout whether or not the panel shows, with the reader in the
        // same place in it, so opening, closing or moving the panel keeps the
        // reader itself: its scroll position, chapter and plan reading. Two
        // layouts, one with the panel and one without, made a new reader at
        // each change, which reloaded the chapter at its top.
        let lexicon = PhoneLexiconRoute(pane: pane, visible: notesPanelVisible)
        splitView
        .environment(\.openingNotesModule, $openingNotesModule)
        .environment(\.studyNavigator, navigator ?? localStudy)
        .environment(\.readerLexicon, lexicon)
        .onChange(of: notesPanelVisible && pane.mode == .lexicon && !pane.study.isChatOpen) { _, showing in
            if !showing { NotificationCenter.default.post(name: .lampLookedUpWordDismissed, object: nil) }
        }
        .environment(\.leaveStudySheet, nil)
        // A passage pushed inside a full-screen book owns its own stack.
        // Keep the pin’s destinations local there so Back returns to this passage.
        .lampSheet(isPresented: Binding(
            get: { localStudy.currentPlace == .dictionaries || localStudy.currentPlace == .writing },
            set: { if !$0 { localStudy.popToRoot() } }
        )) {
            NavigationStack {
                if case .writing(let writing) = localStudy.path.last {
                    DevotionalView(linked: writing.linked,
                                   closeHost: { localStudy.popToRoot() })
                        .opensLinksOver()
                } else {
                    localDictionaries
                }
            }
            .localStudySheet(localStudy, lexicon: lexicon)
        }
        .onChange(of: localStudy.path) {
            if case .passage(let passage) = localStudy.path.last {
                if let verse = passage.verseID { requestScrollToVerseId = verse }
                localStudy.popToRoot()
            }
        }
        // Ensure content/background extends behind any bottom toolbar so we don't
        // see the underlying window's black background.
        .background(LampTheme.readerBackground)
        .ignoresSafeArea(.container, edges: .bottom)
        .alert("Couldn’t Highlight the Verse", isPresented: Binding(
            get: { highlightError != nil },
            set: { if !$0 { highlightError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(highlightError ?? "")
        }
        .onAppear {
            // Enable scroll linking after initial load completes
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                hasUserScrolled = true
            }
        }
        .modifier(AddNoteRequest(verse: $pendingAddNoteVerse, place: currentVerseId, isPanelVisible: notesPanelVisible))
        .onChange(of: pane.reveal) {
            toolbarsHidden = false
            toolbarsCollapsed = false
        }
        .task(id: toolRevision) { await loadToolModules() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            let changed = LibraryModulesChange.types(in: notification)
            if changed.contains(.commentary) { commentarySeries = [] }
            if changed.contains(.commentary) || (changed.contains(.notes) && ModuleDatabase.shared.isClaimed(.notes)) {
                toolRevision &+= 1
            }
        }
        // Note: Scroll sync is now handled entirely by UIKit via ReaderScrollSpy and ScrollSyncCoordinator
    }

    @ViewBuilder private var localDictionaries: some View {
        let close = { localStudy.popToRoot() }
        if case .dictionaryEntry(let place, let selection) = localStudy.path.last {
            DictionariesView(place: place, selection: selection, close: close)
                .id(place)
        } else {
            DictionariesView(close: close)
        }
    }

    /// These are all database reads. `.task` runs on the main actor, so without
    /// the hop below they'd block the first frame of the reader.
    private func loadToolModules() async {
        let revision = toolRevision
        let loaded = await Task.detached(priority: .userInitiated) {
            let user = ModuleDatabase.shared
            if user.isClaimed(.notes), user.phone.editableNotes == nil {
                await user.refreshNotesList()
            }
            let notes = (try? user.registry.getAllModules(type: .notes)) ?? []
            var series = await ToolPanelView.commentarySeriesList(bundled: .shared, user: user)
            if series.failed && !Task.isCancelled {
                series = await ToolPanelView.commentarySeriesList(bundled: .shared, user: user)
                if series.failed { print("Couldn’t load all split reader commentary series after retry") }
            }
            return (notes: notes, series: series.names)
        }.value
        guard !Task.isCancelled, revision == toolRevision else { return }
        notesModules = loaded.notes
        commentarySeries = loaded.series
    }

    @ViewBuilder
    private var splitView: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                // Under the reader: the right-hand panel and its divider, to
                // the top of the window, as the passage runs under the header
                // too.
                if showsRightPanel {
                    HStack(spacing: 0) {
                        // The divider's column, on the reader's ground,
                        // which runs over it.
                        Color.clear
                            .frame(width: 12)
                            .contentShape(Rectangle())

                        // Its content starts below the reader's header
                        // and scrolls up under it, as the passage's does
                        // (`sharedHeaderHeight`). Stopping the panel at
                        // the header left a dead band once it collapsed.
                        toolPanelContent
                            .frame(width: rightPanelWidth)
                            // The divider's line: the panel's own first
                            // point, so it starts where the panel's ground
                            // does, the whole height of the window. In the
                            // column, the reader's ground covered half of it.
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(Color(UIColor.separator))
                                    .frame(width: SplitDividerDrag.lineWidth)
                                    .allowsHitTesting(false)
                            }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .ignoresSafeArea(edges: .top)
                }

                // The reader, always here. Over a right-hand panel it keeps
                // its passage clear of it, and its header spans both, so the
                // header's buttons above the panel take the taps there; the
                // rest of its width is empty and lets them by. Over a bottom
                // panel it takes the space above it, and is kept at no height
                // while the notes take the space, so it is where it was when
                // the keyboard goes down.
                readerContent
                    .frame(height: showsBottomPanel
                           ? (notesTakeTheSpace ? 0 : max(0, geometry.size.height - bottomPanelHeight - 12))
                           : nil)
                    .opacity(notesTakeTheSpace ? 0 : 1)
                    .clipShape(SplitReaderClip(clips: showsBottomPanel))
                    .allowsHitTesting(!notesTakeTheSpace)

                // The bottom panel on a ground of its own, under a hairline
                // and the handle that resizes it.
                if showsBottomPanel {
                    VStack(spacing: 0) {
                        // Divider with integrated drag handle
                        if !notesTakeTheSpace {
                            BottomPanelDivider(
                                panelHeight: $bottomPanelHeight,
                                containerHeight: geometry.size.height,
                                minPanelSize: minPanelSize,
                                maxPanelRatio: maxPanelRatio,
                                isClosing: $panelDragWouldClose,
                                onDragEnd: {
                                    storedBottomPanelHeight = Double(bottomPanelHeight)
                                },
                                onClose: closePanelFromDivider
                            )
                        }

                        toolPanelContent
                            // Off the top edge by a point: touching it, the
                            // panel's list would run on up under the status bar
                            // and start behind the panel's own header.
                            .padding(.top, notesTakeTheSpace ? 1 : 0)
                            .frame(height: notesTakeTheSpace
                                   ? max(minPanelSize, spaceAboveKeyboard(in: geometry))
                                   : bottomPanelHeight)
                            .clipped()
                    }
                    .padding(.bottom, notesTakeTheSpace ? keyboardHeight : 0)
                    // The panel's ground behind the keyboard too, and up under
                    // the status bar while the notes take the space: the
                    // reader's own ground showed in both, a band of another
                    // colour above the notes and around the keyboard's corners.
                    .background(LampTheme.panelBackground.ignoresSafeArea(
                        edges: notesTakeTheSpace ? .vertical : []
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }

                // Layer 2: Interactive Drag Overlay (only for right panel - bottom uses inline handle)
                if showsRightPanel {
                    SplitDragOverlay(
                        panelSize: $rightPanelWidth,
                        containerSize: geometry.size,
                        // The divider's length: from under the header to the
                        // window's bottom edge.
                        spanTop: readerHeaderHeight,
                        spanBottomOverhang: geometry.safeAreaInsets.bottom,
                        lineTopOverhang: geometry.safeAreaInsets.top,
                        minPanelSize: minPanelSize,
                        maxPanelRatio: maxPanelRatio,
                        isClosing: $panelDragWouldClose,
                        onDragEnd: { newSize in
                            storedRightPanelWidth = Double(newSize)
                        },
                        onClose: closePanelFromDivider
                    )
                }
            }
            .animation(.easeInOut(duration: 0.25), value: notesTakeTheSpace)
            .onPreferenceChange(AgentRequestWaitingKey.self) { requestWaits = $0 }
            .onChange(of: requestWaits, initial: true) { _, waits in
                makeRoomForRequest(waits, containerHeight: geometry.size.height)
            }
            // The height lent for a request is a share of the space: turned
            // to landscape, a portrait share would run the card's buttons off
            // the screen.
            .onChange(of: geometry.size.height) { _, height in
                // Not raised yet (the panel had its share already, in a
                // shorter space): raised now if the new space leaves it short.
                if raisedForRequest == nil, requestWaits {
                    makeRoomForRequest(true, containerHeight: height)
                    return
                }
                guard let raised = raisedForRequest, bottomPanelHeight == raised.to, height > 0 else { return }
                let share = max(minPanelSize, height * 0.6)
                raisedForRequest = (raised.from, share)
                bottomPanelHeight = share
            }
            .onChange(of: effectiveOrientation) { _, orientation in
                // Leaving the bottom layout, the height lent for a request goes
                // back, or it would stay when the panel came back to the bottom;
                // coming back to it with one still waiting, it's lent again.
                if orientation == "right", let raised = raisedForRequest {
                    raisedForRequest = nil
                    if bottomPanelHeight == raised.to {
                        bottomPanelHeight = min(max(raised.from, minPanelSize), geometry.size.height * maxPanelRatio)
                    }
                } else if orientation != "right", requestWaits {
                    // A panel new to the bottom has no height yet to raise.
                    if bottomPanelHeight < minPanelSize { settleBottomPanelHeight(in: geometry.size.height) }
                    makeRoomForRequest(true, containerHeight: geometry.size.height)
                }
            }
            .coordinateSpace(name: "splitContainer")
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                // How far up the screen the keyboard reaches.
                let screen = UIScreen.main.bounds
                keyboardHeight = frame.minY >= screen.maxY ? 0 : max(0, screen.maxY - frame.minY)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardHeight = 0
            }
            .onPreferenceChange(DividerPositionKey.self) { value in
                dividerY = value
            }
            // Allow split content (including ToolPanelView) to extend behind the bottom toolbar
            // so there isn't a blank/black strip under it. The keyboard too
            // only with a panel, which lays itself out around it; alone, the
            // reader makes room for it as it always has.
            .background(LampTheme.readerBackground)
            .ignoresSafeArea(notesPanelVisible ? .all : .container, edges: .bottom)
            .onAppear {
                if notesPanelVisible { settlePanelSize(in: geometry.size) }
            }
            // The layout no longer reappears when the panel opens, so the
            // panel takes its size here.
            .onChange(of: notesPanelVisible) { _, visible in
                if visible { settlePanelSize(in: geometry.size) }
            }
            // A panel that moves to the bottom without the view reappearing,
            // as an iPad's tools on the right do when the app goes into
            // Split View and turns compact, had no height of its own yet:
            // only its handle showed, too little to drag it up by.
            .onChange(of: effectiveOrientation) { _, _ in
                if notesPanelVisible { settlePanelSize(in: geometry.size) }
            }
            // A change of space only ever raises a panel too small to drag:
            // a keyboard shortens the space for a moment, and capping then
            // would leave the panel smaller once it went.
            .onChange(of: geometry.size.height) { _, height in
                if effectiveOrientation != "right", bottomPanelHeight < minPanelSize {
                    settleBottomPanelHeight(in: height)
                }
            }
        }
        // Laid out around the keyboard by hand while the notes take the space.
        .ignoresSafeArea(notesTakeTheSpace ? .keyboard : [], edges: .bottom)
    }

    /// The height from the top of the split to the keyboard. The split runs
    /// to the screen's bottom edge, past its safe area, and the keyboard's
    /// height is from that edge; while the keyboard is up the geometry stops
    /// at the bottom bar's inset (86 points on an iPhone), which taken alone
    /// left the notes that much short, under a band of the reader's ground.
    private func spaceAboveKeyboard(in geometry: GeometryProxy) -> CGFloat {
        geometry.size.height + geometry.safeAreaInsets.bottom - keyboardHeight
    }

    /// The height of the reader's header, which a right-hand panel starts
    /// below.
    /// The bottom panel's height, kept between its smallest and its largest
    /// share of the space: the height it had, else the one last dragged to,
    /// else a third of the space.
    private func settleBottomPanelHeight(in containerHeight: CGFloat) {
        guard containerHeight > 0 else { return }
        let stored = CGFloat(storedBottomPanelHeight)
        let wanted = bottomPanelHeight >= minPanelSize ? bottomPanelHeight
            : stored >= minPanelSize ? stored
            : containerHeight / 3
        bottomPanelHeight = min(max(wanted, minPanelSize), containerHeight * maxPanelRatio)
    }

    /// A request's card needs more than a short bottom panel: raised to most
    /// of the space while it waits, and put back after. Not remembered as the
    /// panel's height.
    private func makeRoomForRequest(_ waits: Bool, containerHeight: CGFloat) {
        guard effectiveOrientation != "right", containerHeight > 0 else { return }
        if waits {
            let wanted = containerHeight * 0.6
            guard raisedForRequest == nil, bottomPanelHeight >= minPanelSize, bottomPanelHeight < wanted else { return }
            raisedForRequest = (bottomPanelHeight, wanted)
            withAnimation(.easeInOut(duration: 0.25)) { bottomPanelHeight = wanted }
        } else if let raised = raisedForRequest {
            raisedForRequest = nil
            guard bottomPanelHeight == raised.to else { return }
            // Within what the space is now: turned since, a portrait height
            // would leave the reader none.
            let back = min(max(raised.from, minPanelSize), containerHeight * maxPanelRatio)
            withAnimation(.easeInOut(duration: 0.25)) { bottomPanelHeight = back }
        }
    }

    /// The panel's size as it opens: a right-hand panel the width last
    /// dragged to, else a third of the width up to 350; a bottom one as
    /// `settleBottomPanelHeight(in:)` has it.
    private func settlePanelSize(in size: CGSize) {
        if effectiveOrientation == "right" {
            if storedRightPanelWidth != 0 {
                rightPanelWidth = CGFloat(storedRightPanelWidth)
            } else {
                rightPanelWidth = min(350, size.width / 3)
            }
        } else {
            settleBottomPanelHeight(in: size.height)
        }
    }

    /// The divider was let go well past the panel's smallest size.
    private func closePanelFromDivider() {
        withAnimation(.easeInOut(duration: 0.25)) {
            notesPanelVisible = false
        }
    }

    private var readerHeaderHeight: CGFloat {
        toolbarsHidden || toolbarsCollapsed
            ? ReaderNavigationToolbarView.compactHeight
            : ReaderNavigationToolbarView.expandedHeight
    }

    @ViewBuilder
    private func dragHandle(isVertical: Bool) -> some View {
        EmptyView()
    }

    @ViewBuilder
    private var readerContent: some View {
        ReaderView(
            verseSource: verseSource,
            highlightManager: highlightManager,
            date: $date,
            readingMetaData: readingMetaData,
            translationId: initialTranslationId,
            initialVerseId: initialVerseId,
            initialReading: initialReading,
            onVerseAction: handleVerseAction,
            requestScrollToVerseId: $requestScrollToVerseId,
            requestScrollAnimated: $requestScrollAnimated,
            visibleVerseId: $currentVerseId,
            toolbarsHidden: $toolbarsHidden,
            toolbarsCollapsed: $toolbarsCollapsed,
            initialToolbarMode: initialToolbarMode,
            // Horizontal split toolbar integration
            isHorizontalSplit: isHorizontalSplit,
            toolDisplayName: currentToolDisplayName,
            isScrollLinked: $isScrollLinked,
            toolFontSize: $toolFontSize,
            onHideToolPanel: { notesPanelVisible = false },
            onToggleSplitOrientation: {
                notesPanelOrientation = notesPanelOrientation == "right" ? "bottom" : "right"
            },
            notesModules: notesModules,
            commentarySeries: commentarySeries,
            trailingPanelWidth: isHorizontalSplit ? rightPanelWidth + 12 : 0
        )
        .onAppear {
            // Enable scroll linking after initial load completes
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                hasUserScrolled = true
            }
        }
    }

    @ViewBuilder
    private var toolPanelContent: some View {
        ToolPanelView(
            verseSource: verseSource,
            highlightManager: highlightManager,
            book: currentBook,
            chapter: currentChapter,
            currentVerse: currentVerse,
            startChapter: currentReadingChapterRange?.start,
            endChapter: currentReadingChapterRange?.end,
            readerTranslationId: currentTranslationId,
            onNavigateToVerse: { verseId in
                // Direct navigation - bypass coordinator, just scroll reader
                requestScrollAnimated = false
                requestScrollToVerseId = verseId
            },
            toolbarsHidden: $toolbarsHidden,
            toolbarsCollapsed: $toolbarsCollapsed,
            hideHeader: isHorizontalSplit,
            sharedHeaderHeight: isHorizontalSplit ? readerHeaderHeight : 0,
            requestAddNoteForVerse: $pendingAddNoteVerse,
            noteEditorFocus: noteEditorFocus
        )
        // Fades while letting go of the divider would close it.
        .opacity(panelDragWouldClose ? 0.4 : 1)
        .animation(.easeOut(duration: 0.15), value: panelDragWouldClose)
    }

    /// The panel has the notes of the chapter being read. A plan's reading
    /// can show another below it: a verse asked for there becomes the place,
    /// and the panel follows it.
    static func place(addingNoteTo verse: Int, reading current: Int) -> Int {
        verse / 1000 == current / 1000 ? current : verse
    }

    private func handleVerseAction(verse: Int, action: VerseAction) {
        switch action {
        case .addNote:
            // Show tool panel and trigger add note for the specific verse
            if !notesPanelVisible {
                notesPanelVisible = true
            }
            pane.mode = .notes
            currentVerseId = Self.place(addingNoteTo: verse, reading: currentVerseId)
            pendingAddNoteVerse = verse
        case .highlight:
            // Highlight the verse with the current/default color
            highlightManager.highlightEntireVerse(verse) {
                if $0 as? PersonalWriteEnded != .wiped { highlightError = $0.localizedDescription }
            }
        }
    }
}

/// A note asked for on a verse, until the panel opens it. One still waiting
/// for its chapter's notes when the reader moves on, or closes the panel,
/// isn't opened on them later.
struct AddNoteRequest: ViewModifier {
    @Binding var verse: Int?
    let place: Int
    let isPanelVisible: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: place / 1000) { _, chapter in
                if let asked = verse, asked / 1000 != chapter { verse = nil }
            }
            .onChange(of: isPanelVisible) { _, isVisible in
                if !isVisible { verse = nil }
            }
    }
}

/// Clips the reader to its frame only while a bottom panel is under it. A
/// shape rather than a modifier put on and taken off, which would make a new
/// reader each time; alone, the reader draws past its frame as it always has.
private struct SplitReaderClip: Shape {
    var clips: Bool

    func path(in rect: CGRect) -> Path {
        Path(clips ? rect : rect.insetBy(dx: -10_000, dy: -10_000))
    }
}

/// Inline draggable divider that lives within the layout (not as an overlay)
struct DraggableDivider: View {
    let isVertical: Bool
    @Binding var panelSize: CGFloat
    let containerSize: CGFloat
    let minPanelSize: CGFloat
    let maxPanelRatio: CGFloat
    let onDragEnd: (CGFloat) -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var isDragging: Bool = false
    @State private var initialPanelSize: CGFloat? = nil
    @State private var lastUpdate: Date = Date.distantPast

    private let handleThickness: CGFloat = 12
    private let throttleInterval: TimeInterval = 0.032

    var body: some View {
        ZStack {
            // Divider line
            Rectangle()
                .fill(Color(UIColor.separator))
                .frame(width: isVertical ? 1 : nil, height: isVertical ? nil : 1)

            // Handle pill
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(UIColor.systemGray3))
                .frame(width: isVertical ? 4 : 40, height: isVertical ? 40 : 4)
        }
        .frame(width: isVertical ? handleThickness : nil, height: isVertical ? nil : handleThickness)
        .background(isDragging ? Color.accentColor.opacity(0.15) : Color.clear)
        .contentShape(Rectangle())
        .offset(x: isVertical ? dragOffset : 0, y: isVertical ? 0 : dragOffset)
        .gesture(
            DragGesture()
                .onChanged { value in
                    if !isDragging {
                        isDragging = true
                        initialPanelSize = panelSize
                    }

                    let translation = isVertical ? value.translation.width : value.translation.height
                    // Clamp the visual offset to valid range
                    let clampedTranslation = clampedDragOffset(translation)
                    dragOffset = clampedTranslation

                    // Throttled update of actual panel size
                    let now = Date()
                    if now.timeIntervalSince(lastUpdate) > throttleInterval {
                        updatePanelSize(translation: translation)
                        lastUpdate = now
                    }
                }
                .onEnded { value in
                    let translation = isVertical ? value.translation.width : value.translation.height
                    updatePanelSize(translation: translation)

                    if let finalSize = initialPanelSize {
                        let newSize = calculateNewSize(baseSize: finalSize, translation: translation)
                        onDragEnd(newSize)
                    }

                    isDragging = false
                    dragOffset = 0
                    initialPanelSize = nil
                }
        )
    }

    private func calculateNewSize(baseSize: CGFloat, translation: CGFloat) -> CGFloat {
        let newSize = baseSize - translation
        return min(max(newSize, minPanelSize), containerSize * maxPanelRatio)
    }

    private func clampedDragOffset(_ translation: CGFloat) -> CGFloat {
        guard let baseSize = initialPanelSize else { return translation }
        let newSize = baseSize - translation
        let clampedSize = min(max(newSize, minPanelSize), containerSize * maxPanelRatio)
        return baseSize - clampedSize
    }

    private func updatePanelSize(translation: CGFloat) {
        guard let baseSize = initialPanelSize else { return }
        panelSize = calculateNewSize(baseSize: baseSize, translation: translation)
    }
}

/// Inline divider with integrated drag handle for bottom panel
// MARK: - Split Divider

/// What the divider between the passage and a tool panel does in hand, in
/// both orientations, after the iPad's own split between two apps: the
/// panel follows the finger, gives with resistance past its limits, and
/// closes when dragged well past its smallest size.
enum SplitDividerDrag {
    /// How far past the smallest size a release closes the panel.
    static let closeDistance: CGFloat = 72

    /// The size shown for a drag that would make it `raw`: past a limit it
    /// gives less and less, as a scroll view does at its ends.
    static func size(for raw: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        if raw < lo { return lo - band(lo - raw) }
        if raw > hi { return hi + band(raw - hi) }
        return raw
    }

    /// The divider's line, drawn where the panel's ground starts, and the
    /// grabber centred on it.
    static let lineWidth: CGFloat = 1

    static func closes(raw: CGFloat, min lo: CGFloat) -> Bool {
        raw < lo - closeDistance
    }

    private static func band(_ over: CGFloat) -> CGFloat {
        let reach: CGFloat = 120
        return (1 - 1 / (over * 0.55 / reach + 1)) * reach
    }
}

/// The grabber across a split's divider, as a sheet's: a short capsule in
/// the system's quiet grey. Held, it grows and darkens, rather than the
/// band around it taking a tint.
struct SplitDividerGrabber: View {
    /// The divider runs top to bottom, beside a right-hand panel.
    let isVertical: Bool
    let isActive: Bool

    var body: some View {
        let long: CGFloat = isActive ? 56 : 36
        let thick = Self.thickness(isActive: isActive)
        // Opaque greys: a translucent one let the hairline show through.
        Capsule()
            .fill(isActive ? Color(UIColor.systemGray) : Color(UIColor.systemGray3))
            .frame(width: isVertical ? thick : long, height: isVertical ? long : thick)
            // Laid on the line, which it covers: the line runs on the edge
            // between two grounds, so a ring of either around the grabber
            // would show against the other.
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isActive)
            // A trackpad's pointer takes the grabber's shape.
            .contentShape(.hoverEffect, Capsule().inset(by: -6))
            .hoverEffect(.highlight)
    }

    /// How thick the grabber is across the line.
    static func thickness(isActive: Bool) -> CGFloat { isActive ? 6 : 5 }
}

private extension View {
    /// A tap when the divider is taken up, a firmer one at a limit, and the
    /// firmest when letting go would close the panel.
    func splitDividerFeedback(isDragging: Bool, atLimit: Bool, isClosing: Bool) -> some View {
        self
            .sensoryFeedback(.impact(weight: .light), trigger: isDragging) { _, new in new }
            .sensoryFeedback(.impact(weight: .medium), trigger: atLimit) { _, new in new }
            .sensoryFeedback(.impact(weight: .heavy), trigger: isClosing) { _, new in new }
    }
}

struct BottomPanelDivider: View {
    @Binding var panelHeight: CGFloat
    let containerHeight: CGFloat
    let minPanelSize: CGFloat
    let maxPanelRatio: CGFloat
    /// Letting go now would close the panel; the panel dims to say so.
    @Binding var isClosing: Bool
    let onDragEnd: () -> Void
    let onClose: () -> Void

    @State private var initialHeight: CGFloat?
    @State private var atLimit = false

    private var isDragging: Bool { initialHeight != nil }
    private var maxHeight: CGFloat { containerHeight * maxPanelRatio }

    var body: some View {
        // The hairline where the page meets the panel's ground, and the
        // grabber that says it moves.
        ZStack(alignment: .top) {
            Rectangle()
                .fill(isDragging ? Color.primary.opacity(0.35) : Color(UIColor.separator))
                .frame(height: SplitDividerDrag.lineWidth)

            // On the line, centred on it, half over the passage's edge;
            // moved there without moving the line, which stays on the band's
            // top, where the panel's ground starts.
            SplitDividerGrabber(isVertical: false, isActive: isDragging)
                .offset(y: (SplitDividerDrag.lineWidth - SplitDividerGrabber.thickness(isActive: isDragging)) / 2)
        }
        .frame(height: 12, alignment: .top)
        .frame(maxWidth: .infinity)
        // Easier to take than the 12 points it lays out in: it reaches up
        // over the passage's last lines too.
        .contentShape(Rectangle().inset(by: -8))
        .gesture(
            // In the window's space: the divider moves with the drag, so its
            // own space would move under the finger.
            DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    if initialHeight == nil { initialHeight = panelHeight }
                    let raw = (initialHeight ?? panelHeight) - value.translation.height
                    let limit = raw < minPanelSize || raw > maxHeight
                    if limit != atLimit { atLimit = limit }
                    let closing = SplitDividerDrag.closes(raw: raw, min: minPanelSize)
                    if closing != isClosing { isClosing = closing }
                    panelHeight = SplitDividerDrag.size(for: raw, min: minPanelSize, max: maxHeight)
                }
                .onEnded { value in
                    let base = initialHeight ?? panelHeight
                    let raw = base - value.translation.height
                    if SplitDividerDrag.closes(raw: raw, min: minPanelSize) {
                        // Opened again, it comes back at the size it had.
                        panelHeight = base
                        onClose()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            panelHeight = min(max(raw, minPanelSize), maxHeight)
                        }
                        onDragEnd()
                    }
                    initialHeight = nil
                    atLimit = false
                    isClosing = false
                }
        )
        .splitDividerFeedback(isDragging: isDragging, atLimit: atLimit, isClosing: isClosing)
        .accessibilityElement()
        .accessibilityLabel("Panel divider")
        .accessibilityHint("Drag to resize the panel")
    }
}

/// The divider beside a right-hand panel, laid over the split so it can
/// follow the finger ahead of the passage, which reflows at a gentler rate.
struct SplitDragOverlay: View {
    @Binding var panelSize: CGFloat
    let containerSize: CGSize
    /// Where the handle's span starts, and how far it runs past the
    /// container's bottom, into the bottom safe area.
    var spanTop: CGFloat = 0
    var spanBottomOverhang: CGFloat = 0
    /// How far the divider's line runs above the container, into the top
    /// safe area, as the line at rest does.
    var lineTopOverhang: CGFloat = 0
    let minPanelSize: CGFloat
    let maxPanelRatio: CGFloat
    /// Letting go now would close the panel; the panel dims to say so.
    @Binding var isClosing: Bool
    let onDragEnd: (CGFloat) -> Void
    let onClose: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var initialPanelSize: CGFloat?
    @State private var lastUpdate = Date.distantPast
    @State private var atLimit = false

    /// What a finger can take: 28 points, over the reader's 12-point gutter
    /// more than the panel, so a swipe that starts just inside the panel
    /// still scrolls it (found by Codex).
    private let hitWidth: CGFloat = 28
    private let hitShift: CGFloat = -6.5
    /// The passage reflows as the panel resizes, which is too much to do on
    /// every frame of a drag; the handle itself follows every frame.
    private let throttleInterval: TimeInterval = 0.032

    private var isDragging: Bool { initialPanelSize != nil }
    private var maxSize: CGFloat { containerSize.width * maxPanelRatio }
    private var rawSize: CGFloat { (initialPanelSize ?? panelSize) - dragOffset }
    private var shownSize: CGFloat {
        SplitDividerDrag.size(for: rawSize, min: minPanelSize, max: maxSize)
    }

    /// The middle of the divider's line: the panel's first point, where its
    /// ground starts.
    private var lineX: CGFloat { containerSize.width - shownSize + SplitDividerDrag.lineWidth / 2 }

    /// The full length of the divider, so the handle and its hit area run
    /// with it rather than stopping short at either end.
    private var span: CGFloat {
        max(0, containerSize.height + spanBottomOverhang - spanTop)
    }

    var body: some View {
        ZStack {
            // The line goes with the finger, so the grabber is never seen
            // apart from it while the panel catches up. It runs the whole
            // height, under both bars, as the line at rest does.
            if isDragging {
                let lineHeight = lineTopOverhang + containerSize.height + spanBottomOverhang
                Rectangle()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: SplitDividerDrag.lineWidth, height: lineHeight)
                    .position(x: lineX, y: -lineTopOverhang + lineHeight / 2)
                    .allowsHitTesting(false)
            }
            handle
        }
    }

    private var handle: some View {
        SplitDividerGrabber(isVertical: true, isActive: isDragging)
        .frame(width: hitWidth, height: span)
        .contentShape(Rectangle().offset(x: hitShift))
        .position(x: lineX, y: spanTop + span / 2)
        .gesture(
            // In the window's space: the handle moves with the drag, so its
            // own space would move under the finger.
            DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    if initialPanelSize == nil { initialPanelSize = panelSize }
                    dragOffset = value.translation.width
                    let limit = rawSize < minPanelSize || rawSize > maxSize
                    if limit != atLimit { atLimit = limit }
                    let closing = SplitDividerDrag.closes(raw: rawSize, min: minPanelSize)
                    if closing != isClosing { isClosing = closing }
                    let now = Date()
                    if now.timeIntervalSince(lastUpdate) > throttleInterval {
                        panelSize = shownSize
                        lastUpdate = now
                    }
                }
                .onEnded { value in
                    let base = initialPanelSize ?? panelSize
                    let raw = base - value.translation.width
                    if SplitDividerDrag.closes(raw: raw, min: minPanelSize) {
                        // Opened again, it comes back at the size it had.
                        panelSize = base
                        onClose()
                    } else {
                        let settled = min(max(raw, minPanelSize), maxSize)
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            panelSize = settled
                        }
                        onDragEnd(settled)
                    }
                    initialPanelSize = nil
                    dragOffset = 0
                    atLimit = false
                    isClosing = false
                }
        )
        .splitDividerFeedback(isDragging: isDragging, atLimit: atLimit, isClosing: isClosing)
        .accessibilityElement()
        .accessibilityLabel("Panel divider")
        .accessibilityHint("Drag to resize the panel")
    }
}

extension SplitReaderView {
    /// The reader a route asks for. `today`: the day Today shows, which the
    /// reader follows unless it was asked for on a day of its own.
    init(_ passage: AppNavigator.Passage, today: Binding<Date>) {
        self.init(
            date: passage.day.map { .constant($0) } ?? today,
            openingNotesModule: passage.notesModule?.string,
            initialVerseId: passage.verseID,
            initialTranslationId: passage.translationID?.string,
            initialToolbarMode: passage.planMode ? .plan : nil,
            initialReading: passage.reading
        )
    }
}

#Preview {
    struct PreviewWrapper: View {
        @State var date: Date = Date.now

        var body: some View {
            SplitReaderView(
                date: $date
            )
        }
    }

    return PreviewWrapper()
}

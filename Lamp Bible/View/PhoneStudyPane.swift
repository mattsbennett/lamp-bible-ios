import Combine
import LampCore
import LampModuleKit
import SwiftUI

/// A search hit names the lexicon to stay in and the words to mark there.
struct PhoneWordLookup: Identifiable {
    let word: AnnotatedWord
    var lexicon: String?
    var query: String?
    /// Commentary can count uses in a different translation from the reader's.
    var sourceTranslationID: String?
    /// The pane can be unmounted while another tool is open. Keep the
    /// reader's choice with this lookup across mounts and list reordering.
    final class PanePage {
        @MainActor var key: String?
    }
    var panePage = PanePage()
    /// A Bible dictionary can reuse the sheet to show senses for a headword.
    var isHeadword = false
    let id = UUID()

    static func strongs(_ key: String, translationID: String? = nil) -> Self {
        Self(word: AnnotatedWord(text: "", strongs: [key], morphology: nil, isAnnotated: true),
             sourceTranslationID: translationID)
    }

    @MainActor func forPane(page: Int, in keys: [String]) -> Self {
        var target = self
        target.panePage = PanePage()
        target.selectPage(page, in: keys)
        return target
    }

    @MainActor func selectPage(_ index: Int, in keys: [String]) {
        if keys.indices.contains(index) { panePage.key = keys[index] }
    }

    @MainActor func selectedPage(in keys: [String]) -> Int? {
        guard let key = panePage.key else { return nil }
        return keys.firstIndex { LampExactID.same($0, key) }
    }

    @MainActor
    func view(translationID: String, inPane: Bool = false, navigate: ((Int) -> Void)? = nil) -> LexiconSheetView {
        LexiconSheetView(lookup: self, translationId: sourceTranslationID ?? translationID,
                         onNavigateToVerse: navigate, readerTranslationId: sourceTranslationID == nil ? nil : translationID,
                         inPane: inPane)
    }
}

/// Only a visible, uncovered Lexicon follows taps. A closed pane is still
/// available to the explicit action on the sheet.
struct PhoneLexiconRoute {
    private let pane: PhoneStudyPane?
    private let visible: Bool

    init(pane: PhoneStudyPane? = nil, visible: Bool = false) {
        self.pane = pane
        self.visible = visible
    }

    /// A sheet can hand the exact lookup to the pane before it disappears.
    @MainActor var paneWordID: UUID? {
        guard let pane, pane.mode == .lexicon, !pane.study.isChatOpen,
              case .word(let lookup) = pane.lexicon else { return nil }
        return lookup.id
    }

    func canOpenInPane(_ lookup: PhoneWordLookup) -> Bool {
        pane != nil && !lookup.isHeadword
    }

    @MainActor
    func open(_ lookup: PhoneWordLookup, leaving sheet: StudySheetExit? = nil, otherwise present: () -> Void) {
        guard visible, canOpenInPane(lookup), let pane, pane.mode == .lexicon, !pane.study.isChatOpen else { return present() }
        sheet?.dismiss()
        pane.lookUp(lookup)
    }

    @MainActor
    func openInPane(_ lookup: PhoneWordLookup, leaving sheet: StudySheetExit) {
        guard canOpenInPane(lookup), let pane else { return }
        sheet.dismiss()
        pane.showLexicon(lookup)
    }
}

extension EnvironmentValues {
    @Entry var readerLexicon = PhoneLexiconRoute()
}

/// All phone readers share one pane.
@MainActor @Observable
final class PhoneStudyPane {
    static let key = "study.pane"
    static let shared: PhoneStudyPane = {
        var defaults = UserDefaults.standard
        #if DEBUG && targetEnvironment(simulator)
        if StudyUITestLibrary.current != nil { defaults = StudyUITestLibrary.preferences }
        #endif
        let features = AIFeatures.shared
        let pane = PhoneStudyPane(defaults: defaults, aiEnabled: features.isEnabled)
        pane.aiChanges = features.$isEnabled.sink { [weak pane] enabled in
            pane?.setAIEnabled(enabled)
        }
        return pane
    }()

    private let defaults: UserDefaults
    let recent: LampRecentPins
    private(set) var study: LampStudyPane
    private(set) var aiEnabled: Bool
    private var aiChanges: AnyCancellable?
    enum LexiconPage {
        case word(PhoneWordLookup)
        case entry(LampPinnedItem.ID, DictionaryArticlePlace)
    }

    private(set) var lexicon: LexiconPage?
    private(set) var landing: DictionaryArticlePlace?
    private(set) var reveal = 0
    @ObservationIgnored let notesSync = NotesSyncStatus()

    /// What More's mark stands for, while the notes show.
    var syncTrouble: NotesSyncState? {
        guard mode == .notes, !study.isChatOpen else { return nil }
        let state = notesSync.state
        return state.needsAttention ? state : nil
    }

    init(defaults: UserDefaults, aiEnabled: Bool) {
        self.defaults = defaults
        commentaryModuleID = defaults.string(forKey: "selectedCommentaryModuleID").map(LampExactID.init)
        self.aiEnabled = aiEnabled
        recent = LampRecentPins(defaults: defaults)
        let saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LampStudyPane.self, from: $0) }
        study = saved?.gated(aiEnabled: aiEnabled)
            ?? LampStudyPane(phoneMode: defaults.string(forKey: "toolPanelMode"), aiEnabled: aiEnabled)
        if saved != study { save() }
        if saved == nil && study.isChatOpen { revealPanel() }
        defaults.removeObject(forKey: "toolPanelMode")
    }

    private func save() {
        if let data = try? JSONEncoder().encode(study) { defaults.set(data, forKey: Self.key) }
    }

    func setAIEnabled(_ enabled: Bool) {
        aiEnabled = enabled
        if !enabled && study.isChatOpen { apply(.closeChat) }
    }

    /// Chat covers this selection without changing the identity of its scroll view.
    var chatBackLabel: String {
        switch study.showing {
        case .tool(.notes): "Back to Notes"
        case .tool(.verse): "Back to Verse"
        case .tool(.lexicon): "Back to Lexicon"
        case .tool(.commentary): "Back to Commentary"
        case .pinned(let item): "Back to \(item.title)"
        }
    }

    /// Identifies an ungrouped volume or one of several covering the same book.
    private(set) var commentaryModuleID: LampExactID?

    func showCommentary(_ selection: PhoneCommentaries.Selection) {
        let row = selection.row
        if selection.lockToModule {
            commentaryModuleID = row.id
            defaults.set(row.moduleID, forKey: "selectedCommentaryModuleID")
        } else {
            followCommentarySeries()
        }
        defaults.set(row.series ?? row.name, forKey: "selectedCommentarySeries")
        mode = .commentary
        revealPanel()
    }

    func followCommentarySeries() {
        commentaryModuleID = nil
        defaults.removeObject(forKey: "selectedCommentaryModuleID")
    }

    func showNotes() {
        mode = .notes
        revealPanel()
    }

    func showChat() {
        guard aiEnabled else { return }
        apply(.openChat)
        revealPanel()
    }

    private func revealPanel() {
        defaults.set(true, forKey: "notesPanelVisible")
        reveal &+= 1
    }

    var mode: ToolPanelMode {
        get {
            switch study.showing {
            case .pinned: return .pinned
            case .tool(.notes): return .notes
            case .tool(.verse): return .verse
            case .tool(.lexicon): return .lexicon
            case .tool(.commentary): return .commentary
            }
        }
        set {
            switch newValue {
            case .notes: apply(.showTool(.notes))
            case .verse: apply(.showTool(.verse))
            case .lexicon: apply(.showTool(.lexicon))
            case .commentary: apply(.showTool(.commentary))
            case .pinned: apply(.showPinned)
            }
        }
    }

    func showLexicon(_ lookup: PhoneWordLookup) {
        lookUp(lookup)
        revealPanel()
    }

    func lookUp(_ lookup: PhoneWordLookup) {
        NotificationCenter.default.post(name: .lampLookedUpWordDismissed, object: lookup.id)
        lexicon = .word(lookup)
        mode = .lexicon
    }

    func apply(_ action: LampStudyPane.Action, landing place: DictionaryArticlePlace? = nil) {
        let removing: Bool
        if case .unpin = action { removing = true } else { removing = false }
        // Removing a pin leaves any covering chat in front.
        let covered = removing && study.isChatOpen
        let change = (covered ? study.applying(.closeChat).pane : study).applying(action)
        if study.pinned?.id != change.pane.pinned?.id { landing = nil }
        if let place, let item = change.pane.pinned {
            landing = DictionaryArticlePlace(.dictionaryEntry(moduleID: item.moduleID, key: item.key, anchor: place.anchor?.string))
        }
        study = (covered ? change.pane.applying(.openChat).pane : change.pane).gated(aiEnabled: aiEnabled)
        save()
        recent.record(change.toRecord)
    }

    /// A fresh page can carry a renamed writing. A late read must not
    /// select the pin again or dismiss the chat above it.
    func refreshWritingTitle(_ item: LampPinnedItem) {
        guard case .pinned(let current) = study.showing, item.kind == .writing,
              current.id == item.id, current.title != item.title else { return }
        let renamed = study.applying(.pin(item)).pane
        study = study.isChatOpen ? renamed.applying(.openChat).pane : renamed
        save()
        recent.record([item])
    }

    func replacementLine(for item: LampPinnedItem) -> String? {
        guard let previous = study.applying(.pin(item)).replaced else { return nil }
        return "Replaces \(previous.title), which stays in Recent."
    }

    enum ArticleAction { case pin, open }

    func perform(_ action: ArticleAction, item: LampPinnedItem, place: DictionaryArticlePlace, in navigator: AppNavigator) {
        switch action {
        case .pin:
            pinBesideReader(item, landing: place, in: navigator)
        case .open:
            navigator.open(.dictionaryEntry(place))
        }
    }

    func pinBesideReader(_ item: LampPinnedItem, landing: DictionaryArticlePlace? = nil, in navigator: AppNavigator) {
        apply(.pin(item), landing: landing)
        revealPanel()
        navigator.openReader()
    }

    @discardableResult
    func openWriting(_ item: LampPinnedItem, in navigator: AppNavigator, store: WritingStore = .shared) -> Task<Void, Never> {
        navigator.openWriting(asScreen: true) {
            guard let linked = await item.loadWriting(store: store),
                  self.study.pinned?.id == item.id else { return nil }
            return linked
        }
    }

    /// A named lexicon entry keeps its exact address and leaves the pin's Back steps alone.
    func follow(_ item: LampPinnedItem, at place: DictionaryArticlePlace, from origin: LampPinnedItem.ID) {
        guard !study.isChatOpen, mode == .pinned, study.pinned?.id == origin else { return }
        if item.kind == .lexiconEntry {
            lexicon = .entry(item.id, place)
            mode = .lexicon
        } else {
            apply(.follow(item), landing: place)
        }
    }
}

extension LampPinnedItem {
    @concurrent nonisolated func loadWriting(store: WritingStore = .shared) async -> LinkedWriting? {
        let files = OpenFiles.Hold(writing: key)
        let since = store.database.personalWrites.count, openedAfter = store.database.personalWrites.deletions
        guard kind == .writing,
              let entry = try? await store.writing(id: key, in: moduleID),
              LampExactID.same(entry.moduleId, moduleID), LampExactID.same(entry.id, key),
              let whole = entry.toDevotional() else { return nil }
        return LinkedWriting(devotional: whole, moduleId: entry.moduleId, files: files, openedAfter: openedAfter, since: since)
    }

    var articlePlace: DictionaryArticlePlace {
        DictionaryArticlePlace(moduleID: moduleID, key: key)
    }

    func menuTitle(in sources: [LampDictionarySource]) -> String {
        if kind == .writing { return "\(title) — Writing" }
        guard let name = sources.first(where: { $0.id == id.moduleID })?.name, !name.isEmpty else { return title }
        return "\(title) — \(name)"
    }
}

/// The same two controls in the bottom panel and in the shared split bar.
struct StudyHeader: View {
    let pane: PhoneStudyPane
    let toolName: String
    let notes: [(id: String, name: String)]
    let commentary: [String]
    @State private var choosingWriting = false
    @State private var candidate: LinkedWriting?
    @AppStorage("selectedDevotionalsModuleId") private var writingID = WritingCollection.id
    @Environment(\.studyNavigator) private var navigator
    @State private var recent: [LampPinnedItem] = []
    @State private var sources: [LampDictionarySource] = []
    @State private var revision = 0
    private var selected: Bool { pane.mode == .pinned }

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                Section("Reader Tools") { StudyToolChoices(pane: pane, notes: notes, commentary: commentary) }
            } label: {
                StudyToolsLabel(tool: selected ? nil : toolName)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .contentShape(Capsule())
            }
            .accessibilityLabel("Reader Tools")
            .accessibilityValue(selected ? "" : toolName)
            .accessibilityIdentifier("lamp.study.tools")
            .modifier(StudyHalf(selected: !selected))

            HStack(spacing: 0) {
                if let item = pane.study.pinned {
                    Button { pane.mode = .pinned } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "pin").font(.caption)
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            Text(item.title)
                        }
                        .padding(.leading, 8)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(item.title)
                    .accessibilityIdentifier("lamp.study.pinned")
                    Menu { choices } label: {
                        Image(systemName: "chevron.down").font(.caption)
                            .frame(width: 36, height: 36).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Pinned item menu, \(item.title)")
                    .accessibilityIdentifier("lamp.study.pinMenu")
                } else {
                    Menu { choices } label: {
                        Image(systemName: "pin")
                            .frame(width: 44)
                            .frame(minHeight: 36)
                            .contentShape(Capsule())
                    }
                    .accessibilityLabel("Pin")
                    .accessibilityIdentifier("lamp.study.pinMenu")
                }
            }
            // An item's name shares the width. The icon alone leaves it to the tools.
            .frame(maxWidth: pane.study.pinned == nil ? nil : .infinity)
            .modifier(StudyHalf(selected: selected))
        }
        .lineLimit(1)
        // Two names share one line. In larger text neither could be read.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .padding(2)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .onAppear { recent = pane.recent.entries }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notice in
            if DictionariesView.shouldRefresh(for: notice) {
                sources = []
                revision &+= 1
            }
        }
        .task(id: recent.isEmpty ? nil : revision) {
            guard !recent.isEmpty, let catalog = try? await PhoneDictionaryCatalog.load(),
                  !Task.isCancelled else { return }
            sources = catalog.shelf.dictionaries + catalog.shelf.lexicons
        }
        .onReceive(NotificationCenter.default.publisher(for: LampRecentPins.didChange)) { _ in
            recent = pane.recent.entries
        }
        .lampSheet(isPresented: $choosingWriting, onDismiss: { candidate = nil }) {
            NavigationStack {
                DevotionalPickerView(initialModuleId: writingID, onSelect: { candidate = $0 },
                                     onBack: { choosingWriting = false })
                    .navigationBarTitleDisplayMode(.inline)
                    .alert("Pin Beside Reader", isPresented: Binding(
                        get: { candidate != nil }, set: { if !$0 { candidate = nil } }
                    ), presenting: candidate) { linked in
                        Button("Pin Beside Reader") {
                            guard let navigator else { return }
                            writingID = linked.moduleId
                            choosingWriting = false
                            pane.pinBesideReader(linked.pin, in: navigator)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: { linked in
                        Text([linked.pin.title, pane.replacementLine(for: linked.pin)].compactMap { $0 }.joined(separator: "\n"))
                    }
            }
        }
    }

    @ViewBuilder private var choices: some View {
        if let item = pane.study.pinned {
            Text(verbatim: item.menuTitle(in: sources))
        }
        if let previous = pane.study.backSteps.first, pane.study.pinned != nil {
            Button("Back to \(previous.title)", systemImage: "chevron.backward") {
                pane.apply(.showPinned)
                pane.apply(.back)
            }
        }
        Section("Recent") {
            let other = recent.filter { $0.id != pane.study.pinned?.id }
            if other.isEmpty { Text("No other pins") }
            ForEach(other) { item in
                Button(item.menuTitle(in: sources)) {
                    pane.apply(.chooseRecent(item.id, from: pane.recent.entries))
                }
            }
        }
        Menu("Choose…", systemImage: "pin") {
            Button("Dictionaries & Lexicons", systemImage: "character.book.closed") { navigator?.open(.dictionaries) }
            Button("Writing", systemImage: "pencil.line") { choosingWriting = true }
        }
        if let item = pane.study.pinned {
            Divider()
            if item.kind == .writing {
                Button("Open in Writing", systemImage: "arrow.up.forward.square") {
                    if let navigator { pane.openWriting(item, in: navigator) }
                }
            } else {
                Button("Open in Dictionaries", systemImage: "arrow.up.forward.square") {
                    navigator?.open(.dictionaryEntry(pane.landing ?? item.articlePlace))
                }
            }
            Button("Unpin", systemImage: "pin.slash") {
                pane.apply(.unpin)
            }
        }
    }
}

/// "Reader Tools" is never cut short. A long tool name gives way first; then,
/// in large text, the tool's name stands alone.
struct StudyToolsLabel: View {
    let tool: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            label {
                VStack(spacing: 0) {
                    Text("Reader Tools")
                    if let tool { Text(tool).font(.caption2) }
                }
            }
            label {
                VStack(spacing: 0) {
                    Text("Reader Tools")
                    if let tool {
                        Text(tool).font(.caption2)
                            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
                    }
                }
            }
            label { Text(tool ?? "Tools").minimumScaleFactor(0.6) }
        }
    }

    private func label(@ViewBuilder _ text: () -> some View) -> some View {
        HStack(spacing: 4) {
            text()
            Image(systemName: "chevron.up.chevron.down").font(.caption2)
        }
    }
}

private struct StudyHalf: ViewModifier {
    let selected: Bool

    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .background {
                if selected {
                    Capsule().fill(Color(uiColor: .secondarySystemGroupedBackground))
                        .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                }
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct StudyToolChoices: View {
    let pane: PhoneStudyPane
    let notes: [(id: String, name: String)]
    let commentary: [String]
    var selectedTool: () -> Void = {}
    @NotesSelection private var notesID
    @AppStorage("selectedCommentarySeries") private var series = ""

    var body: some View {
        choice("Verse", selected: pane.mode == .verse) { pane.mode = .verse }
        choice("Lexicon", selected: pane.mode == .lexicon) { pane.mode = .lexicon }
        Divider()
        if notes.isEmpty {
            choice("Notes", selected: pane.mode == .notes) { pane.mode = .notes }
        }
        ForEach(notes, id: \.id) { module in
            choice(module.name, selected: pane.mode == .notes && LampExactID.same(notesID, module.id)) {
                notesID = module.id
                pane.mode = .notes
            }
        }
        Divider()
        if commentary.isEmpty {
            choice("Commentary", selected: pane.mode == .commentary) { pane.mode = .commentary }
        }
        ForEach(commentary, id: \.self) { name in
            choice(name, selected: pane.mode == .commentary && series == name) {
                pane.followCommentarySeries()
                series = name
                pane.mode = .commentary
            }
        }
    }

    private func choice(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            selectedTool()
        } label: {
            if selected { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }
}

/// Both More popovers use the same picker and the same AI switch.
struct StudyMoreActions: View {
    let pane: PhoneStudyPane
    let notes: [(id: String, name: String)]
    let commentary: [String]
    let dismiss: () -> Void
    @AppStorage("notesPanelVisible") private var visible = false

    var body: some View {
        VStack(spacing: 0) {
            Menu {
                StudyToolChoices(pane: pane, notes: notes, commentary: commentary) {
                    visible = true
                    dismiss()
                }
            } label: {
                row("Study Tools", icon: "books.vertical")
            }
            if pane.aiEnabled {
                Divider()
                Button {
                    dismiss()
                    pane.showChat()
                } label: {
                    row("Chat", icon: "bubble.left.and.bubble.right")
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func row(_ name: LocalizedStringKey, icon: String) -> some View {
        Label(name, systemImage: icon)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
    }
}

extension Notification.Name {
    static let writingPageSaved = Notification.Name("writingPageSaved")
}

extension Devotional {
    func writingPin(moduleID: String) -> LampPinnedItem {
        let title = meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return LampPinnedItem(kind: .writing, moduleID: moduleID, key: meta.id,
                              title: title.isEmpty ? "Untitled" : title)
    }
}

extension LinkedWriting {
    var pin: LampPinnedItem { devotional.writingPin(moduleID: moduleId) }

    /// The pin reads the saved page. Only the Writing screen owns an edit session.
    @MainActor
    func readingPage(size: CGFloat, image: @escaping (String) -> Void, audio: @escaping (String) -> Void,
                     follow: @escaping (URL) -> Void) -> TipTapEditorView<EmptyView> {
        let markdown = devotional.markdownContent ?? MarkdownDevotionalConverter.contentToMarkdown(devotional)
        return TipTapEditorView<EmptyView>(
            markdownContent: .constant(markdown), fontSize: size, editMode: .visual, viewMode: .read,
            mediaRefs: devotional.media, devotionalId: id, moduleId: moduleId,
            header: nil, showsHeader: false, pageBackground: .lampPanelBackground,
            onCoordinatorReady: { coordinator in
                // This page has no overlaid header to reserve space for.
                coordinator.setReadPadding(top: 8)
                coordinator.onImageTapped = image
                coordinator.onAudioBlockTapped = audio
                coordinator.onFootnoteTapped = { [weak coordinator] in coordinator?.scrollToFootnote($0) }
                coordinator.onLinkTapped = { if let url = URL(string: $0) { follow(url) } }
            }
        )
    }
}

struct WritingPinButton: View {
    let item: LampPinnedItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text("Pin Beside Reader")
                if let line = PhoneStudyPane.shared.replacementLine(for: item) { Text(line) }
            } icon: { Image(systemName: "pin") }
        }
        .accessibilityIdentifier("lamp.writing.pin")
    }
}

struct PhonePinnedWriting: View {
    let item: LampPinnedItem
    let pane: PhoneStudyPane
    let text: LampToolText
    let translationID: String
    var store: WritingStore = .shared
    var onNavigateToVerse: ((Int) -> Void)?
    @Environment(\.openURL) private var openURL
    @State private var loaded: LinkedWriting?
    @State private var missing = false
    @State private var revision = 0
    @State private var page = UUID()
    @State private var places = ModulePlaceOpener()
    @Environment(\.readerLexicon) private var readerLexicon
    @State private var sheetWord: PhoneWordLookup?
    @State private var lexicon: DictionaryArticlePlace?
    @State private var preview: PreviewSheetState?
    @State private var image: FullScreenImageItem?
    @StateObject private var audio = AudioPlayer()
    @State private var followTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let loaded, loaded.pin.id == item.id {
                Text(loaded.pin.title).font(text.font(weight: .bold)).lineLimit(1)
                    .padding(.horizontal, 20)
                loaded.readingPage(size: text.size, image: showImage, audio: playAudio, follow: follow)
                    .id(page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .holdsOpenFiles(after: loaded.files) { [key = item.key] in .init(writings: [key]) }
            } else if missing {
                Text("This writing is unavailable.").foregroundStyle(.secondary).padding()
            } else {
                ProgressView().padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .lampCover(item: $image) { picture in
            FullScreenImageView(image: picture.image, caption: picture.caption,
                                isPresented: Binding(get: { image != nil }, set: { if !$0 { image = nil } }))
        }
        .lampSheet(item: $preview) { state in
            PreviewSheet(state: $preview, translationId: state.currentItem.translationId ?? translationID,
                         onNavigateToVerse: onNavigateToVerse, namedByLamp: true)
        }
        .lampSheet(item: $sheetWord) { lookup in
            lookup.view(translationID: translationID, navigate: onNavigateToVerse)
        }
        .dictionaryArticleSheet($lexicon, translationID: translationID, onNavigateToVerse: onNavigateToVerse)
        .onReceive(NotificationCenter.default.publisher(for: .writingPageSaved)) { notice in
            if notice.object as? LampPinnedItem.ID == item.id { revision &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .writingsDidChange)) { _ in revision &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
            loaded = nil
            image = nil
            audio.stop()
            revision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notice in
            if LibraryModulesChange.types(in: notice).contains(.devotional) { revision &+= 1 }
        }
        .task(id: revision) {
            let request = revision
            let writing = await item.loadWriting(store: store)
            guard !Task.isCancelled, request == revision, item.id == pane.study.pinned?.id else { return }
            if writing?.devotional != loaded?.devotional { page = UUID() }
            if let writing { pane.refreshWritingTitle(writing.pin) }
            // Shown already, so held by the page.
            if loaded != nil { writing?.files?.end() }
            loaded = writing
            missing = writing == nil
        }
        .onDisappear {
            followTask?.cancel()
            places.cancel()
            audio.stop()
        }
    }

    private func mediaURL(_ id: String) -> URL? {
        guard let ref = loaded?.devotional.media?.first(where: { LampExactID.same($0.id, id) }) else { return nil }
        return try? store.mediaURL(for: ref, writingId: item.key, moduleId: item.moduleID)
    }

    private func playAudio(_ id: String) {
        guard let url = mediaURL(id) else { return }
        audio.load(url: url)
        audio.togglePlayback()
    }

    private func showImage(_ id: String) {
        guard let url = mediaURL(id), let picture = UIImage(contentsOfFile: url.path) else { return }
        let block = loaded?.devotional.contentBlocks.first { $0.type == .image && $0.mediaId == id }
        image = FullScreenImageItem(image: picture, caption: block?.caption)
    }

    static func previewItem(for link: ModuleTextLink) -> PreviewItem? {
        switch link {
        case .passage(let verse, let end, let translation):
            let label = LampBibleReferenceFormatter.describeRange(from: verse, to: end ?? verse)
            return .verse(index: 0, verseId: verse, endVerseId: end, displayText: label, translationId: translation)
        default:
            return nil
        }
    }

    private func follow(_ url: URL) {
        followTask?.cancel()
        places.cancel()
        let link = ModuleTextLink(url)
        if let entry = Self.previewItem(for: link) {
            preview = PreviewSheetState(currentItem: entry, allItems: [entry])
            return
        }
        switch link {
        case .strongs(let key):
            let lookup = PhoneWordLookup.strongs(key, translationID: translationID)
            readerLexicon.open(lookup) { sheetWord = lookup }
        case .writing(let id):
            followTask = Task {
                guard let next = await LinkedWriting.load(id: id), !Task.isCancelled,
                      pane.study.pinned?.id == item.id else { return }
                pane.apply(.follow(next.pin))
            }
        case .dictionaryPlace(let link):
            places.openDictionary(link, url: url, user: .shared, follow: { next, place in
                pane.follow(next, at: place, from: item.id)
            }, local: { lexicon = $0 }, web: { openURL($0) })
        default:
            openURL(url)
        }
    }
}

extension EnvironmentValues {
    @Entry var openingNotesModule: Binding<String?>? = nil
}

/// A link selects a module for this reader only. An explicit choice in
/// the tools menu resumes the shared preference.
@propertyWrapper
struct NotesSelection: DynamicProperty {
    @Environment(\.openingNotesModule) private var opening
    @AppStorage("selectedNotesModuleId") private var preferred = "notes"

    var wrappedValue: String {
        get { opening?.wrappedValue ?? preferred }
        nonmutating set {
            opening?.wrappedValue = nil
            preferred = newValue
        }
    }

    var projectedValue: Binding<String> {
        Binding(get: { wrappedValue }, set: { value in
            if opening?.wrappedValue != nil {
                opening?.wrappedValue = value
            } else {
                preferred = value
            }
        })
    }
}

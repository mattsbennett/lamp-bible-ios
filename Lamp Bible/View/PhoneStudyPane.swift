import Combine
import LampCore
import LampModuleKit
import SwiftUI

/// All phone readers share one pane. The writing picker is transient because
/// a collection has no article or writing ID to save as a pin.
@MainActor @Observable
final class PhoneStudyPane {
    static let key = "study.pane"
    static let shared: PhoneStudyPane = {
        #if DEBUG && targetEnvironment(simulator)
        if StudyUITestLibrary.current != nil {
            return PhoneStudyPane(defaults: StudyUITestLibrary.preferences, aiEnabled: false)
        }
        #endif
        let features = AIFeatures.shared
        let pane = PhoneStudyPane(defaults: .standard, aiEnabled: features.isEnabled)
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
    private var writing = false
    private(set) var landing: DictionaryArticlePlace?
    private(set) var reveal = 0

    init(defaults: UserDefaults, aiEnabled: Bool) {
        self.defaults = defaults
        self.aiEnabled = aiEnabled
        recent = LampRecentPins(defaults: defaults)
        let saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LampStudyPane.self, from: $0) }
        study = saved?.gated(aiEnabled: aiEnabled)
            ?? LampStudyPane(phoneMode: defaults.string(forKey: "toolPanelMode"), aiEnabled: aiEnabled)
        if saved != study { save() }
        defaults.removeObject(forKey: "toolPanelMode")
    }

    private func save() {
        if let data = try? JSONEncoder().encode(study) { defaults.set(data, forKey: Self.key) }
    }

    func setAIEnabled(_ enabled: Bool) {
        aiEnabled = enabled
        if !enabled && study.isChatOpen { apply(.closeChat) }
    }

    var mode: ToolPanelMode {
        get {
            if study.isChatOpen { return .chat }
            if writing { return .devotionals }
            switch study.showing {
            case .pinned: return .pinned
            case .tool(.notes): return .notes
            case .tool: return .commentary
            }
        }
        set {
            switch newValue {
            case .notes: apply(.showTool(.notes))
            case .commentary: apply(.showTool(.commentary))
            case .chat: if aiEnabled { apply(.openChat) }
            case .pinned: apply(.showPinned)
            case .devotionals:
                apply(.showTool(study.tool))
                writing = true
            }
        }
    }

    func apply(_ action: LampStudyPane.Action, landing place: DictionaryArticlePlace? = nil) {
        let removing: Bool
        if case .unpin = action { removing = true } else { removing = false }
        // Removing an inactive pin leaves the open editor or chat in front.
        let covered = removing && study.isChatOpen
        let change = (covered ? study.applying(.closeChat).pane : study).applying(action)
        if !removing { writing = false }
        if study.pinned?.id != change.pane.pinned?.id { landing = nil }
        if let place, let item = change.pane.pinned {
            landing = DictionaryArticlePlace(.dictionaryEntry(moduleID: item.moduleID, key: item.key, anchor: place.anchor?.string))
        }
        study = (covered ? change.pane.applying(.openChat).pane : change.pane).gated(aiEnabled: aiEnabled)
        save()
        recent.record(change.toRecord)
    }

    func replacementLine(for item: LampPinnedItem) -> String? {
        guard let previous = study.applying(.pin(item)).replaced else { return nil }
        return "Replaces \(previous.title), which stays in Recent."
    }

    enum ArticleAction { case pin, open }

    func perform(_ action: ArticleAction, item: LampPinnedItem, place: DictionaryArticlePlace, in navigator: AppNavigator) {
        switch action {
        case .pin:
            apply(.pin(item), landing: place)
            defaults.set(true, forKey: "notesPanelVisible")
            reveal &+= 1
            PhoneLibraryPlaces.open(.reader, in: navigator)
        case .open:
            navigator.open(.dictionaryEntry(place))
        }
    }

    /// A lexicon link keeps its own sheet even when tapped in the pin.
    func follow(_ item: LampPinnedItem, at place: DictionaryArticlePlace, from origin: LampPinnedItem.ID,
                showLexicon: (DictionaryArticlePlace) -> Void) {
        guard mode == .pinned, study.pinned?.id == origin else { return }
        if item.kind == .lexiconEntry { showLexicon(place) }
        else { apply(.follow(item), landing: place) }
    }
}

extension LampPinnedItem {
    var articlePlace: DictionaryArticlePlace {
        DictionaryArticlePlace(moduleID: moduleID, key: key)
    }

    func menuTitle(in sources: [LampDictionarySource]) -> String {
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
    let writings: [(id: String, name: String)]
    var showWritingList: (() -> Void)?
    @AppStorage("selectedNotesModuleId") private var notesID = "notes"
    @AppStorage("selectedCommentarySeries") private var series = ""
    @AppStorage("selectedDevotionalsModuleId") private var writingID = WritingCollection.id
    @Environment(\.studyNavigator) private var navigator
    @State private var recent: [LampPinnedItem] = []
    @State private var sources: [LampDictionarySource] = []
    @State private var revision = 0
    private var selected: Bool { pane.mode == .pinned }

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                Section("Reader Tools") { tools }
            } label: {
                HStack(spacing: 4) {
                    VStack(spacing: 0) {
                        Text("Reader Tools")
                        if !selected { Text(toolName).font(.caption2) }
                    }
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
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
                        Label("Pin", systemImage: "pin")
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .contentShape(Capsule())
                    }
                    .accessibilityLabel("Pin")
                    .accessibilityIdentifier("lamp.study.pinMenu")
                }
            }
            .frame(maxWidth: .infinity)
            .modifier(StudyHalf(selected: selected))
        }
        .lineLimit(1)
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
    }

    @ViewBuilder private var tools: some View {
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
                series = name
                pane.mode = .commentary
            }
        }
        Divider()
        if writings.isEmpty {
            choice("Writing", selected: pane.mode == .devotionals) { selectWriting() }
        }
        ForEach(writings, id: \.id) { module in
            choice(DevotionalPickerView.displayName(ofModuleNamed: module.name),
                   selected: pane.mode == .devotionals && LampExactID.same(writingID, module.id)) {
                writingID = module.id
                selectWriting()
            }
        }
        if pane.aiEnabled {
            Divider()
            choice("Chat", selected: pane.mode == .chat) { pane.mode = .chat }
        }
    }

    private func selectWriting() {
        pane.mode = .devotionals
        showWritingList?()
    }

    private func choice(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(name, systemImage: "checkmark") }
            else { Text(name) }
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
        Button("Choose…", systemImage: "character.book.closed") { navigator?.open(.dictionaries) }
        if let item = pane.study.pinned {
            Divider()
            Button("Open in Dictionaries", systemImage: "arrow.up.forward.square") {
                navigator?.open(.dictionaryEntry(pane.landing ?? item.articlePlace))
            }
            Button("Unpin", systemImage: "pin.slash") {
                pane.apply(.unpin)
            }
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

import LampCore
import LampModuleKit
import SwiftUI

/// Which chats are listed.
enum ChatFilter: String, CaseIterable {
    case all, reader, writing

    static let settingKey = "library.chats.filter"

    var title: String {
        switch self {
        case .all: "All"
        case .reader: "Reader"
        case .writing: "Writing"
        }
    }

    func takes(_ chat: ListedChat) -> Bool {
        switch (self, chat.kind) {
        case (.all, _), (.reader, .reader), (.writing, .writing): true
        case (.reader, .writing), (.writing, .reader): false
        }
    }
}

/// One of the Mac's chats, as Chats lists it.
struct ListedChat: Identifiable, Equatable {
    enum Kind: Equatable {
        case reader
        /// A writing's one chat, listed by the writing.
        case writing(id: String)
    }

    /// The two kinds are named apart: a writing may have any id, a reader
    /// chat's included.
    enum ID: Hashable {
        case reader(LampExactID)
        case writing(LampExactID)
    }

    let summary: LampAgentRemoteChatSummary
    let kind: Kind

    /// Nil for a kind Chats doesn't list.
    init?(_ summary: LampAgentRemoteChatSummary) {
        switch summary.kind {
        case LampAgentRemoteChatSummary.reader:
            kind = .reader
        case LampAgentRemoteChatSummary.writing:
            guard let writingID = summary.writingID else { return nil }
            kind = .writing(id: writingID)
        default:
            return nil
        }
        self.summary = summary
    }

    var id: ID {
        switch kind {
        case .reader: .reader(LampExactID(summary.id))
        case .writing(let id): .writing(LampExactID(id))
        }
    }

    /// One row for each chat, in the Mac's order. A Mac can list a writing's
    /// chat twice, for the person's own writing and for a copy of it in a
    /// module: it is their own writing's.
    static func list(_ summaries: [LampAgentRemoteChatSummary]) -> [ListedChat] {
        var rows: [ListedChat] = [], places: [ID: Int] = [:]
        for chat in summaries.compactMap(ListedChat.init) {
            if let place = places[chat.id] {
                if chat.summary.acceptsMessages && !rows[place].summary.acceptsMessages { rows[place] = chat }
            } else {
                places[chat.id] = rows.count
                rows.append(chat)
            }
        }
        return rows
    }

    private var subtitle: String? { summary.subtitle.flatMap { $0.isEmpty ? nil : $0 } }

    var title: String {
        switch kind {
        case .reader: summary.title
        // The summary's own title is what was first asked.
        case .writing: subtitle ?? summary.title
        }
    }

    var passage: String? { kind == .reader ? subtitle : nil }

    /// Whether a search finds it, by the names its row shows.
    func isFound(by term: String) -> Bool {
        title.localizedStandardContains(term) || passage?.localizedStandardContains(term) == true
    }
}

/// What Chats shows of the Mac's chats, in the Mac's order: newest first.
struct ChatList {
    enum Status { case unpaired, offline, stale, refreshing, current }
    /// Why no chat is shown.
    enum Nothing: Equatable {
        /// There is none of these.
        case chats(ChatFilter)
        /// There are, and the search finds none.
        case matches
        /// The Mac's list is still to come.
        case yet
    }

    let status: Status
    let rows: [ListedChat]
    let query: String
    /// Nil where there are rows.
    let nothing: Nothing?

    init(
        chats: [LampAgentRemoteChatSummary], phase: AgentRemoteClient.Phase, paired: Bool, current: Bool,
        search: String, filter: ChatFilter
    ) {
        let listed = ListedChat.list(chats)
        switch phase {
        case .connected: status = current ? .current : .refreshing
        case .needsCode: status = .unpaired
        default:
            if !listed.isEmpty { status = .stale }
            else { status = paired ? .offline : .unpaired }
        }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        query = term
        let taken = listed.filter(filter.takes)
        rows = term.isEmpty ? taken : taken.filter { $0.isFound(by: term) }
        nothing = if !rows.isEmpty { nil }
            else if !taken.isEmpty { .matches }
            else if status == .refreshing { .yet }
            else { .chats(listed.isEmpty ? .all : filter) }
    }
}

/// Why a writing's chat didn't open.
@MainActor struct UnopenedWriting {
    static let title = "Can’t Open Writing"
    let message: String

    init(missing chat: ListedChat) {
        let here = LibrarySyncPass.here
        message = chat.summary.acceptsMessages
            ? "“\(chat.title)” isn’t on \(here). It may not have synced yet, or it may have been deleted."
            : "“\(chat.title)” isn’t in the modules on \(here)."
    }

    init(_ error: Error) { message = error.localizedDescription }
}

extension ListedChat {
    /// Opens a writing's chat over its writing, a page over Chats that Back
    /// returns from, or says in `failed` why it doesn't. `mac` is whose list
    /// it was chosen from. The navigator can hold what this gives it for as
    /// long as the window lasts, so nothing in it may lead back to the window.
    @MainActor @discardableResult
    func openWriting(
        _ id: String, in navigator: AppNavigator, on mac: String?, store: WritingStore = .shared,
        failed: Binding<UnopenedWriting?>
    ) -> Task<Void, Never> {
        navigator.openWriting(asScreen: true) { [weak navigator] in
            let result: Result<LinkedWriting?, Error>
            do {
                result = .success(try await LinkedWriting.load(
                    chatOf: id, isInstalled: !summary.acceptsMessages, on: mac, store: store
                ))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, navigator?.aiEnabled() == true else { return nil }
            switch result {
            case .success(let linked?): return linked
            case .success(nil): failed.wrappedValue = UnopenedWriting(missing: self)
            case .failure(let error): failed.wrappedValue = UnopenedWriting(error)
            }
            return nil
        }
    }
}

enum ReaderChatList {
    typealias Chat = LampAgentRemoteChatSummary

    /// The Mac's reader chats, without its writings' chats: what the reader's
    /// Chat panel lists.
    static func readers(_ chats: [Chat]) -> [Chat] {
        chats.filter { $0.kind == Chat.reader }
    }

    @MainActor static func open(
        _ chat: Chat, in navigator: AppNavigator, pane: PhoneStudyPane,
        resolve: (String) async -> String? = PhoneNotesAndHighlights.heldTranslation,
        show: (String) -> Bool
    ) async {
        guard pane.aiEnabled, chat.kind == Chat.reader else { return }
        let reading = chat.reading
        let verse = reading?.verse ?? reading?.chapter.map { $0 + 1 }
        var passage = AppNavigator.Passage(verseID: verse)
        if verse != nil, let id = reading?.translationID {
            passage.translationID = await resolve(id).map { LampExactID($0) }
        }
        guard !Task.isCancelled, pane.aiEnabled, show(chat.id) else { return }
        pane.showChat()
        if verse == nil {
            navigator.openReader()
        } else {
            navigator.open(.passage(passage))
        }
    }
}

struct ChatsView: View {
    @Environment(AppNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var client = AgentRemoteClient.shared
    var pane = PhoneStudyPane.shared
    var store = WritingStore.shared
    var resolve: (String) async -> String? = PhoneNotesAndHighlights.heldTranslation
    @AppStorage(ChatFilter.settingKey) private var filter = ChatFilter.all
    @State private var search = ""
    @State private var selection: ReaderChatList.Chat?
    @State private var unopened: UnopenedWriting?

    var body: some View {
        let list = ChatList(chats: client.chats, phase: client.phase, paired: !client.rememberedHosts.isEmpty,
                            current: client.hasCurrentList, search: search, filter: filter)
        let mac = client.chatsHostSecret
        VStack(spacing: 0) {
            switch list.status {
            case .unpaired:
                ContentUnavailableView("Not paired with your Mac", systemImage: "macbook.and.iphone", description: Text(
                    "In Lamp Bible on your Mac, open Settings › AI & Agents › Chats on iPhone and iPad › Pair a Device. On this device, open Reader › More › Chat and scan or enter the code."
                ))
            case .offline:
                ContentUnavailableView {
                    Label("Not connected to your Mac", systemImage: "wifi.slash")
                } description: {
                    Text("Open Lamp Bible on your Mac and check your network. To choose a Mac, open Reader › More › Chat.")
                } actions: {
                    Button("Try Again") { client.retry() }
                }
            default:
                LampShelfSearch(text: $search, prompt: "Search by title or passage")
                Picker("Chats shown", selection: $filter) {
                    ForEach(ChatFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)
                if list.status == .stale {
                    Text("Not connected to your Mac — showing the last list")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                    if case .unavailable = client.phase {
                        Button("Try Again") { client.retry() }
                    }
                } else if list.status == .refreshing {
                    ProgressView("Refreshing chats…")
                }
                if let nothing = list.nothing {
                    explanation(of: nothing, query: list.query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(list.rows) { row($0, on: mac, query: list.query) }
                        .scrollDismissesKeyboard(.immediately)
                        // Another kind starts at its newest.
                        .id(filter)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        .lampScreenBar {
            LampScreenHeader {
                LampHeaderTitle(LampLibraryPlace.chats.displayName)
            } actions: { EmptyView() }
        }
        .alert(UnopenedWriting.title, isPresented: Binding(
            get: { unopened != nil }, set: { if !$0 { unopened = nil } }
        ), presenting: unopened) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
        .onAppear {
            client.refreshChats()
            client.panelAppeared()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { client.refreshChats() }
        }
        .onDisappear { client.chatsDisappeared() }
        .task(id: selection?.id) {
            guard let selection else { return }
            defer { if self.selection?.id == selection.id && !Task.isCancelled { self.selection = nil } }
            await ReaderChatList.open(selection, in: navigator, pane: pane, resolve: resolve) { id in
                guard !client.isStartingChat, self.selection?.id == id,
                      client.chats.contains(where: { $0.id == id && $0.kind == selection.kind }) else { return false }
                client.show(chatID: id)
                return true
            }
        }
    }

    /// The last chosen is the one that opens.
    private func choose(_ chat: ListedChat, on mac: String?) {
        switch chat.kind {
        case .reader:
            navigator.giveUpLink()
            selection = chat.summary
        case .writing(let id):
            selection = nil
            chat.openWriting(id, in: navigator, on: mac, store: store, failed: $unopened)
        }
    }

    private func row(_ chat: ListedChat, on mac: String?, query: String) -> some View {
        let isReader = chat.kind == .reader
        return Button { choose(chat, on: mac) } label: {
            ChatRow(chat: chat, query: query)
        }
        .buttonStyle(.plain)
        .disabled(isReader && client.isStartingChat)
        .accessibilityHint(isReader ? "" : "Opens the writing")
        .accessibilityIdentifier("lamp.chats." + chat.summary.id)
    }

    @ViewBuilder private func explanation(of nothing: ChatList.Nothing, query: String) -> some View {
        switch nothing {
        case .yet:
            Color.clear
        case .matches:
            ContentUnavailableView.search(text: query)
        case .chats(.all):
            ContentUnavailableView(
                "No Chats", systemImage: LampLibraryPlace.chats.systemImage,
                description: Text("Ask about a passage with Chat in Reader, or about a writing with its Assistant.")
            )
        case .chats(.reader):
            ContentUnavailableView(
                "No Reader Chats", systemImage: LampLibraryPlace.reader.systemImage,
                description: Text("Ask about a passage with Chat in Reader.")
            )
        case .chats(.writing):
            ContentUnavailableView(
                "No Writing Chats", systemImage: LampLibraryPlace.writing.systemImage,
                description: Text("Ask about a writing with its Assistant.")
            )
        }
    }
}

private struct ChatRow: View {
    let chat: ListedChat
    let query: String

    private var summary: LampAgentRemoteChatSummary { chat.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            marked(chat.title).font(.headline)
            if chat.kind != .reader {
                HStack(spacing: 4) {
                    Image(systemName: LampLibraryPlace.writing.systemImage).accessibilityHidden(true)
                    Text(LampLibraryPlace.writing.displayName)
                }
                .foregroundStyle(.secondary)
            } else if let passage = chat.passage {
                marked(passage).foregroundStyle(Color.lampLink)
            } else {
                Text("No saved passage").foregroundStyle(.secondary)
            }
            Text("\(summary.providerName) · \(summary.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Default model")")
                .font(.subheadline).foregroundStyle(.secondary)
            if let date = summary.updatedAt {
                Text("Last active \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func marked(_ text: String) -> Text {
        guard !query.isEmpty, let range = text.localizedStandardRange(of: query) else { return Text(verbatim: text) }
        return Text(text[..<range.lowerBound]) + Text.findMatch(text[range]) + Text(text[range.upperBound...])
    }
}

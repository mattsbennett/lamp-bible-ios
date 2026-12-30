import LampCore
import LampModuleKit
import SwiftUI

struct ReaderChatList {
    typealias Chat = LampAgentRemoteChatSummary
    enum Status { case unpaired, offline, stale, refreshing, current }

    let status: Status
    let rows: [Chat]
    let query: String

    init(chats: [Chat], phase: AgentRemoteClient.Phase, paired: Bool, current: Bool, search: String) {
        let readers = Self.readers(chats)
        switch phase {
        case .connected: status = current ? .current : .refreshing
        case .needsCode: status = .unpaired
        default:
            if !readers.isEmpty { status = .stale }
            else { status = paired ? .offline : .unpaired }
        }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        query = term
        rows = readers.filter {
            term.isEmpty || $0.title.localizedStandardContains(term) || $0.subtitle?.localizedStandardContains(term) == true
        }
    }

    /// The Mac's reader chats, without its writings' chats: what a list of
    /// chats about passages shows, here and in the reader's Chat panel.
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
    @ObservedObject private var client = AgentRemoteClient.shared
    @State private var search = ""
    @State private var selection: ReaderChatList.Chat?

    var body: some View {
        let list = ReaderChatList(chats: client.chats, phase: client.phase, paired: !client.rememberedHosts.isEmpty,
                                  current: client.hasCurrentList, search: search)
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
                if list.status == .stale {
                    Text("Not connected to your Mac — showing the last list")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                    if case .unavailable = client.phase {
                        Button("Try Again") { client.retry() }
                    }
                } else if list.status == .refreshing {
                    ProgressView("Refreshing chats…")
                }
                if list.rows.isEmpty {
                    if !list.query.isEmpty {
                        ContentUnavailableView.search(text: list.query)
                    } else if list.status == .current {
                        ContentUnavailableView("No Chats", systemImage: LampLibraryPlace.chats.systemImage,
                                               description: Text("Open Chat in Reader to ask about a passage."))
                    }
                } else {
                    List(list.rows) { chat in
                        Button { selection = chat } label: {
                            ReaderChatRow(chat: chat, query: list.query)
                        }
                        .buttonStyle(.plain)
                        .disabled(client.isStartingChat)
                        .accessibilityIdentifier("lamp.chats." + chat.id)
                    }
                    .scrollDismissesKeyboard(.immediately)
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
            await ReaderChatList.open(selection, in: navigator, pane: .shared) { id in
                guard !client.isStartingChat, self.selection?.id == id,
                      client.chats.contains(where: { $0.id == id && $0.kind == selection.kind }) else { return false }
                client.show(chatID: id)
                return true
            }
        }
    }
}

private struct ReaderChatRow: View {
    let chat: ReaderChatList.Chat
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            marked(chat.title).font(.headline)
            if let passage = chat.subtitle, !passage.isEmpty {
                marked(passage).foregroundStyle(Color.lampLink)
            } else {
                Text("No saved passage").foregroundStyle(.secondary)
            }
            Text("\(chat.providerName) · \(chat.model.flatMap { $0.isEmpty ? nil : $0 } ?? "Default model")")
                .font(.subheadline).foregroundStyle(.secondary)
            if let date = chat.updatedAt {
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

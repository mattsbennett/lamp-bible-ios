import LampCore
import LampModuleKit
import SwiftUI

enum ContinueTarget {
    case place(LampLibraryPlace)
    case reading(ReadingMetaData, planID: String)
    case book(String)
    case writing(String)
    case deck(PresentationDeckEntry)

    /// Places use core's raw names. Qualify individual IDs by kind
    /// and preserve their bytes, including commas and Unicode spelling.
    var id: String {
        switch self {
        case .place(let place): place.rawValue
        case .reading: "reading"
        case .book(let id): "book." + Data(id.utf8).base64EncodedString()
        case .writing(let id): "writing." + Data(id.utf8).base64EncodedString()
        case .deck(let entry): "deck." + Data(entry.id.utf8).base64EncodedString()
        }
    }

    var place: LampLibraryPlace {
        switch self {
        case .place(let place): place
        case .reading: .plans
        case .book: .books
        case .writing: .writing
        case .deck: .decks
        }
    }

    var canKeep: Bool {
        if case .reading = self { return false }
        return true
    }

    var kind: String {
        switch self {
        case .place(let place): place.displayName
        case .reading: "Today’s Reading"
        case .book: "Book"
        case .writing: "Writing"
        case .deck: "Deck"
        }
    }
}

struct ContinueCard: Identifiable {
    let target: ContinueTarget
    let title: String
    var detail: String? = nil
    var date: Date = .distantPast
    var id: String { target.id }

    static func reading(in plans: [PlanMetaData], completed: Set<LampExactID>) -> ContinueCard? {
        var finished: ContinueCard?
        for plan in plans {
            let unread = plan.readingMetaData.filter { !completed.contains(LampExactID($0.id)) }
            guard let next = unread.first ?? plan.readingMetaData.first else { continue }
            let day = plan.displayDay.map { "Day \($0) · " } ?? ""
            let card = ContinueCard(
                target: .reading(next, planID: plan.id), title: next.description,
                detail: unread.isEmpty ? "All read" : "\(day)\(unread.count) to go"
            )
            if !unread.isEmpty { return card }
            if finished == nil { finished = card }
        }
        return finished
    }

    /// Resolve keeps against what is available here. An absent book can
    /// still be on the other phone, so leave its ID in the settings row.
    static func ordered(
        today: ContinueCard?, keeps: [String], recent: [ContinueCard], aiEnabled: Bool
    ) -> [ContinueCard] {
        var byID = Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for group in PhoneLibraryPlaces.groups(aiEnabled: aiEnabled) where group.id != .top {
            for place in group.places {
                byID[place.rawValue] = ContinueCard(target: .place(place), title: place.displayName)
            }
        }
        var seen = Set<String>()
        var cards: [ContinueCard] = []
        func append(_ card: ContinueCard) {
            if seen.insert(card.id).inserted { cards.append(card) }
        }
        if let today { append(today) }
        for id in keeps {
            if let card = byID[id] { append(card) }
        }
        for card in recent { append(card) }
        return cards
    }

    private static let limit = 8

    /// Book positions, writing edits and the deck shelf's modification
    /// dates are the history. Keep only the cards the strip can show.
    @concurrent static func recent(keeps: Set<String>) async -> [ContinueCard] {
        var cards: [ContinueCard] = []
        let books = ModuleDatabase.shared.books
        let positions = BookReadingState.store().positions().sorted {
            if $0.value.at == $1.value.at { return LampExactID($0.key) < LampExactID($1.key) }
            return $0.value.at > $1.value.at
        }
        var bookCount = 0
        for (id, position) in positions {
            if Task.isCancelled { return [] }
            let target = ContinueTarget.book(id)
            if !keeps.contains(target.id), bookCount >= limit { continue }
            guard let book = (try? books.getBookModule(id: id))
                ?? (try? BundledModuleDatabase.shared.getBookModule(id: id)) else { continue }
            let section = (try? books.getBookSectionTitle(id: position.sectionID, moduleId: id))
                ?? (try? BundledModuleDatabase.shared.getBookSectionTitle(id: position.sectionID))
            cards.append(ContinueCard(target: target, title: book.title, detail: section, date: position.updatedAt))
            if !keeps.contains(target.id) { bookCount += 1 }
        }

        let store = WritingStore.shared
        guard !Task.isCancelled else { return [] }
        let titles = try? await store.titles()
        guard !Task.isCancelled else { return [] }
        cards += await ContinueDeckListing.shared.cards(titles: titles, keeps: keeps)
        guard !Task.isCancelled else { return [] }
        if let titles, let dates = try? await store.modificationDates() {
            guard !Task.isCancelled else { return [] }
            for (id, date) in dates {
                guard let title = titles[id] else { continue }
                cards.append(ContinueCard(target: .writing(id), title: title, date: date))
            }
        }
        return newest(cards, keeps: keeps)
    }

    static func newest(_ cards: [ContinueCard], keeps: Set<String>) -> [ContinueCard] {
        let ordered = cards.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
        var count = 0
        return ordered.filter { card in
            if keeps.contains(card.id) { return true }
            count += 1
            return count <= limit
        }
    }
}

/// Imports and sync replace deck files atomically, changing the parent
/// directory's date. A writing appearing or disappearing can also change
/// which decks belong on the shelf.
actor ContinueDeckListing {
    static let shared = ContinueDeckListing(storage: .shared)
    private let storage: PresentationDeckStorage
    private struct Revision: Equatable {
        let dates: [Date?]
        let titles: WritingStore.Titles?
        let keeps: Set<String>
    }
    private var cached: (revision: Revision, cards: [ContinueCard])?

    init(storage: PresentationDeckStorage) { self.storage = storage }

    private func dates() -> [Date?] {
        [storage.importedStore, storage.syncedStore].map { store in
            try? store.decksDirectoryURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    func cards(
        titles: WritingStore.Titles?, keeps: Set<String>,
        read: @Sendable (PresentationDeckStorage) -> [PresentationDeckEntry] = { $0.entries() }
    ) -> [ContinueCard] {
        guard !Task.isCancelled else { return [] }
        let revision = Revision(dates: dates(), titles: titles, keeps: keeps)
        if let cached, cached.revision == revision { return cached.cards }
        let cards = read(storage).compactMap { deck -> ContinueCard? in
            if let titles, deck.isLeftover(hasWriting: { titles[$0] != nil }) { return nil }
            return ContinueCard(target: .deck(deck), title: deck.title, date: deck.modifiedAt ?? .distantPast)
        }
        // Older unkept decks can't make the combined list either.
        let result = ContinueCard.newest(cards, keeps: keeps)
        if !Task.isCancelled, dates() == revision.dates { cached = (revision, result) }
        return result
    }
}

struct ContinueStrip: View {
    let inLibrary: Bool
    let cards: [ContinueCard]
    let keeps: Set<String>
    let open: (ContinueTarget) -> Void
    let setKept: (String, Bool) -> Void
    @ScaledMetric(relativeTo: .body) private var cardWidth: CGFloat = 168

    var body: some View {
        if !cards.isEmpty {
            if inLibrary {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Continue").lampSectionHeader().padding(.leading, 6).accessibilityAddTraits(.isHeader)
                    row
                }
            } else {
                row
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Continue")
            }
        }
    }

    private var row: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(cards) { card in
                    button(card)
                        .buttonStyle(.plain)
                        .contextMenu {
                            if card.target.canKeep { keepButton(card.id) }
                        }
                }
            }
        }
    }

    @ViewBuilder private func button(_ card: ContinueCard) -> some View {
        if inLibrary {
            Button { open(card.target) } label: { label(card) }
        } else {
            Button { open(card.target) } label: { pill(card) }
                .accessibilityLabel(card.title)
                .accessibilityValue(keeps.contains(card.id) ? "Kept" : "")
                .accessibilityIdentifier("lamp.continue.\(card.id)")
        }
    }

    private func pill(_ card: ContinueCard) -> some View {
        let kept = keeps.contains(card.id)
        return HStack(spacing: 6) {
            Image(systemName: card.target.place.systemImage)
                .foregroundStyle(Color.accentColor).fixedSize()
            Text(card.title)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: cardWidth, alignment: .leading)
            if kept {
                Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor).fixedSize()
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(LampTheme.card, in: Capsule())
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    func keepButton(_ id: String) -> some View {
        let kept = keeps.contains(id)
        return Button(kept ? "Remove from Continue" : "Keep in Continue",
                      systemImage: kept ? "bookmark.slash" : "bookmark") {
            setKept(id, !kept)
        }
    }

    private func label(_ card: ContinueCard) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: card.target.place.systemImage)
                Text(card.target.kind.uppercased()).fontWeight(.semibold)
                if keeps.contains(card.id) {
                    Spacer(minLength: 0)
                    Image(systemName: "bookmark")
                    Text("Kept")
                }
            }
            .font(.caption2)
            .foregroundStyle(Color.accentColor)
            Text(card.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
            if let detail = card.detail {
                Text(detail).lineLimit(1)
            } else if card.date != .distantPast {
                Text(card.date.formatted(.relative(presentation: .named))).lineLimit(1)
            } else {
                Text(" ")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: cardWidth - 24, alignment: .leading)
        .padding(12)
        .background(LampTheme.card, in: RoundedRectangle(cornerRadius: LampTheme.Radius.card))
        .contentShape(Rectangle())
    }
}

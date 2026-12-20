import LampCore
import SwiftUI

/// The phone contributes only destinations. Core sets the order, groups,
/// labels and visibility of the rows.
enum PhoneLibraryPlaces {
    private static let screens: [LampLibraryPlace: AppNavigator.Screen] = [
        .search: .search, .bibles: .bibles, .commentaries: .commentaries,
        .books: .books, .dictionaries: .dictionaries, .plans: .plans, .quizzes: .quizzes,
        .notesAndHighlights: .notesAndHighlights, .chats: .chats,
        .writing: .writings, .decks: .decks, .modules: .modules(nil)
    ]

    static func groups(aiEnabled: Bool) -> [LampLibraryPlaces.Group] {
        LampLibraryPlaces.groups(available: Set(screens.keys).union([.today, .reader]), aiEnabled: aiEnabled)
    }

    @MainActor static func open(_ place: LampLibraryPlace, in navigator: AppNavigator) {
        switch place {
        case .today:
            navigator.pop(to: .today)
        case .reader:
            if case .passage = navigator.path.first {
                if let passage = navigator.backList.first, case .passage = passage {
                    navigator.pop(to: passage)
                }
            } else {
                navigator.open(.passage(.init()))
            }
        default:
            if let screen = screens[place] { navigator.open(screen) }
        }
    }
}

struct LibrarySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var aiFeatures = AIFeatures.shared
    @SceneStorage("library.scrollPosition") private var position: String?
    let current: LampLibraryPlace
    let strip: ContinueStrip
    let startModuleAction: (ModuleManagerView.Action) -> Void

    var body: some View {
        let groups = PhoneLibraryPlaces.groups(aiEnabled: aiFeatures.isEnabled)
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let top = groups.first, top.id == .top {
                        topRow(top.places).id("top")
                    }
                    strip.id("continue")
                    ForEach(groups.filter { $0.id != .top }) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            if let title = group.title {
                                Text(title).lampSectionHeader().padding(.leading, 6)
                            }
                            VStack(spacing: 0) {
                                ForEach(group.places) { place in
                                    if place != group.places.first { Divider().padding(.leading, 46) }
                                    row(place)
                                }
                            }
                            .background(LampTheme.card, in: RoundedRectangle(cornerRadius: LampTheme.Radius.card))
                        }
                        .id(group.places.first?.rawValue ?? "")
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .scrollPosition(id: $position)
            .background(LampTheme.groupedBackground)
            .navigationTitle(LampLibraryPlaces.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("Import Module", systemImage: "square.and.arrow.down") { startModuleAction(.importModule) }
                        Button("Create New Module", systemImage: "plus.square") { startModuleAction(.createModule) }
                    } label: {
                        Label("Import or Create…", systemImage: "plus")
                            .font(.subheadline)
                            .labelStyle(.titleAndIcon)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func topRow(_ places: [LampLibraryPlace]) -> some View {
        HStack(spacing: 8) {
            ForEach(places) { place in
                Button {
                    strip.open(.place(place))
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            Image(systemName: place.systemImage).foregroundStyle(Color.accentColor)
                            Text(place.displayName)
                        }
                        .fixedSize()
                        VStack {
                            Image(systemName: place.systemImage).foregroundStyle(Color.accentColor)
                            Text(place.displayName)
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(current == place ? LampTheme.tileFill : LampTheme.card,
                                in: RoundedRectangle(cornerRadius: LampTheme.Radius.tile))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("lamp.library.\(place.rawValue)")
                .accessibilityAddTraits(current == place ? .isSelected : [])
            }
        }
    }

    private func row(_ place: LampLibraryPlace) -> some View {
        Button {
            strip.open(.place(place))
        } label: {
            HStack(spacing: 10) {
                Image(systemName: place.systemImage)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                ViewThatFits(in: .horizontal) {
                    HStack { names(place) }.fixedSize()
                    VStack(alignment: .leading, spacing: 2) { names(place) }
                }
                Spacer(minLength: 0)
                if strip.keeps.contains(place.rawValue) {
                    Image(systemName: "bookmark").accessibilityLabel("Kept")
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("lamp.library.\(place.rawValue)")
        .contextMenu { strip.keepButton(place.rawValue) }
    }

    @ViewBuilder private func names(_ place: LampLibraryPlace) -> some View {
        Text(place.displayName)
        if let subtitle = place.subtitle {
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

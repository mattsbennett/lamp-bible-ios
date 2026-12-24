import LampCore
import SwiftUI

/// The phone contributes only destinations. Core sets the order, groups,
/// labels and visibility of the rows. Today, Read and Search are in the bar.
enum PhoneLibraryPlaces {
    private static let screens: [LampLibraryPlace: AppNavigator.Screen] = [
        .bibles: .bibles, .commentaries: .commentaries,
        .books: .books, .dictionaries: .dictionaries, .plans: .plans, .quizzes: .quizzes,
        .notesAndHighlights: .notesAndHighlights, .chats: .chats,
        .writing: .writings, .decks: .decks, .modules: .modules(nil)
    ]

    static func groups(aiEnabled: Bool) -> [LampLibraryPlaces.Group] {
        LampLibraryPlaces.groups(available: Set(screens.keys), aiEnabled: aiEnabled)
    }

    @MainActor static func open(_ place: LampLibraryPlace, in navigator: AppNavigator) {
        if let screen = screens[place] { navigator.open(screen) }
    }
}

/// One tab of the plan's bar. PlanView holds its scroll position, since only
/// the selected tab is mounted.
struct LibraryView: View {
    @ObservedObject private var aiFeatures = AIFeatures.shared
    @State private var window = WindowControlsInsets()
    @Binding var scroll: HeldScroll
    let strip: ContinueStrip
    let startModuleAction: (ModuleManagerView.Action) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        title.fixedSize()
                        Spacer(minLength: 8)
                        moduleMenu.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        title
                        moduleMenu
                    }
                }
                .padding(.leading, window.leading)
                .padding(.trailing, window.trailing)
                .background(WindowControlsInsetReader(insets: $window))
                strip
                ForEach(PhoneLibraryPlaces.groups(aiEnabled: aiFeatures.isEnabled)) { group in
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
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .holdsScroll($scroll)
        .background(LampTheme.groupedBackground.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private var title: some View {
        Text(LampLibraryPlaces.title)
            .font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("lamp.header.title")
    }

    private var moduleMenu: some View {
        Menu {
            Button("Import Module", systemImage: "square.and.arrow.down") { startModuleAction(.importModule) }
            Button("Create New Module", systemImage: "plus.square") { startModuleAction(.createModule) }
        } label: {
            Label("Import or Create…", systemImage: "plus")
                .font(.subheadline.weight(.semibold))
        }
        .menuIndicator(.hidden)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .frame(minHeight: 44)
        .accessibilityIdentifier("lamp.library.add")
    }

    private func row(_ place: LampLibraryPlace) -> some View {
        Button {
            strip.open(.place(place))
        } label: {
            HStack(spacing: 10) {
                Image(systemName: place.systemImage)
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: 24)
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

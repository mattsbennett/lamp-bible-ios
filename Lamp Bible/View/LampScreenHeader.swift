import SwiftUI
import LampCore

/// The controls use their actual widths, including any space the window
/// controls occupy. Reserve the larger end twice, even for a short title.
enum LampHeaderGeometry {
    static let expandedHeight: CGFloat = 54
    static let compactHeight: CGFloat = 38

    static func titleFrame(width: CGFloat, leading: CGFloat, trailing: CGFloat, ideal: CGFloat) -> CGRect {
        let clearance = max(leading, trailing)
        let inset = 16 + clearance + (clearance > 0 ? 8 : 0)
        let length = min(ideal, max(0, width - 2 * inset))
        return CGRect(x: (width - length) / 2, y: 0, width: length, height: 44)
    }
}

struct LampHeaderHistory {
    let steps: [AppNavigator.BackStep]

    @MainActor init(_ navigator: AppNavigator) {
        steps = navigator.backList
    }

    var backLabel: String {
        steps.first.map { "Back to \($0.displayName)" } ?? "Back"
    }

    static let libraryLabel = LampLibraryPlaces.title
}

/// The title gets a finite proposal so even a menu label can truncate.
private struct HeaderLayout: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? subviews.reduce(32) { $0 + $1.sizeThatFits(.unspecified).width + 8 },
               height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frame = LampHeaderGeometry.titleFrame(
            width: bounds.width,
            leading: subviews[0].sizeThatFits(.unspecified).width,
            trailing: subviews[2].sizeThatFits(.unspecified).width,
            ideal: subviews[1].sizeThatFits(.unspecified).width
        )
        subviews[0].place(at: CGPoint(x: bounds.minX + 16, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: bounds.minX + frame.midX, y: bounds.midY), anchor: .center,
                          proposal: ProposedViewSize(width: frame.width, height: height))
        subviews[2].place(at: CGPoint(x: bounds.maxX - 16, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

struct LampScreenHeader<Title: View, Actions: View>: View {
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    @Environment(\.dismiss) private var dismiss
    @State private var windowControls = WindowControlsInsets()

    var compact = false
    var showsDeparture = true
    /// A picker or preview presented over a screen leaves its host in place.
    var close: (() -> Void)? = nil
    /// A Settings sub-page dismisses within its tab.
    var backTo: String? = nil
    @ViewBuilder let title: () -> Title
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 8) { bar }
        } else {
            bar
        }
    }

    private var bar: some View {
        HeaderLayout(height: compact ? LampHeaderGeometry.compactHeight : LampHeaderGeometry.expandedHeight) {
            HStack(spacing: 0) {
                if !compact && showsDeparture { departure }
            }
            .padding(.leading, windowControls.leading)

            ZStack { title() }
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.primary)
                .modifier(HeaderGlass(shape: Capsule()))
                .accessibilityIdentifier("lamp.header.title")

            HStack(spacing: 8) {
                if !compact { actions() }
            }
            .padding(.trailing, windowControls.trailing)
        }
        .buttonStyle(.plain)
        .background(WindowControlsInsetReader(insets: $windowControls))
    }

    @ViewBuilder private var departure: some View {
        if let close {
            Button(action: close) { LampHeaderIcon("xmark") }
                .accessibilityLabel("Close")
                .modifier(HeaderGlass(shape: Circle()))
        } else if let navigator {
            let history = LampHeaderHistory(navigator)
            HStack(spacing: 0) {
                Menu {
                    if let backTo {
                        Button(backTo) { dismiss() }
                    }
                    ForEach(history.steps, id: \.self) { step in
                        Button(step.displayName) { navigator.pop(to: step) }
                    }
                } label: {
                    LampHeaderIcon("chevron.backward")
                } primaryAction: {
                    if backTo != nil { dismiss() }
                    else if let step = history.steps.first { navigator.pop(to: step) }
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .frame(width: 44, height: 44)
                .accessibilityLabel(backTo.map { "Back to \($0)" } ?? history.backLabel)
                .accessibilityIdentifier("lamp.header.back")
                Rectangle().fill(.secondary.opacity(0.3)).frame(width: 1, height: 24)
                Button(action: navigator.libraryTapped) { LampHeaderIcon(LampLibraryPlaces.systemImage) }
                    .accessibilityLabel(LampHeaderHistory.libraryLabel)
                    .accessibilityIdentifier("lamp.header.library")
            }
            .modifier(HeaderGlass(shape: Capsule()))
        } else {
            Button { dismiss() } label: { LampHeaderIcon("chevron.backward") }
                .accessibilityLabel("Back")
                .modifier(HeaderGlass(shape: Circle()))
        }
    }
}

struct LampHeaderIcon: View {
    let symbol: String
    init(_ symbol: String) { self.symbol = symbol }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct LampHeaderTitle: View {
    let name: String
    init(_ name: String) { self.name = name }

    var body: some View {
        Text(name)
            .font(.headline)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(height: 44)
            .accessibilityAddTraits(.isHeader)
    }
}

struct LampHeaderMore<Actions: View>: View {
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        Menu(content: actions) { LampHeaderIcon("ellipsis") }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .frame(width: 44, height: 44)
            .accessibilityLabel("More")
            .modifier(HeaderGlass(shape: Circle()))
    }
}

extension View {
    func lampScreenBar<Header: View>(@ViewBuilder _ header: () -> Header) -> some View {
        navigationBarBackButtonHidden(true)
            .toolbar(.hidden, for: .navigationBar)
            .readerHeaderBar(header)
    }

    func lampScreenHeader<Actions: View>(_ title: String, close: (() -> Void)? = nil,
                                         @ViewBuilder actions: @escaping () -> Actions) -> some View {
        lampScreenBar {
            LampScreenHeader(close: close) {
                LampHeaderTitle(title)
            } actions: {
                LampHeaderMore(actions: actions)
            }
        }
    }
}

/// Searchable collections keep their field below the custom bar.
struct LampShelfSearch: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !text.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(LampTheme.tileFill, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

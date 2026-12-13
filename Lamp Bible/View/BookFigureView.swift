import SwiftUI
import LampModuleKit

/// A book figure, such as a map or chart, drawn by its parts in the order
/// `BookFigureParts` gives: title, second line, caption, each child as a
/// section's block is drawn, its notes, then its legend as a key. Unboxed,
/// in the reader's own faces: a wide child table runs on into the margin,
/// scrolling, as any wide table does.
struct BookFigureView: View {
    let block: BookContentBlock
    let document: BookSectionDocument
    let moduleId: String
    let mediaByID: [String: MediaReference]
    let style: BookTextStyle
    /// The section's block the figure is, for its children's scroll ids.
    var blockIndex: Int? = nil

    var body: some View {
        let parts = BookFigureParts.parts(of: block)
        // Each child part's place among the figure's children, in order.
        var childNumbers: [Int: Int] = [:]
        for (offset, part) in parts.enumerated() {
            if case .child = part { childNumbers[offset] = childNumbers.count }
        }
        return VStack(alignment: .leading, spacing: style.fontSize * 0.6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { offset, part in
                if let blockIndex, let child = childNumbers[offset] {
                    partView(part)
                        .id(BookChildScrollID(block: blockIndex, child: child))
                } else {
                    partView(part)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func partView(_ part: BookFigureParts.Part) -> some View {
        switch part {
        case .title(let title):
            // A level-three heading's size, semibold: no smaller than the
            // headings it holds.
            text(title, scale: 1.1, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
        case .subtitle(let subtitle):
            text(subtitle, scale: 0.94)
                .foregroundStyle(.secondary)
        case .caption(let caption):
            text(caption, scale: 0.85)
                .foregroundStyle(.secondary)
        case .child(let child, let scope):
            BookBlockView(
                block: child,
                document: document,
                moduleId: moduleId,
                mediaByID: mediaByID,
                style: style,
                figureScope: scope
            )
        case .note(let note):
            text(note, scale: 0.85)
                .foregroundStyle(.secondary)
        case .legend(let entries):
            BookLegendKeyView(entries: entries, document: document, style: style)
        }
    }

    private func text(_ content: BookAnnotatedText, scale: Double, weight: Font.Weight = .regular) -> some View {
        BookInlineText(text: document.text(for: content), style: style, scale: scale, weight: weight)
            .lineSpacing(style.lineSpacing * (scale < 1 ? 0.8 : 1))
            .tint(.lampLink)
            // Wrapped, never cut off to a line, wherever it is laid out.
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A legend as a key: a row an entry, its swatch in the tint its cells take,
/// then its title. The label is left out: it is a key the data matches by
/// ("good-king"), not words for a reader, and the cells never show it. A
/// tinted cell tells VoiceOver its entry's title.
struct BookLegendKeyView: View {
    let entries: [BookLegend.Entry]
    let document: BookSectionDocument
    let style: BookTextStyle

    /// Colours that read on the page in light and in dark: the system's
    /// own, which shift with the appearance. Blue and orange first, which
    /// the commonest colour blindness still tells apart.
    private static let palette: [UIColor] = [
        .systemBlue, .systemOrange, .systemGreen, .systemPurple, .systemPink, .systemTeal,
    ]

    static func color(for entry: BookLegend.Entry) -> Color {
        Color(uiColor: palette[((entry.color % palette.count) + palette.count) % palette.count])
    }

    /// The fill a cell of `entry`'s takes over its own: a light wash.
    static func tint(for entry: BookLegend.Entry) -> some View {
        color(for: entry).opacity(0.24)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: style.fontSize * 0.35) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                HStack(alignment: .center, spacing: 8) {
                    ZStack {
                        Color(uiColor: .tertiarySystemFill)
                        Self.tint(for: entry)
                    }
                    .frame(width: style.fontSize * 1.1, height: style.fontSize * 0.8)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(Self.color(for: entry).opacity(0.6)) }
                    .accessibilityHidden(true)
                    // Wrapped, not cut off: a key's title can be a sentence.
                    BookInlineText(text: document.text(for: entry.text), style: style, scale: 0.85)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

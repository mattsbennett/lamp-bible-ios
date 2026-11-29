import LampModuleKit

/// A book figure's parts, in the order the reader draws them: the order core
/// reads them in (`LampBookDrawnText.lines(of:figures: .asParts)`), so that
/// a word search finds in a figure is drawn where search says it is.
///
/// A figure is drawn by its parts, never by its `content`: that is the
/// projection a book compiler writes for readers that know no figures.
enum BookFigureParts {
    enum Part: Equatable {
        case title(BookAnnotatedText)
        case subtitle(BookAnnotatedText)
        case caption(BookAnnotatedText)
        /// One of its blocks, drawn as a section's block is, with the legend
        /// its labels resolve against after its own.
        case child(BookContentBlock, BookLegend.Scope)
        case note(BookAnnotatedText)
        /// The figure's legend as a key: only entries with a title.
        case legend([BookLegend.Entry])
    }

    static func parts(of figure: BookContentBlock) -> [Part] {
        guard figure.type == "figure" else { return [] }
        var parts: [Part] = []
        // A part with nothing in it draws nothing, as core counts parts
        // (`LampBookDrawnText.drawsContentInstead`): drawn, an empty title
        // left a blank line above the caption.
        if let title = drawn(figure.title?.annotatedText) { parts.append(.title(title)) }
        if let subtitle = drawn(figure.subtitle?.annotatedText) { parts.append(.subtitle(subtitle)) }
        if let caption = drawn(figure.caption?.annotatedText) { parts.append(.caption(caption)) }
        // The figure's own colours first, then each child table's after
        // the ones before it, so no two entries on one figure share one.
        let key = BookLegend.key(figure.legend)
        var nextColor = key.count
        for child in figure.children {
            parts.append(.child(child, BookLegend.Scope(outer: key, firstColor: nextColor)))
            if child.type == "table" { nextColor += BookLegend.key(child.legend).count }
        }
        parts += figure.notes.compactMap(drawn).map(Part.note)
        if !key.isEmpty { parts.append(.legend(key)) }
        return parts
    }

    /// `text`, unless it is empty through and through: no words, footnote
    /// marker or annotation. Never one core says draws, which also needs an
    /// annotation to be a page marker or a picture's.
    private static func drawn(_ text: BookAnnotatedText?) -> BookAnnotatedText? {
        guard let text else { return nil }
        if text.text.isEmpty, text.footnoteReferences.isEmpty, text.annotations.isEmpty { return nil }
        return text
    }

    /// Every text `block` draws, in the order it draws them, through the
    /// same pieces its view draws by: what a section document styles ahead.
    static func drawnTexts(of block: BookContentBlock) -> [BookAnnotatedText] {
        switch block.type {
        case "figure":
            if LampBookDrawnText.drawsContentInstead(block) { return block.content.map { [$0] } ?? [] }
            return parts(of: block).flatMap(texts(of:))
        case "table":
            let columnCount = LampBookTableLayout.resolvedColumnCount(declared: block.columnCount, rows: block.rows)
            return BookTableFrames.drawn(rows: block.rows, columnCount: columnCount).compactMap(\.cell?.content)
                + BookLegend.key(block.legend).map(\.text)
        case "list":
            return block.items.flatMap(texts(of:))
        case "image", "audio":
            return block.caption.map { [$0.annotatedText] } ?? []
        case "thematic-break":
            return []
        default:
            return block.content.map { [$0] } ?? []
        }
    }

    /// Whether `block` draws a text core's section index doesn't list: a
    /// figure's parts, or a table's legend.
    static func drawsMoreThanIndexed(_ block: BookContentBlock) -> Bool {
        block.type == "figure" || (block.type == "table" && !BookLegend.key(block.legend).isEmpty)
    }

    static func texts(of part: Part) -> [BookAnnotatedText] {
        switch part {
        case .title(let text), .subtitle(let text), .caption(let text), .note(let text):
            [text]
        case .child(let block, _):
            drawnTexts(of: block)
        case .legend(let entries):
            entries.map(\.text)
        }
    }

    private static func texts(of item: BookListItem) -> [BookAnnotatedText] {
        [item.content] + item.children.flatMap(texts(of:))
    }
}

/// A legend drawn as a key, and what each labelled table cell is drawn as.
///
/// Labels are opaque: only a legend says what one means. A key lists the
/// entries that have a title, each with a colour from a small palette taken
/// in turn; a cell whose label is in a key is tinted with its entry's colour.
enum BookLegend {
    struct Entry: Equatable, Sendable {
        let label: String
        let title: String
        /// Which of the palette's colours, counted on past its end.
        let color: Int

        var text: BookAnnotatedText { BookAnnotatedText(text: title) }
    }

    /// Where a table's labels resolve after its own legend, and where its
    /// own key's colours start. A section's table has none.
    struct Scope: Equatable, Sendable {
        var outer: [Entry] = []
        var firstColor = 0

        static let section = Scope()
    }

    /// The key a legend draws: each entry with a title, coloured in turn
    /// from `firstColor`. A label given twice keeps both titles, as core's
    /// projection and search do; its cells take the first (`entry(for:)`).
    static func key(_ legend: [LampBookLegendEntry], firstColor: Int = 0) -> [Entry] {
        var entries: [Entry] = []
        for entry in legend where !entry.title.isEmpty {
            entries.append(Entry(label: entry.label, title: entry.title, color: firstColor + entries.count))
        }
        return entries
    }

    /// The entry a table cell is drawn as: its own label's, else its row's,
    /// each looked up in `keys` in turn — a figure's table's own key, then
    /// its figure's. A gap where no cell is takes its row's.
    static func entry(for cell: LampBookTableCell?, in row: LampBookTableRow, keys: [[Entry]]) -> Entry? {
        func lookUp(_ label: String?) -> Entry? {
            guard let label else { return nil }
            for key in keys {
                if let entry = key.first(where: { $0.label == label }) { return entry }
            }
            return nil
        }
        return lookUp(cell?.label) ?? lookUp(row.label)
    }
}

/// Where a picture's or recording's caption is drawn.
enum BookMediaCaption: Equatable {
    /// A section's: the media view's own line, plain, as it always was —
    /// the block's caption, else its media entry's.
    case onMedia(String?)
    /// A figure's: its own caption only (the media entry's would repeat
    /// the figure's), set beneath by the reader with its links and markers,
    /// and the media drawn without one.
    case beneath(BookAnnotatedText?)

    static func of(_ block: BookContentBlock, mediaCaption: String?, inFigure: Bool) -> Self {
        inFigure
            ? .beneath(block.caption?.annotatedText)
            : .onMedia(block.caption?.text ?? mediaCaption)
    }
}

import SwiftUI
import XCTest
import LampModuleKit
@testable import Lamp_Bible

/// The book reader's inline text: what the styler sets on each run of core's
/// resolved text, and the small capitals the reader draws in the face of
/// wherever the text sits.
final class BookTextStylerTests: XCTestCase {
    private let styler = BookTextStyler(footnoteNumbers: ["n1": 1], fontSize: 17, moduleID: "book")

    /// "the LORD said", its capitals after the first marked as small, as
    /// books mark them.
    private let lord = BookAnnotatedText(
        text: "the LORD said",
        annotations: [LampBookAnnotation(type: "smallcaps", start: 5, end: 8)]
    )

    private func runs(_ text: AttributedString) -> [(String, AttributeContainer)] {
        text.runs.map { (String(text[$0.range].characters), $0.attributes) }
    }

    /// The attributes of the one run `piece` is, failing if it spans several.
    private func attributes(of piece: String, in text: AttributedString, file: StaticString = #filePath, line: UInt = #line) -> AttributeContainer? {
        guard let range = text.range(of: piece) else {
            XCTFail("\(piece) not in \(String(text.characters))", file: file, line: line)
            return nil
        }
        let pieceRuns = text[range].runs
        XCTAssertEqual(pieceRuns.count, 1, "\(piece) is more than one run", file: file, line: line)
        return pieceRuns.first?.attributes
    }

    // MARK: Small capitals

    func testOnlyTheSmallCapitalRunTakesTheFontInSmallCapitals() throws {
        let font = Font.system(size: 20, weight: .semibold, design: .serif)
        let styled = styler.text(lord)
        let drawn = BookTextStyler.settingSmallCaps(in: styled, font: font)

        let pieces = runs(drawn)
        XCTAssertEqual(pieces.map(\.0), ["the L", "ORD", " said"])
        XCTAssertEqual(pieces[1].1.font, font.smallCaps())
        XCTAssertNil(pieces[0].1.font)
        XCTAssertNil(pieces[2].1.font)
        // Nothing else about the text changes.
        XCTAssertEqual(String(drawn.characters), "the LORD said")
    }

    /// The styler leaves small capitals to the view: it knows only the size,
    /// and a font of its own would replace a heading's face and weight.
    func testTheStylerSetsNoFontOnSmallCapitals() throws {
        let styled = styler.text(lord)
        XCTAssertTrue(styled.runs.allSatisfy { $0.font == nil })
        XCTAssertEqual(
            styled.runs[LampBookTextAttributes.SmallCaps.self].compactMap { $0.0 == true ? String(styled[$0.1].characters) : nil },
            ["ORD"]
        )
    }

    func testATextWithoutSmallCapitalsIsUnchanged() throws {
        let styled = styler.text(sample)
        XCTAssertEqual(BookTextStyler.settingSmallCaps(in: styled, font: .system(size: 20)), styled)
        let plain = styler.text(BookAnnotatedText(text: "the LORD said"))
        XCTAssertEqual(BookTextStyler.settingSmallCaps(in: plain, font: .system(size: 20)), plain)
    }

    func testPrintedMarkersAndFallbacks() {
        XCTAssertEqual(BookListMarker.text(label: "1.2.", index: 4, numbered: true), "1.2.")
        XCTAssertEqual(BookListMarker.text(label: "§"), "§")
        XCTAssertEqual(BookListMarker.text(label: nil, index: 4, numbered: true), "5.")
        XCTAssertEqual(BookListMarker.text(label: nil, index: 4), "•")
        XCTAssertEqual(BookListMarker.text(label: nil), "◦")
    }

    @MainActor
    func testSuperscriptKeepsFaceAndWeightAtTheDrawnScale() {
        let style = BookTextStyle(fontSize: 20, lineSpacing: 4, typeface: .serif)
        let text = styler.text(BookAnnotatedText(text: "x2", annotations: [
            LampBookAnnotation(type: "superscript", start: 1, end: 2)
        ]))
        let drawn = BookInlineText(text: text, style: style, scale: 1.25, weight: .bold).drawnText
        let raised = attributes(of: "2", in: drawn)
        XCTAssertEqual(raised?.font, Font.system(size: 25 * 0.68, weight: .bold, design: .serif))
        XCTAssertEqual(raised?.baselineOffset, 25 * 0.3)
        XCTAssertNil(attributes(of: "x", in: drawn)?.font)
        XCTAssertNil(attributes(of: "x", in: drawn)?.baselineOffset)
    }

    func testTextWithoutSuperscriptsIsUnchanged() {
        let text = styler.text(sample)
        XCTAssertEqual(BookTextStyler.settingSuperscripts(in: text, pointSize: 20, raisedFont: .body), text)
    }

    /// Drawn, the marked capitals come out smaller than written ones: the
    /// font reaches the letters. Measured against the same styled text drawn
    /// as a plain `Text`, since its runs alone change the width a little.
    @MainActor
    func testSmallCapitalsDrawNarrowerThanCapitals() throws {
        let style = BookTextStyle(fontSize: 20, lineSpacing: 4, typeface: .serif)
        let font = style.font(2)
        let styled = styler.text(lord)
        func width(_ view: some View) throws -> CGFloat {
            let renderer = ImageRenderer(content: view.fixedSize())
            renderer.scale = 1
            return try XCTUnwrap(renderer.uiImage).size.width
        }
        let small = try width(BookInlineText(text: styled, style: style, scale: 2))
        let capitals = try width(Text(styled).font(font))
        // "ORD" in small capitals at 40 points is about 12 points narrower.
        XCTAssertLessThan(small, capitals - 6, "small capitals \(small), capitals \(capitals)")

        try saveShot()
    }

    // MARK: The styler's other runs, pinned across its move

    /// A citation, a web link, a footnote marker, an original-language word,
    /// underlining and a page marker.
    private let sample = BookAnnotatedText(
        text: "Read Gen 1 or the site; logos, underline.",
        annotations: [
            LampBookAnnotation(type: "scripture", start: 5, end: 10, data: LampBookAnnotationData(startReference: 1_001_001)),
            LampBookAnnotation(type: "link", start: 18, end: 22, data: LampBookAnnotationData(url: "https://example.com/a")),
            LampBookAnnotation(type: "greek", start: 24, end: 29, data: LampBookAnnotationData(strongs: "G3056")),
            LampBookAnnotation(type: "emphasis", start: 31, end: 40, data: LampBookAnnotationData(style: "underline")),
            LampBookAnnotation(type: "page", start: 41, end: 41, data: LampBookAnnotationData(pageNumber: "12")),
        ],
        footnoteReferences: [LampBookFootnoteReference(id: "n1", offset: 10)]
    )

    func testTheStylerSetsLinksMarkersWordsAndPages() throws {
        let styled = styler.text(sample)
        let text = String(styled.characters)
        XCTAssertTrue(text.hasPrefix("Read Gen 1[1] or the site; logos, underline."), text)

        let plain = try XCTUnwrap(attributes(of: "Read ", in: styled))
        XCTAssertNil(plain.link)
        XCTAssertNil(plain.font)
        XCTAssertNil(plain.underlineStyle)

        let passage = try XCTUnwrap(attributes(of: "Gen 1", in: styled))
        XCTAssertEqual(passage.link, URL(string: "lampbible://verse/1001001"))
        XCTAssertNil(passage.underlineStyle)
        XCTAssertNil(passage.font)

        let web = try XCTUnwrap(attributes(of: "site", in: styled))
        XCTAssertEqual(web.link, URL(string: "https://example.com/a"))
        XCTAssertEqual(web.underlineStyle, .single)

        let marker = try XCTUnwrap(attributes(of: "[1]", in: styled))
        XCTAssertEqual(marker.link, URL(string: "lampbible://book-footnote/n1"))
        XCTAssertEqual(marker.font, Font.system(size: 17 * 0.68, weight: .medium))
        XCTAssertEqual(marker.baselineOffset, 17 * 0.3)

        let word = try XCTUnwrap(attributes(of: "logos", in: styled))
        XCTAssertEqual(word.link, URL(string: "lampbible://strongs/G3056"))
        XCTAssertEqual(word.foregroundColor, Color.lampOriginalLanguage)
        XCTAssertEqual(word.underlineStyle, .single)

        let underlined = try XCTUnwrap(attributes(of: "underline", in: styled))
        XCTAssertEqual(underlined.underlineStyle, .single)
        XCTAssertNil(underlined.link)

        let page = try XCTUnwrap(styled.runs[LampBookTextAttributes.Page.self].first { $0.0 != nil })
        XCTAssertTrue(String(styled[page.1].characters).contains("[p. 12]"))
        XCTAssertEqual(styled[page.1].runs.first?.font, Font.system(size: 17 * 0.7))
        XCTAssertEqual(styled[page.1].runs.first?.foregroundColor, Color.secondary)
    }

    func testAFootnoteURLIsEscaped() {
        XCTAssertEqual(BookTextStyler.footnoteURL("note 1"), URL(string: "lampbible://book-footnote/note%201"))
    }

    /// What a view drawing the text reads back from a marker's link, and
    /// nothing from any other.
    func testAFootnoteURLReadsBackAsItsNote() throws {
        for id in ["note 1", "appendix/7", "note%20a", "née?#&"] {
            XCTAssertEqual(BookTextStyler.footnoteID(in: try XCTUnwrap(BookTextStyler.footnoteURL(id))), id)
        }
        XCTAssertNil(BookTextStyler.footnoteID(in: try XCTUnwrap(URL(string: "lampbible://strongs/G3056"))))
        XCTAssertNil(BookTextStyler.footnoteID(in: try XCTUnwrap(URL(string: "lampbible://verse/45005020"))))
    }

    // MARK: Blocks drawn outside a book

    /// The numbers a document is given are the ones its blocks' markers
    /// read: a commentary unit's own, `[7]` here, not a book's.
    func testADocumentsMarkersReadTheNumbersItIsGiven() throws {
        let content = BookAnnotatedText(
            text: "A note here.",
            footnoteReferences: [LampBookFootnoteReference(id: "n1", offset: 6)]
        )
        let document = BookSectionDocument(
            sectionID: "unit", blocks: [BookContentBlock(type: "paragraph", content: content)],
            footnoteNumbers: ["n1": 7], fontSize: 16, moduleID: "esvsb", containingKind: "commentary"
        )
        XCTAssertTrue(document.isStyledAhead(content))
        let styled = document.text(for: content)
        XCTAssertEqual(String(styled.characters), "A note[7] here.")
        let marker = try XCTUnwrap(attributes(of: "[7]", in: styled))
        XCTAssertEqual(marker[LampBookTextAttributes.Footnote.self], LampBookFootnoteMark(id: "n1", number: 7, isMarker: true))
        XCTAssertEqual(marker.link, URL(string: "lampbible://book-footnote/n1"))
        XCTAssertEqual(document.footnoteIDs, ["n1"])
    }

    /// The tool panel's text as it is set, down to its smallest size, 12,
    /// below a book's smallest, 13.
    func testAToolStyleKeepsThePanelsSizeUnclamped() {
        let small = BookTextStyle.tool(LampToolText(size: 12, typeface: "sansSerif", lineSpacing: 3))
        XCTAssertEqual(small.fontSize, 12)
        XCTAssertEqual(small.lineSpacing, 3)
        XCTAssertEqual(small.typeface, .sansSerif)
        XCTAssertEqual(BookTextStyle.tool(LampToolText(size: 24, typeface: "serif", lineSpacing: 16)).fontSize, 24)
        // A book's own style still keeps to a book's scale.
        XCTAssertEqual(BookTextStyle(fontSize: 12, lineSpacing: 3, typeface: .serif).fontSize, 13)
    }

    // MARK: A look by eye

    /// Small capitals in the faces the reader draws them in, beside the same
    /// words without: saved where `BOOK_SHOTS_DIR` names (passed to the test
    /// run as `TEST_RUNNER_BOOK_SHOTS_DIR`), and only when asked, so no host
    /// fails the test over a picture. The sans row's italic "LORD" stays in
    /// full capitals: the system's sans italic has no small capitals to draw.
    @MainActor
    private func saveShot() throws {
        guard let directory = ProcessInfo.processInfo.environment["BOOK_SHOTS_DIR"] else { return }
        let quoted = BookAnnotatedText(
            text: "Thus saith the LORD, the LORD of hosts.",
            annotations: [
                LampBookAnnotation(type: "smallcaps", start: 16, end: 19),
                LampBookAnnotation(type: "smallcaps", start: 26, end: 29),
                LampBookAnnotation(type: "italic", start: 21, end: 38),
            ]
        )
        let rows: [(String, LampProseTypeface, Double, Font.Weight)] = [
            ("Body, serif", .serif, 1, .regular),
            ("Heading, bold", .serif, 1.25, .bold),
            ("Table header", .serif, 0.88, .semibold),
            ("Footnote, sans", .sansSerif, 0.85, .regular),
        ]
        let styler = styler
        let view = VStack(alignment: .leading, spacing: 14) {
            ForEach(rows, id: \.0) { label, face, scale, weight in
                let style = BookTextStyle(fontSize: 17, lineSpacing: 4, typeface: face)
                VStack(alignment: .leading, spacing: 4) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    BookInlineText(text: styler.text(quoted), style: style, scale: scale, weight: weight)
                    BookInlineText(text: styler.text(BookAnnotatedText(text: quoted.text)), style: style, scale: scale, weight: weight)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .frame(width: 420, alignment: .leading)
        .background(Color.white)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let data = try XCTUnwrap(renderer.uiImage?.pngData())
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("book-small-caps.png"))
    }
}

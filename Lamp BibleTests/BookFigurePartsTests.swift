import SwiftUI
import XCTest
import LampModuleKit
@testable import Lamp_Bible

/// A book figure drawn by its parts: in the order core reads them, with its
/// legends as keys and its labelled cells tinted, and every text it draws
/// styled ahead by the section document.
final class BookFigurePartsTests: XCTestCase {
    /// A figure with every part: title, second line, an annotated caption,
    /// a picture, a paragraph, a nested list, a heading, a table with its own
    /// legend, notes and the figure's legend — and the stored `content` a
    /// compiler writes for older readers, which the reader doesn't draw.
    private static let sectionJSON = #"""
    [
      {"type": "paragraph", "content": {"text": "Before the figure."}},
      {
        "type": "figure",
        "id": "fig-kings",
        "role": "chart",
        "title": "The Kings of Judah",
        "subtitle": "c. 930–586 BC",
        "caption": {"text": "Their reigns, as Kings and Chronicles give them (see 1 Kgs 15).",
                    "annotations": [{"type": "scripture", "start": 53, "end": 61, "data": {"sv": 11015001}}]},
        "content": {"text": "The stored projection, for readers that know no figures."},
        "children": [
          {"type": "image", "mediaId": "kings-map",
           "caption": {"text": "The divided kingdom (1 Kgs 12).",
                       "annotations": [{"type": "scripture", "start": 21, "end": 29, "data": {"sv": 11012001}}]}},
          {"type": "paragraph", "content": {"text": "Each king's verdict follows the record."}},
          {"type": "list", "listType": "bulleted", "items": [
            {"content": {"text": "Good kings"}, "children": [{"content": {"text": "Asa, Jehoshaphat"}}]},
            {"content": {"text": "Bad kings"}}
          ]},
          {"type": "heading", "level": 3, "content": {"text": "The reigns"}},
          {
            "type": "table",
            "columnCount": 3,
            "rows": [
              {"cells": [{"column": 0, "header": true, "content": {"text": "King"}},
                         {"column": 1, "header": true, "content": {"text": "Reign"}},
                         {"column": 2, "header": true, "content": {"text": "Verdict"}}]},
              {"label": "good-king",
               "cells": [{"column": 0, "content": {"text": "Asa"}},
                         {"column": 1, "content": {"text": "41 years"}},
                         {"column": 2, "label": "long-reign", "content": {"text": "Good"}}]},
              {"cells": [{"column": 0, "label": "bad-king", "content": {"text": "Abijam"}},
                         {"column": 1, "content": {"text": "3 years"}},
                         {"column": 2, "label": "mixture-king", "content": {"text": "Bad"}}]}
            ],
            "legend": [
              {"label": "good-king", "title": "Did right in the eyes of the LORD"},
              {"label": "long-reign", "title": "Reigned forty years or more"}
            ]
          }
        ],
        "notes": [{"text": "Dates are approximate."}, {"text": "Co-regencies are not shown."}],
        "legend": [
          {"label": "good-king", "title": "Good"},
          {"label": "bad-king", "title": "Bad"},
          {"label": "untitled", "title": ""},
          {"label": "mixture-king", "title": "Mixture of good and bad"}
        ]
      },
      {
        "type": "table",
        "rows": [{"cells": [{"column": 0, "label": "k", "content": {"text": "A section's table"}}]}],
        "legend": [{"label": "k", "title": "A section table's key"}]
      },
      {
        "type": "figure",
        "content": {"text": "A figure compiled before the projection, with only its own words."},
        "children": []
      }
    ]
    """#

    private static let blocks = LampPortableBookJSON.decodeArray(sectionJSON, as: BookContentBlock.self).items

    private var figure: BookContentBlock { Self.blocks[1] }
    private var childTable: BookContentBlock { figure.children[4] }
    private var sectionTable: BookContentBlock { Self.blocks[2] }
    private var contentOnlyFigure: BookContentBlock { Self.blocks[3] }
    private var imageChild: BookContentBlock { figure.children[0] }

    private func texts(_ lines: [[LampBookDrawnText.Field]]) -> [String] {
        lines.flatMap { $0.map(\.text.text) }
    }

    func testTheFixtureDecodesAsAFigureWithEveryPart() throws {
        XCTAssertEqual(Self.blocks.map(\.type), ["paragraph", "figure", "table", "figure"])
        XCTAssertEqual(figure.children.map(\.type), ["image", "paragraph", "list", "heading", "table"])
        XCTAssertEqual(childTable.legend.count, 2)
    }

    // MARK: Parts, against core's walk

    /// The figure's parts, flattened to the texts each draws, are core's
    /// `.asParts` lines, in order: a word search finds is drawn where it
    /// says, and nothing it leaves out is drawn.
    func testPartsDrawTheTextsCoreReadsInItsOrder() {
        let drawn = BookFigureParts.parts(of: figure).flatMap(BookFigureParts.texts(of:))
        let core = LampBookDrawnText.lines(of: figure, figures: .asParts).flatMap { $0.map(\.text) }
        XCTAssertEqual(drawn.map(\.text), core.map(\.text))
        XCTAssertEqual(drawn, core, "the annotations differ")
    }

    /// Each child alone, as the shared switch draws it, against core.
    func testEachChildDrawsWhatCoreReadsOfIt() {
        for child in figure.children {
            XCTAssertEqual(
                BookFigureParts.drawnTexts(of: child).map(\.text),
                texts(LampBookDrawnText.lines(of: child, figures: .asParts)),
                child.type
            )
        }
    }

    func testPartsComeInDrawingOrderAndLeaveTheStoredContentOut() {
        let parts = BookFigureParts.parts(of: figure)
        let kinds = parts.map { part -> String in
            switch part {
            case .title: "title"
            case .subtitle: "subtitle"
            case .caption: "caption"
            case .child(let block, _): block.type
            case .note: "note"
            case .legend: "legend"
            }
        }
        XCTAssertEqual(kinds, [
            "title", "subtitle", "caption",
            "image", "paragraph", "list", "heading", "table",
            "note", "note", "legend",
        ])
        let drawn = parts.flatMap(BookFigureParts.texts(of:)).map(\.text)
        XCTAssertFalse(drawn.contains { $0.contains("stored projection") })
        // The figure's key leaves out its untitled entry.
        guard case .legend(let key) = parts.last else { return XCTFail("no key") }
        XCTAssertEqual(key.map(\.title), ["Good", "Bad", "Mixture of good and bad"])
    }

    func testABlockOtherThanAFigureHasNoParts() {
        XCTAssertEqual(BookFigureParts.parts(of: sectionTable), [])
    }

    // MARK: A figure with only its content

    /// One a book compiled before the projection stores, with authored
    /// `content` and no parts: drawn as that content, as the old reader drew
    /// it, and styled ahead. A figure with parts never is.
    func testAFigureWithOnlyContentIsDrawnAsItsContent() throws {
        XCTAssertEqual(BookFigureParts.parts(of: contentOnlyFigure), [])
        XCTAssertTrue(LampBookDrawnText.drawsContentInstead(contentOnlyFigure))
        XCTAssertEqual(
            BookFigureParts.drawnTexts(of: contentOnlyFigure).map(\.text),
            ["A figure compiled before the projection, with only its own words."]
        )
        XCTAssertTrue(document().isStyledAhead(try XCTUnwrap(contentOnlyFigure.content)))
    }

    func testAFigureWithPartsOrNothingIsNotDrawnAsContent() {
        // The kings figure holds `content` too, the compiler's projection.
        XCTAssertNotNil(figure.content)
        XCTAssertFalse(LampBookDrawnText.drawsContentInstead(figure))
        XCTAssertFalse(LampBookDrawnText.drawsContentInstead(BookContentBlock(type: "figure")))
        XCTAssertFalse(LampBookDrawnText.drawsContentInstead(
            BookContentBlock(type: "figure", content: BookAnnotatedText(text: ""))
        ))
        XCTAssertFalse(LampBookDrawnText.drawsContentInstead(Self.blocks[0]))
        // Content of a marker alone, with no words, still draws the marker.
        XCTAssertTrue(LampBookDrawnText.drawsContentInstead(BookContentBlock(
            type: "figure",
            content: BookAnnotatedText(text: "", footnoteReferences: [LampBookFootnoteReference(id: "n1", offset: 0)])
        )))
        // A picture alone is a part, though it has no words.
        XCTAssertFalse(LampBookDrawnText.drawsContentInstead(BookContentBlock(
            type: "figure", content: BookAnnotatedText(text: "words"),
            children: [BookContentBlock(type: "image", mediaID: "m")]
        )))
    }

    /// Core's rule (1820e7a): an empty title, or a media annotation naming
    /// no picture, draws nothing, so a figure whose parts are only those is
    /// drawn as its content, not blank, as the phone's own rule drew it.
    func testAFigureWhosePartsDrawNothingIsDrawnAsItsContent() throws {
        let figures = LampPortableBookJSON.decodeArray(#"""
        [
          {"type": "figure", "title": "",
           "content": {"text": "Words compiled before the projection."}},
          {"type": "figure",
           "caption": {"text": "", "annotations": [{"type": "media", "start": 0, "end": 0, "data": {}}]},
           "content": {"text": "Words compiled before the projection."}}
        ]
        """#, as: BookContentBlock.self).items
        XCTAssertEqual(figures.count, 2)
        for figure in figures {
            XCTAssertTrue(LampBookDrawnText.drawsContentInstead(figure))
            XCTAssertEqual(
                BookFigureParts.drawnTexts(of: figure).map(\.text), ["Words compiled before the projection."]
            )
        }
    }

    /// A part with nothing in it isn't drawn beside the parts that are: an
    /// empty title left a blank line above the caption.
    func testAnEmptyPartIsNotDrawn() throws {
        let figure = try XCTUnwrap(LampPortableBookJSON.decodeArray(#"""
        [{"type": "figure", "title": "", "subtitle": "",
          "caption": {"text": "The caption."},
          "notes": [{"text": ""}, {"text": "A note."}]}]
        """#, as: BookContentBlock.self).items.first)
        XCTAssertFalse(LampBookDrawnText.drawsContentInstead(figure))
        XCTAssertEqual(
            BookFigureParts.parts(of: figure),
            [.caption(BookAnnotatedText(text: "The caption.")), .note(BookAnnotatedText(text: "A note."))]
        )
    }

    // MARK: Captions of pictures

    /// A figure's picture's caption is set beneath it by the reader with its
    /// annotations — here a scripture link — not handed to the media view as
    /// plain text; the media entry's caption is never used there.
    func testAFigurePicturesCaptionKeepsItsAnnotations() throws {
        let caption = BookMediaCaption.of(imageChild, mediaCaption: "The media entry's caption", inFigure: true)
        guard case .beneath(let text) = caption else { return XCTFail("\(caption)") }
        let annotated = try XCTUnwrap(text)
        XCTAssertEqual(annotated, imageChild.caption?.annotatedText)
        XCTAssertEqual(annotated.annotations.map(\.type), ["scripture"])
        XCTAssertTrue(document().isStyledAhead(annotated))
        XCTAssertEqual(
            BookMediaCaption.of(BookContentBlock(type: "image", mediaID: "m"), mediaCaption: "The media entry's caption", inFigure: true),
            .beneath(nil)
        )
    }

    /// A section's picture keeps the media view's plain line: its own
    /// caption, else its media entry's.
    func testASectionPicturesCaptionIsUnchanged() {
        XCTAssertEqual(
            BookMediaCaption.of(imageChild, mediaCaption: "The media entry's caption", inFigure: false),
            .onMedia("The divided kingdom (1 Kgs 12).")
        )
        XCTAssertEqual(
            BookMediaCaption.of(BookContentBlock(type: "image", mediaID: "m"), mediaCaption: "The media entry's caption", inFigure: false),
            .onMedia("The media entry's caption")
        )
    }

    // MARK: Legends

    private func scope(ofChild index: Int) throws -> BookLegend.Scope {
        for part in BookFigureParts.parts(of: figure) {
            if case .child(let block, let scope) = part, block == figure.children[index] { return scope }
        }
        throw XCTSkip("no child \(index)")
    }

    /// A child table's keys, own first, as its view looks labels up in.
    private func childTableKeys() throws -> [[BookLegend.Entry]] {
        let scope = try scope(ofChild: 4)
        return [BookLegend.key(childTable.legend, firstColor: scope.firstColor), scope.outer]
    }

    func testACellsOwnLabelNamesItsEntry() throws {
        let keys = try childTableKeys()
        let abijam = childTable.rows[2]
        XCTAssertEqual(BookLegend.entry(for: abijam.cells[0], in: abijam, keys: keys)?.title, "Bad")
    }

    func testACellWithoutALabelTakesItsRows() throws {
        let keys = try childTableKeys()
        let asa = childTable.rows[1]
        XCTAssertEqual(
            BookLegend.entry(for: asa.cells[0], in: asa, keys: keys)?.title,
            "Did right in the eyes of the LORD"
        )
        // A gap in the row, where no cell is, too.
        XCTAssertEqual(BookLegend.entry(for: nil, in: asa, keys: keys)?.label, "good-king")
    }

    func testACellsLabelComesBeforeItsRows() throws {
        let keys = try childTableKeys()
        let asa = childTable.rows[1]
        XCTAssertEqual(BookLegend.entry(for: asa.cells[2], in: asa, keys: keys)?.title, "Reigned forty years or more")
    }

    /// `good-king` is in both legends: the table's own names it. A label only
    /// the figure's names resolves there.
    func testAChildTablesLegendComesBeforeItsFigures() throws {
        let keys = try childTableKeys()
        let asa = childTable.rows[1]
        XCTAssertEqual(BookLegend.entry(for: nil, in: asa, keys: keys)?.title, "Did right in the eyes of the LORD")
        XCTAssertEqual(BookLegend.entry(for: nil, in: asa, keys: Array(keys.reversed()))?.title, "Good")
        let abijam = childTable.rows[2]
        XCTAssertEqual(BookLegend.entry(for: abijam.cells[2], in: abijam, keys: keys)?.title, "Mixture of good and bad")
    }

    func testALabelNoKeyNamesIsUntinted() throws {
        let keys = try childTableKeys()
        let header = childTable.rows[0]
        XCTAssertNil(BookLegend.entry(for: header.cells[0], in: header, keys: keys))
        // An untitled entry is not in the key, so its label tints nothing.
        let untitled = LampBookTableRow(cells: [LampBookTableCell(content: BookAnnotatedText(text: "x"), column: 0, label: "untitled")])
        XCTAssertNil(BookLegend.entry(for: untitled.cells[0], in: untitled, keys: keys))
        XCTAssertNil(BookLegend.entry(for: untitled.cells[0], in: untitled, keys: []))
    }

    /// No two entries on one figure share a colour: the figure's take the
    /// first, its table's the ones after.
    func testColoursRunOnAcrossAFiguresKeys() throws {
        let keys = try childTableKeys()
        XCTAssertEqual(keys[1].map(\.color), [0, 1, 2])
        XCTAssertEqual(keys[0].map(\.color), [3, 4])
        XCTAssertEqual(BookLegend.key(sectionTable.legend).map(\.color), [0])
    }

    /// Both titles are drawn, as core projects and searches both; a cell
    /// of that label takes the first.
    func testALabelGivenTwiceKeepsBothTitlesAndTintsByTheFirst() {
        let key = BookLegend.key([
            LampBookLegendEntry(label: "a", title: "First"),
            LampBookLegendEntry(label: "a", title: "Second"),
        ])
        XCTAssertEqual(key.map(\.title), ["First", "Second"])
        let row = LampBookTableRow(cells: [LampBookTableCell(content: BookAnnotatedText(text: "x"), column: 0, label: "a")])
        XCTAssertEqual(BookLegend.entry(for: row.cells.first, in: row, keys: [key])?.title, "First")
    }

    // MARK: Styled ahead

    private func document() -> BookSectionDocument {
        BookSectionDocument(
            sectionID: "s1", contentJSON: Self.sectionJSON, keyScriptures: [],
            footnoteNumbers: [:], fontSize: 18, moduleID: "book"
        )
    }

    /// Every text a figure draws, by core's walk of its parts, is styled in
    /// the document's init, off the main thread, rather than at draw; so is
    /// a section table's legend.
    func testAFiguresPartTextsAreStyledAhead() {
        let document = document()
        for field in LampBookDrawnText.lines(of: figure, figures: .asParts).joined() {
            XCTAssertTrue(document.isStyledAhead(field.text), field.text.text)
        }
        for field in LampBookDrawnText.lines(of: sectionTable, figures: .asParts).joined() {
            XCTAssertTrue(document.isStyledAhead(field.text), field.text.text)
        }
        XCTAssertTrue(document.isStyledAhead(BookAnnotatedText(text: "Before the figure.")))
    }

    /// A section read from its JSON is the one its decoded blocks make: the
    /// same blocks, passages, footnotes, headings and anchors, and every text
    /// styled ahead the same, its markers numbered as given.
    func testTheTwoDocumentInitsAgree() throws {
        let json = #"[{"type": "paragraph", "content": {"text": "A noted line.", "footnote_refs": "#
            + #"[{"id": "n2", "offset": 7}, {"id": "n1", "offset": 13}]}}, "#
            + Self.sectionJSON.dropFirst()
        let blocks = LampPortableBookJSON.decodeArray(json, as: BookContentBlock.self).items
        XCTAssertEqual(blocks.count, Self.blocks.count + 1)
        let keys = [try JSONDecoder().decode(BookScriptureRange.self, from: Data(#"{"sv": 1001001, "ev": 1001005, "label": "Gen 1"}"#.utf8))]
        let numbers = ["n1": 1, "n2": 2]
        let fromJSON = BookSectionDocument(
            sectionID: "s1", contentJSON: json, keyScriptures: keys,
            footnoteNumbers: numbers, fontSize: 18, moduleID: "book"
        )
        let fromBlocks = BookSectionDocument(
            sectionID: "s1", blocks: blocks, keyScriptures: keys,
            footnoteNumbers: numbers, fontSize: 18, moduleID: "book"
        )

        XCTAssertEqual(fromJSON.blocks, fromBlocks.blocks)
        XCTAssertEqual(fromJSON.blocks, blocks)
        XCTAssertEqual(fromJSON.footnoteIDs, ["n2", "n1"])
        XCTAssertEqual(fromJSON.footnoteIDs, fromBlocks.footnoteIDs)
        XCTAssertEqual(fromJSON.headings, fromBlocks.headings)
        XCTAssertEqual(fromJSON.references, fromBlocks.references)
        XCTAssertEqual(fromJSON.references.count, 3)
        XCTAssertEqual(fromJSON.anchorByID, fromBlocks.anchorByID)
        XCTAssertEqual(fromJSON.styler.containingKind, "book")
        XCTAssertEqual(fromBlocks.styler.containingKind, "book")

        let drawn = LampBookSectionIndex(blocks: blocks).annotatedTexts
            + blocks.filter(BookFigureParts.drawsMoreThanIndexed).flatMap(BookFigureParts.drawnTexts(of:))
        XCTAssertGreaterThan(drawn.count, 10)
        for content in drawn {
            XCTAssertTrue(fromJSON.isStyledAhead(content), content.text)
            XCTAssertTrue(fromBlocks.isStyledAhead(content), content.text)
            XCTAssertEqual(fromJSON.text(for: content), fromBlocks.text(for: content), content.text)
        }
        XCTAssertEqual(String(fromJSON.text(for: blocks[0].content).characters), "A noted[2] line.[1]")
        XCTAssertFalse(fromJSON.isStyledAhead(BookAnnotatedText(text: "Not in the section.")))
        XCTAssertFalse(fromBlocks.isStyledAhead(BookAnnotatedText(text: "Not in the section.")))
    }

    // MARK: Seen

    /// The figure drawn as the reader draws it, light and dark, saved where
    /// `BOOK_SHOTS_DIR` names (passed as `TEST_RUNNER_BOOK_SHOTS_DIR`), and
    /// only when asked. Its picture's media isn't in the book here, so it is
    /// drawn as the reader's missing-picture placeholder.
    @MainActor
    func testTheFigureDraws() throws {
        let document = document()
        let style = BookTextStyle(fontSize: 18, lineSpacing: 6, typeface: .serif)
        for scheme in [ColorScheme.light, .dark] {
            let view = VStack(alignment: .leading, spacing: style.paragraphSpacing) {
                ForEach(Self.blocks.indices, id: \.self) { index in
                    BookBlockView(
                        block: Self.blocks[index], document: document, moduleId: "test",
                        mediaByID: [:], style: style, leadIn: index == 0
                    )
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 28)
            .frame(width: 393, alignment: .leading)
            .background(scheme == .dark ? Color(white: 0.07) : Color.white)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height, 400)
            if let directory = ProcessInfo.processInfo.environment["BOOK_SHOTS_DIR"] {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try XCTUnwrap(image.pngData()).write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("book-figure-\(scheme == .dark ? "dark" : "light").png")
                )
            }
        }
    }

    /// A picture whose size its book records holds its own shape while it
    /// loads, so a link that landed below it in a figure isn't pushed off
    /// screen when it arrives (Codex). Without a size, the fixed placeholder.
    func testALoadingPictureHoldsItsOwnShape() {
        let sized = MediaReference(type: .image, filename: "map.png", mimeType: "image/png", width: 800, height: 400)
        XCTAssertEqual(ModuleMediaView.placeholderAspectRatio(of: sized), 2)
        XCTAssertNil(ModuleMediaView.placeholderAspectRatio(
            of: MediaReference(type: .image, filename: "map.png", mimeType: "image/png")
        ))
        XCTAssertNil(ModuleMediaView.placeholderAspectRatio(
            of: MediaReference(type: .image, filename: "map.png", mimeType: "image/png", width: 800, height: 0)
        ))
    }
}

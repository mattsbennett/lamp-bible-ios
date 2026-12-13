# Translation footnotes and cross-references in the reader

A translation's footnote and cross-reference markers drawn among a verse's
words in the iPhone reader, and the note each opens. The phone's half of
core's translation track (T6, its decoder, T7).

## Decisions

- Markers are characters in the text, tagged `.readerMarker` with the
  `ReaderNoteID` they open, as the Mac's apparatus marks are. TextKit 1 then
  breaks lines, finds taps and draws highlight bands across them unaided.
  Every consumer of the reader's offsets goes through one map,
  `ReaderVerseBody`, which reads a verse back without them.
- Footnotes draw as numerals 1, 2, … in the order drawn within the verse,
  raised, in the link colour. A cross-reference draws its printed label,
  raised and italic in the caption colour, or a dagger (†) where it has none.
- Unreferenced footnotes are placed by core's decoder, at the verse's end.
  The phone synthesises no places.
- `reader.showsCrossReferenceMarkers`, default true
  (`ReaderMarkerSettings.showsCrossReferencesByDefault`), shows
  cross-reference markers; footnote markers always show. The owner's call:
  shown by default, which the reader can turn off (items 1–3 shipped a
  hide key defaulting to hidden; corrected in item 4). One toggle row,
  "Cross-Reference Markers", on the reader's View Options page, behind
  `ReaderMarkerSettings.offersCrossReferenceToggle`, which item 4 turned
  on with the markers, so no build offered a switch that changed nothing.
- A cross-reference's passage row opens the verse preview, with its arrow to
  the reader, each passage named by its translation and shown unmapped.

## Where it stands

| Item | What | State |
|---|---|---|
| 1 | `.readerMarker`, insertion, `ReaderVerseBody` at every offset site | done |
| 2 | `TranslationVerse.crossReferencesJson`, read as text only | done |
| 3 | Note sheet, `(ref, kind, index)` lookup, hide toggle | done |
| 4 | Decode through core and place markers from its runs | done (core bb031a3) |
| 5 | Footnote styles and links (`resolvedContent`) | done (core bb031a3) |

## Where markers come from

`ChapterTextView` takes:

- `markers: [Int: [LampReaderFootnoteMarks.Insertion]]` holds core's
  insertions by verse ref, last marker first. Each has a UTF-16 `location`
  in the verse, its `order` in the drawn text, its `label` and the `kind`
  and stored `index` that identify the note a tap opens.
- `showsCrossReferenceMarkers: Bool`, default true.
- `onShowNote: (ReaderNoteID) -> Bool`: true when a note opened, which
  marks the tapped marker until `.lampLookedUpWordDismissed`.

`ReaderView` holds `chapterApparatus: ReaderChapterApparatus` (`apparatus`
by verse ref, and `markers` from it). Both background loads
(`VerseFetch.run()` and `LoadedVerses.planReading`) build it through one
function, `ReaderChapterApparatus.decoding(_:translationID:)`, from the
columns already read, off main; it is assigned on main beside the verses,
under the load's generation guard. Per verse:

1. `LampVerseApparatus.decode(footnotesJSON:footnoteRefsJSON:crossReferencesJSON:verseText:translationID:reference:)`,
   `cross_references_json` as stored text only (item 2). A missing or
   malformed column is none; a footnote no reference names is core's to
   place, at the verse's end.
2. `LampReaderVerseLayout(verse:apparatus:)` uses the verse's stored tags
   to read old Character offsets and the same explicit poetry lines the
   phone draws. Its `insertions()` numbers footnotes in reading order.
   Where markers meet, footnotes precede cross-references and each kind
   keeps its stored order.

`ReaderMarkerDrawing` hides cross-references when requested, then uses
`LampReaderFootnoteMarks.groupLeads` to find markers that still share a
place in right-to-left text.

`ReaderChapterApparatus.note(for:)` resolves a tapped marker from what the
app holds.

## The footnote sheet

- Draws `LampVerseFootnote.resolvedContent` (core's resolved italic, bold,
  small capitals, passages and links) through `BookTextStyler.styled(_:)`,
  the styler's entry for a text core already resolved, with
  `containingKind: LampTranslationNoteText.containingKind`, so a link opens
  only where its target names its module's kind and the module. Small
  capitals take the sheet's face (`BookInlineText`).
- A passage is written as a translation-named verse link,
  `lampbible://verse/<sv>[/<ev>]?translation=<id>`
  (`BookTextStyler.verseURL(_:translationID:)`), so `ModuleTextLink` gives
  `.passage(…, translationID:)` and the preview shows it unmapped, as a
  cross-reference's passage.
- A link opens as the commentary link sheet opens one: a commentary place
  through `CommentaryLinkOpener` (its note or front matter over the sheet
  in `CommentaryLinkSheet`), a book place through `BookPlaceOpener` (the
  book, full screen), a missing section or book in P1's alert.
- A link whose module isn't installed is drawn as plain words, its link
  and target taken off (`ReaderFootnoteText.styled`). Which are installed
  is found by one read when the sheet opens, off main
  (`ReaderFootnoteText.installed`: the bundled database, then the user's,
  each once), only for a note with links; until it returns, links draw
  plain. A commentary counts as installed where its volume for the link's
  Bible book is.

## Rules the map keeps

- Markers go in after the poetry-line block, from the back, at
  `verseTextStart + utf16Offset`; one inside a Character goes at its end, one
  past the text is dropped.
- A marker takes only the paragraph style of the character before it (the
  one at its place when first in the verse): never a word's Strong's tag, its
  hint or a highlight.
- No markers on a verse in the legacy `{word|H1234}` form, nor on one whose
  drawn length differs from `verse.text`'s UTF-16 length.
- Highlights, selections, `highlight(at:)`, the highlight panel, Search and
  Copy count the verse's words without markers. A highlight's start goes
  after the markers at it and its end before them; one spanning a marker is
  one band, its underline under the words only.
- A marker inside a tagged word parts it in two runs; a tap marks the whole
  word, joined by `AnnotatedWord.id` past every marker run between.
- Markers at one place (BSB Psalm 34:1 has two footnotes at 0) are drawn
  apart by a kern after each but the last, which adds no character.
- A selection of markers alone copies nothing and offers no Highlight or
  Search; a rebuild keeps a selection only while the drawn text is the same.
- Right to left (core's rule for both apps): in a verse whose first strong
  letter (or direction mark, passing over text already in an isolate) is
  right to left, markers sharing a place after right-to-left words are each
  held in FSI…PDI, so TAHOT 1 Sam 9:1's two notes read 1 then 2 in the
  line's direction. The isolates carry the marker attribute, so the map
  passes over them with the label; the kern goes on the closing PDI, which
  takes the verse's direction, so the space falls between the two. A lone
  marker, or one after a Latin word ("LORD¹"), is drawn as before.

## Accepted for now

- Look Up, Translate and Share see marker characters (an attachment-based
  marker would change only the marker factory). VoiceOver reads labels.

## Review findings left as they are

- The preview's arrow passes back a verse id only, and the reader reads it
  in its own translation (Codex, P3). Trigger: a cross-reference passage
  naming a translation other than the reader's. Impact: none today: the
  apparatus is decoded from the reader's own translation and core gives
  every passage that translation's id, so the two always agree. Revisit if
  a sheet ever shows another translation's apparatus (a companion column).
- Codex ran two rounds (round 2 found new classes: adjacent markers, a
  marker-only selection; both fixed). No third round was run, per the
  review rule, so round 2's fixes are reviewed only by their tests.

### Items 4 and 5 (Codex, one round)

Four findings, all fixed:

- P2: a note opened from the old verses during a translation switch named
  its passages by the reader's new translation. `ReaderNote` now carries
  its apparatus's `translationID`, and the footnote sheet writes passages
  in it. Taps on the old markers are left on: the note they open is the
  old translation's, whole.
- P3: linked module ids are compared by their bytes (`LampExactID`).
- P3: a footnote reference naming no footnote the verse has draws no
  marker and takes no number.
- P3: a link tapped in the footnote sheet cancels a read still running for
  an earlier one of either kind. No test: it lives in the view's tap
  handler, which the unit tests don't drive.

No second round: none was a P0 or P1, an ordinary-use P2 (the switch
window lasts one read), data loss, or a change to a shared shape.


### Right-to-left markers (Codex, three rounds)

- Round 1: the kern on a digit inside its left-to-right isolate fell on the
  label's far side (fixed: on the PDI, the drawn gap tested); a leading
  direction mark was passed over (fixed).
- Round 2: every label isolated moved a note after a Latin word to that
  word's start (fixed: only after right-to-left words); a gloss already in
  an isolate decided a verse's direction (fixed).
- Round 3, left as they are, with the change narrowed to markers sharing a
  place:
  - P2: an English verse and a Hebrew verse sharing one paragraph would
    resolve an isolate by the paragraph. Trigger: a translation mixing
    scripts verse to verse. Impact: none found: in the bundled database
    TAHOT's 23,261 verses are all right to left and every other
    translation's all left to right.
  - P3: two notes between the digits of a number in a Hebrew verse would
    part it. Trigger: digits in a right-to-left verse. Impact: none found:
    no Hebrew-script verse in any bundled translation has a digit.
  - Each round found a narrower bidi edge of the same rule; a fourth was
    not run. A per-character bidi resolution (CoreText's) would settle the
    class if a real case appears.

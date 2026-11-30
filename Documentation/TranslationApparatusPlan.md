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
- `reader.hidesCrossReferenceMarkers`, default true, hides cross-reference
  markers only. One toggle row on the reader's View Options page, shown
  once `ReaderMarkerSettings.offersCrossReferenceToggle` is true: item 4
  turns it on (and its test with it), so no build offers a switch that
  changes nothing.
- A cross-reference's passage row opens the verse preview, with its arrow to
  the reader, each passage named by its translation and shown unmapped.

## Where it stands

| Item | What | State |
|---|---|---|
| 1 | `.readerMarker`, insertion, `ReaderVerseBody` at every offset site | done |
| 2 | `TranslationVerse.crossReferencesJson`, read as text only | done |
| 3 | Note sheet, `(ref, kind, index)` lookup, hide toggle | done; no markers arrive yet |
| 4 | Decode through core and place markers from its runs | waits on core T6 + decoder |
| 5 | Footnote styles and links (`resolvedContent`) | waits on core T7 |

## The seam item 4 plugs into

`ChapterTextView` takes:

- `markers: [Int: [ReaderMarker]]`: verse ref to markers, each with `kind`
  (`.footnote` or `.crossReference`), `index` (into the verse apparatus's
  `footnoteReferences` or `crossReferences`, as core's
  `LampVerseLayout.Mark.index`), `utf16Offset` (UTF-16 into `verse.text`)
  and `label` (a cross-reference's printed label, nil for a dagger; not read
  for a footnote).
- `hidesCrossReferenceMarkers: Bool`.
- `onShowNote: (ReaderNoteID) -> Bool`: true when a note opened, which
  marks the tapped marker until `.lampLookedUpWordDismissed`.

`ReaderView` holds `chapterApparatus: ReaderChapterApparatus` (`apparatus`
by verse ref, and `markers` from it), empty for now. Item 4 fills it in both
background loads (`VerseFetch.run()` and `loadPlanReading`) through one
function:

1. `LampVerseApparatus.decode(footnotesJSON: verse.footnotesJson,
   footnoteRefsJSON: verse.footnoteRefsJson, crossReferencesJSON:
   verse.crossReferencesJson, verseText: verse.text, translationID:,
   reference: verse.ref)`.
2. `LampVerseLayout.runs(LampVerseOffsets(verse.text), lines:
   verse.poetryLines, indent:, stanzaBreak:, apparatus:)`, flattened over
   `Run.marks`. For each mark, `ReaderMarker(kind:, index: mark.index,
   utf16Offset: offsets.utf16Offset(ofScalar: mark.offset), label:
   apparatus.crossReferences[mark.index].label` for a cross-reference`)`.
3. Assign on main, for the reading it was read for.
4. Set `ReaderMarkerSettings.offersCrossReferenceToggle` to true.

The tap, sheet and toggle are wired; `ReaderChapterApparatus.note(for:)`
resolves a tapped marker from what the app holds.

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

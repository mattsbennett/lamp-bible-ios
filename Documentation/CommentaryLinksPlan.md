# Commentary links on the phone (P4, core RichModulesPlan 6.7)

What the phone does with a link a module, a writing or a commentary names,
item by item, with what each left open.

## Item 1: a passage Lamp names opens where `readerOpens` says

Lamp names a passage in the English scheme: a commentary's citations and
note passages, a book's citations, a writing's references, and any verse link
naming no translation. A link naming a translation (`?translation=X`) gives
X's own numbering and opens unmapped in X (core-56).

- `ReaderPlaces.opens(_:through:in:database:)` (`Lamp Bible/Data/ReaderPlaces.swift`)
  asks core's `LampVersification.readerOpens` of an installed translation: its
  declared scheme and departures (`TranslationDatabase.versification(of:)`),
  and for a verse 0 whether it holds the row (`verseExists`). nil where the
  translation isn't installed or has no verse there: stay put.
  `ReaderPlaces.shown` is the same for a preview, passing a reference in a
  translation's own numbering through unchanged.
- The phone's own verse-0 rule (a title opens at verse 1) is gone from
  `LampbibleURL`; a commentary link to a psalm's title now names verse 0.
- Shown: `VerseSheetContent` takes `namedByLamp`, part of its passage key, and
  reads the verses off main in `readPassage` (a child of its `.task`, kept only
  for the key it was started for). So a note on Psalm 3's title shows the
  title in a translation with a verse-0 row, and verse 1 in one without.
- Gone to: `PreviewSheet` takes `namedByLamp` and `readerTranslationId`. For an
  item naming no translation it reads, off main, where the passage starts in
  the reader's translation; the arrow shows once that is known and passes it,
  and stays hidden when there is nowhere to go. Other items keep their own
  verse.
- Hosts that set `namedByLamp`: the commentary panel (arrow in the window's
  reader translation), the book reader and its footnote sheet, and the
  writing view (its own references and the commentary links it holds, which
  lost the verse-0 rule with the copy). Search, cross-reference and lexicon
  previews are unchanged.
- Left for later: a deep link from outside to a psalm title's note
  (`DeepLinkManager.handleURL`) now hands the reader verse 0 unmapped, until
  item 7 routes it through `ReaderPlaces`. `StrongsAnalysisView`'s verse-0
  copy stays until core's `readerOpens(_:through:from:in:holds:)` lands.

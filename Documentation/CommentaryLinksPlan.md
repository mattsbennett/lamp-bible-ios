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
  translation isn't installed or has no verse there, by its numbering or by
  its rows (an Old Testament verse in a New Testament alone): stay put. An
  end on verse 900 or above (`43003999`, a whole chapter) is the English
  chapter's last verse, not a mistyped verse to drop.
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
  verse. The reader's translation is the host's word for it, else the
  window's reader's (`@SceneStorage("readerTranslationId")`, where a book's
  or a writing's arrow opens the reader), else the preview's.
- Hosts that set `namedByLamp`: the commentary panel (arrow in the window's
  reader translation), the book reader and its footnote sheet, and the
  writing view (its own references and the commentary links it holds, which
  lost the verse-0 rule with the copy). Search, cross-reference and lexicon
  previews are unchanged. A writing's link picker, which saves a passage
  naming no translation, offers the English scheme's chapters and verses.
- Interim: a commentary link from outside (`DeepLinkManager.handleURL`) to
  a verse 0 opens the reader at verse 1, the old rule kept for that route
  alone (the reader never settles on a verse 0 it lacks), until item 7 asks
  `ReaderPlaces` in the reader's translation. So from outside, a psalm
  title's note lands on verse 1 even in a translation with a title row. A
  verse link keeps its verse 0: a writing's preview arrow sends one it has
  already resolved in the reader's translation.
- Left: `StrongsAnalysisView`'s verse-0 copy stays until core's
  `readerOpens(_:through:from:in:holds:)` lands.

### Review (Codex, against eb47625)

Six P2s, all fixed with a test each: a whole chapter's 999 end dropped; a
start the translation's rows lack still opening; the outside link to a
psalm's title sent to verse 0; the book's and the writing's arrows mapped in
the default translation rather than the window reader's; the writing link
picker numbering by the default translation while saving English.

A second round found two more P2s, both fixed: the outside-link fallback
also moved a writing arrow's already-resolved verse 0 to verse 1 (now only
commentary links fall back; a test bites), and the tests' translations went
through the user-facing import, which publishes to a synced library if the
test host has one (they are now written straight to the database). The
older `CompiledModuleLandingTests` install the same way and still do; that
is outside this item.

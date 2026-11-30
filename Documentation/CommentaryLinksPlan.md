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

## The Strong's analysis rows (core d48d565)

A row in the Hebrew text's numbering opens by `readerOpens` with the Hebrew
as its source; the phone's last verse-0 copy is gone. A row names itself the
title by its English counterpart, so a Hebrew text numbering the
superscription as verse 1 still says "title". Opened in the reader, a verse
from an analysis in another translation goes through
`ReaderPlaces.opens(_:from:in:)` into the window reader's translation: a
title the reader keeps only as a heading opens at verse 1.

Taken back after a second review: the arrow into the reader from an
analysis in another translation. The view can't know the reader's
translation (standalone Search opens its own reader in the search's), so it
mapped into the wrong one, and mapped a Septuagint row's verse twice. Two
rounds finding the same class means the navigation itself must carry the
numbering it's in, for the host to map; that goes with item 7 (every jump
into the reader through `ReaderPlaces`). Until then, opening in the reader
from an analysis in another translation passes the verse as numbered
there, as before this change; for a psalm's title that translation keeps
as verse 0, a reader keeping it as a heading finds no verse 0.

Review (Codex, two P2s fixed as above). Left:
- **A row's marked snippet and the verse it opens can differ** where the
  reader's own tagged text numbers a verse's counterparts out of reading
  order (a tagged Vulgate's Isaiah 9:20–21). Trigger: such a translation as
  the reader's, tagged. Impact: the row's words are its source verse's,
  opening the neighbour. Stays: rare, and core's
  `LampSeptuagintSection.english` would take the destination to fix it.

## Item 4: the note sheet, and addresses for commentary targets

`Lamp Bible/View/CommentaryLinkSheet.swift`:

- `CommentaryLinkSheet(root:translationID:readerTranslationID:onNavigateToVerse:)`:
  a `NavigationStack(path:)` over `CommentaryLinkPage` (`.note`, and P3's
  `.frontMatter`), one `navigationDestination` switch, Close, and the verse
  preview (`namedByLamp`, the host's reader translation), lexicon and a
  unit's footnote over it. A link in a page reads where it goes through the
  sheet's own `CommentaryLinkOpener` and pushes the page it opens, so Back
  returns to the page that linked. It knows nothing of its host.
- `CommentaryNotePage` wraps `CommentaryLinkedNote` with a serial, so the
  same note linked twice is two pages, and decodes the volume's
  abbreviations once.
- `CommentaryNotePageView`: the outline trail, then `CommentaryUnitView` as
  the panel draws it, in a `ScrollViewReader`; lands once on the anchor's
  block and child through `landOnBlock` (each block in `CommentaryUnitView`
  is now `.id(index)`). Titled by the series, subtitled by the volume and
  chapter ("John 2"); the unit's own label is drawn in the page. (The plan
  said "label by `unit.label`": core's label is "v. 5" for a verse note,
  which names no book or chapter, so it stays in the page.)
- `CommentaryLinkOpening.page` / `.alert` / `passagePreview(_:through:)`:
  what a host does with an opening. A passage opens in the host's own
  preview, naming no translation, so every host shows it in Lamp's
  numbering: the panel (`openCommentaryReference`, stepping through the
  chapter's citations), the book reader (`showPassage`, through the
  section's), its footnote sheet, and the sheet.
- `CommentaryUnitView` takes `onCommentaryPlace` and `onBookPlace`; without
  the first (the search sheet), a note's passage opens as before.
- `BookTextStyler.placeURL(for:)` gives a commentary target core's address
  (`LampApplicationLink.placeURL`), and a scripture run with a note ("see
  note on…", `bookScriptureTarget`) takes the note's address in place of
  its verse. So a see-note run is no longer one of the passages a unit's
  previews step through (`CommentaryBlockCitation.citations` reads verse
  links only). ESVSB's John 1:7 note: "vv. 4–5" opens the note on 1:4–5.

Tests: `BookPlaceLinkTests` (a note's address, a see-note run, a bare
passage in a commentary, see-note runs out of the citations),
`CommentaryLinkReadTests.testAPlacesPassageIsPreviewedInLampsNumbering`.

## Item 5: books from the panel, notes from the book reader, ids by bytes

- `BookPlaces.readPlaceBook(moduleID:)`, P1's lookup lifted to a
  `@concurrent nonisolated static` read (cancellation checked between its
  reads), with `BookPlaces.opening(of:moduleID:in:)` mapping it to the book
  or P1's alert, and `BookPlaceOpener`, the `@MainActor` request-counted
  caller (a later tap or `cancel()` supersedes a read in flight). The book
  reader uses it in place of its detached read and `placeRequest`; the
  panel and the sheet open the book as a full-screen cover, or the alert
  (`View.bookPlaceAlert`).
- The book reader and its footnote sheet present the note sheet for a
  commentary link in book text (ESVSB-Library's see-note links), its
  passage in their previews.
- `LampBlockAnchor.find` (through `BookPlaces.anchor(of:in:)`) replaces
  `BookPlaces.anchorByID`, `BookBlockAnchor` and
  `BookSectionDocument.anchorByID`; `BookPlaces.resolve` and
  `BookPlaces.otherBook(of:from:)` compare ids with `LampExactID.same`.

Tests: `BookPlaceLinkTests.testIDsThatDifferOnlyInUnicodeFormAreTwo` (two
sections, two blocks and two books differing only in Unicode form),
`testALinkToAnotherBookOpensItOrSaysWhatIsMissing`, and `readPlaceBook` in
`testTheSectionKeysAreTheBooksSections`.

### Review of items 4–5 and P3 items 3–4 (Codex, against 2d0c6de)

Fixed, each with a test that bites: a link tapped on a sheet page whose
read finished after the reader went Back pushed over the previous page
(`CommentaryLinkSheet.isStill(on:_:)`); the panel's front-matter entry
skipped a volume installed under a bundled series' name
(`CommentaryFrontMatterEntry.preferring`); the front-matter tests' imports
could publish to a synced library (now skipped when sync is on, as the
links tests are). No second round: none of the fixes was a P0/P1, a P2
ordinary use hits, data loss or a shared shape.

Left:
- **Book selection compares row ids as Swift strings.** Trigger: a book
  whose sections' row ids (`module:section`) differ only in Unicode form.
  Impact: `BookPlaces.resolve` finds the right row, but `BookModuleView`'s
  `selectedSection` and `select` match by `String ==`, so the reader can
  show the first of the two. Stays: the reader's selection is P1's, by row
  id throughout; no book is known to do this. Carry `LampExactID` through
  the reader's selection when it is next changed.
- **The styled-text cache takes Unicode-equivalent targets for one.**
  Trigger: two identical labels in one section linking to places whose ids
  differ only in Unicode form. Impact: `BookSectionDocument`'s cache, keyed
  by `BookAnnotatedText` (Swift equality), styles the second with the first's
  address. Stays: the cache is the book reader's, shared by every module;
  keying it by bytes is its own change.
- **Commentary reads in the book reader and footnote sheet aren't
  cancelled when the reader moves on.** Trigger: a section change during
  the few milliseconds a link's read takes. Impact: the note sheet opens
  over the new section. Stays: the user tapped it, and the read is short.

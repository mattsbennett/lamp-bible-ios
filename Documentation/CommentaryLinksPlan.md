# Commentary links on the phone (P4, core RichModulesPlan 6.7)

What the phone does with a link a module, a writing or a commentary names,
item by item, with what each left open.

## Decisions

Taken with the plan (the lead's recommended options):

- A linked commentary unit opens in a **note sheet**; the sheet's arrow goes
  to the reader at the unit's passage with the panel on that commentary,
  landed on the **row** (not the block inside it).
- A note link to a commentary not installed opens its **passage**, in the
  host's preview, in Lamp's numbering.
- Front matter opens P3's pages in the same sheet (it drew no link until P3).
- No `lampbible` link in module text goes to the system.
- A verse link naming a translation is in that translation's numbering and
  opens unmapped; one naming none is English and goes through `readerOpens`
  (core-56). A jump into the reader from a translation's own text carries
  that translation, and the host, which knows its reader's, maps it.

| Link | Opens |
|---|---|
| Citation with no target; verse link | Verse preview, shown and left by `readerOpens` |
| "See note on…" scripture run | Note sheet |
| Commentary place resolving to a unit | Note sheet, at its block and child |
| The same resolving to a passage, or commentary not installed | Verse preview |
| Front matter | P3's page in the sheet, or "missing section" |
| Book place, from the panel or note sheet | `BookModuleView` as a full-screen cover, or P1's alert |
| Commentary link in a writing | Note sheet over the writing (item 7) |
| Commentary link from outside the app | Note sheet over the current screen; a passage in a reader (item 7) |

## Items 2–3: one reading of a link, one read of where it goes

`ModuleTextLink` (`Lamp Bible/Data/ModuleTextLink.swift`) reads every link
a module's text holds; `CommentaryLinkRead` / `CommentaryLinkOpener`
(`Lamp Bible/Data/CommentaryLinkRead.swift`) find which database holds the
module (bundled first, by bytes), ask core's `resolve` there, and read the
landing row's page to pick the unit by `unitID` and its trail.

Core 5a20973 (`LampCommentaryReader.page(…, chapterNumber: Int?, …)`, nil
reading the book's units filed under no whole chapter with their missing
parents) is taken: `pagedUnit` passes the row's chapter straight through, so
a unit filed under no chapter opens its note with its trail where it fell
back to its passage. Test: `CommentaryLinkReadTests.testAUnitFiledUnderNoChapterOpensItsNote`
(bit: with the old `guard let chapter` both installs gave "passage 43001001").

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
- A commentary link from outside (`DeepLinkManager.handleURL`) no longer
  takes the old verse-1 rule: item 7 sends it through the opener, its
  passage through `ReaderPlaces` in the reader's translation.
- `StrongsAnalysisView`'s verse-0 copy went with core d48d565 (below).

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

Taken back after a second review, and redone with item 7: the arrow into
the reader from an analysis in another translation. The view can't know
the reader's translation (standalone Search opens its own reader in the
search's), so it mapped into the wrong one, and mapped a Septuagint row's
verse twice. Two rounds finding the same class meant the navigation itself
must carry the numbering it's in, for the host to map: see "Navigation
carries its numbering" under item 7.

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

## Item 6: from the note sheet to the reader and the panel's row

- The note page's arrow (`CommentaryNotePageView`, "Open in Reader") shows
  once the note's passage is found, off main (`readReaderStart`, a child of
  the page's task, kept for its key), by `ReaderPlaces` in the reader's
  translation: the host's word, else the window's, else the previews'
  (`PreviewSheet.departureTranslation`). Hidden where the host gives no
  reader, the volume names no series (the panel couldn't show it), or the
  passage has nowhere to open.
- Tapped, it sets `selectedCommentarySeries`, `toolPanelMode = .commentary`
  and `notesPanelVisible`, asks `CommentaryLandings.shared.land(series:bookNumber:unitID:)`
  (`Lamp Bible/Data/CommentaryLanding.swift`), closes the sheet and moves
  the reader to the start.
- The panel computes `commentaryLanding(in:)` only on rows published for
  the request it shows (`commentaryRowsRequest == commentaryRequest`) and
  for the landing's series and book; `UIKitVerseList(landing:onLanded:)`
  scrolls to the index once per serial, after its own list-change verse
  scroll, and once laid out (a second pass after self-sizing). Made, the
  landing is cleared; one not made within 15 s (`CommentaryLanding.patience`)
  is dropped, so coming to that chapter later doesn't jump.
- `CommentaryPanelPages.rowIndex(holding:in:)`: the row whose unit, or one of
  whose folded units (`CommentaryPanelRow.foldedUnitIDs`, core's `Row.trail`),
  has the id, by `LampExactID`. Printed order, labels and the list's items
  are untouched.
- `UIKitVerseListController.scrollToVerse` does nothing when the row at the
  reading line (`indexAtReadingLine`) already starts at that verse.

Tests (each bit): `CommentaryLandingTests` — the second of two rows at one
verse (bit: landing on the first row at the unit's verse gave 0), a
title-only unit on the row whose trail holds it (bit: without the folded
ids, nil), ids by bytes (bit: Swift `==` gave 0), a landing's series, book
and staleness. `CommentaryLandingListTests` hosts the real list in a window:
it lands on row 2, the second at 1:5, and `scrollToVerse(1:5)` leaves it
there (bit: without the no-op, it pulled back to row 1).

Seen: the hosted list's frame after landing (row 2, "verse 5", at the top
under the inset), and the note sheet rendered with its arrow beside Close
(`CommentaryLinkReadTests.testTheNoteSheetDrawsItsArrow`, drawn to
`/tmp/p4y-landing` on the test host). Not seen: the whole trip in the app
(sheet → reader → panel scrolled), which needs a commentary installed in a
running app on a simulator; the parts are each seen or pinned above.

## Item 7: links from outside, links in writings, and navigation that carries its numbering

- `DeepLinkManager.handleURL(_:readerTranslationID:)` (`Lamp Bible/LampBibleApp.swift`)
  takes a commentary place (`DeepLinkManager.commentaryLink(in:)`, by
  `ModuleTextLink`) before the verse parser, and reads it off main
  (`commentaryRoute`, request-counted, a later link cancelling the last):
  a note or front-matter page is `pendingCommentaryPage`, presented by
  `ContentView` as `pendingReaderChat` is; a missing section is
  `pendingCommentaryAlert`; a passage opens a reader where `ReaderPlaces`
  puts it in the reader's translation (the scene's last, passed from
  `ContentBootstrapView`, else the default), with that translation, so a
  psalm's title opens at its verse 0 where that translation holds one, and
  at verse 1 where it doesn't. Item 1's verse-1 rule for this route is gone.
  The root sheet's arrows open a reader the same way (`openReader(at:translationID:)`).
- `DevotionalView` opens a commentary link in a writing through the opener:
  the note sheet over the writing, its passage in the writing's preview.
- `LampbibleURL` has no commentary case: a commentary URL parses to nil.

### Navigation carries its numbering

- `ReaderSource(reference:translationID:)`: a verse as the translation it was
  shown in numbers it. `ReaderDestination(translationID:open:)`: the host's
  reader, the translation it shows and how to go there;
  `ReaderDestination.start(of:in:)` maps through
  `ReaderPlaces.opens(_:from:in:)` off main.
- `StrongsAnalysisSheet` / `StrongsAnalysisView` take `reader:` in place of
  `onNavigateToVerse`. `VersePreviewSheet` takes `reader:` and `source:` in
  place of `onOpen`, resolves the start before offering Open in Reader
  (`openStart(_:for:)`), so the preview stays open when there is nowhere to
  go.
- A Septuagint row passes its Hebrew reference and the Hebrew text
  (`SeptuagintLoader.Verse.readerSource(shownIn:)`, `hebrewTranslationID`
  filled as the rows are read), not the verse it previews.
- Hosts name their reader: standalone Search its own reader in the search's
  translation (or, for results shown from another translation, that one);
  Search as a sheet the reader it was opened over (its translation is the
  search's); the lexicon sheet `readerTranslationId ?? translationId`, the
  panel passing the window's reader translation and the note sheet its
  arrow's. A lexicon entry's own references still go to the reader as
  numbered (Lamp's), as before.

Answers Codex's round 2 on the earlier attempt: the destination translation
comes from each host (standalone Search maps into the search's); a
Septuagint row maps from its Hebrew reference; Open in Reader appears only
once a destination is found.

Tests (each bit): `CommentaryLinkReadTests.testACommentaryLinkFromOutsideOpensItsNote`
(a URL through `handleURL` gives the note sheet; bit: without the commentary
branch no sheet came); `Lamp_BibleTests.testCommentaryLinksAreNotVerseLinks`
(bit: with the old case the parser gave a verse); `ReaderPlacesTests`:
`testALinkFromOutsideOpensItsPassageWhereTheReadersTranslationShowsIt`
(bit: an unmapped passage gave 19003000 in a translation without the title
row), `testAnAnalysisVerseOpensWhereTheHostsReaderShowsIt` (bit: mapping
from English lost Hebrew 51:3 in its own translation: nil), `testASeptuagintRowOpensFromItsHebrewReference`
(bit: the shown verse gave 3:2), `testOpenInReaderIsHiddenWhereThereIsNowhereToGo`
(bit: offering the raw verse at once showed the button before the read and
with nowhere to go).

## Measurement

Item 3's open question, an anchor absent under a top-level section (core
reads the rows below one at a time), measured once on ESVSB's module file
with core's `resolve` (core 5a20973, release build, on the Mac, load ~3.9,
no other build running; 5 timed runs after one traced):

| Link | Statements | Median |
|---|---|---|
| Genesis 1:1–11:26 section, anchor absent | 20 | 2.0 ms |
| Psalm 2 section, anchor absent | 9 | 0.3 ms |
| Either section, no anchor | 3 | 0.1 ms |

Genesis's opening section, ESVSB's largest kind, costs 20 statements and
2 ms: no index is wanted. A phone runs Debug builds of the app but core's
statements are SQLite's, so the count, not the Swift, is what scales.

## Review of items 6–7 (Codex, against 818cbf5)

Fixed, each with a test that bites:
- **The reader's jump undid a landing** where its numbering differs from
  the rows' (a Hebrew-numbered reader's Psalm 3:3 is the English 3:2): the
  list now holds a landed row for `landingHold` (1.5 s) against the
  reader's verse. `CommentaryLandingListTests` (bit: without the hold the
  reader's verse moved it to row 4).
- **A lexicon's search mapped into the search's translation**, not the
  reader it opens: `SearchView(…readerTranslationId:)` and
  `LexiconSearchSheet.readerTranslationId` carry the host's reader;
  `SearchView.readerTranslation(standalone:shown:searched:hostReader:)`.
  `ReaderPlacesTests.testASearchsVerseOpensInTheReaderItGoesTo` (bit: the
  search's translation came back).
- **A linked writing's sheet stayed over the reader** its note's (or
  preview's) arrow opened by a link: `DevotionalView.closeHost`, given by
  `LinkedWritingSheet`, closes it first (`openThroughLink`).
  `ReaderPlacesTests.testAWritingsSheetClosesBeforeItsVerseOpens` (bit: the
  link opened with the sheet left up).
- **A commentary link's read outlived a later link** from outside: every
  `handleURL` cancels one in flight.
  `CommentaryLinkReadTests.testALaterLinkFromOutsideSupersedesACommentaryRead`
  (bit: the superseded note opened after the verse).

Left:
- **The panel shows the reader's chapter, not the note's.** Trigger: a
  reader whose chapters differ from English where the note sits (Malachi
  4:1 is the Hebrew 3:19; the Septuagint's Psalms), or a note filed under
  no chapter. Impact: the reader moves and the panel shows that chapter's
  commentary, but the landing finds no row and is dropped after 15 s.
  Stays: the panel reads commentary by the reader's chapter number in every
  case, not only after a landing; loading the note's own chapter is a
  change to what the panel shows, for core's verse mapping to answer
  (which commentary chapter a reader's chapter shows).
- **An outside link's sheet can't show over another root sheet.** Trigger:
  a commentary link arriving while a writing or reader-chat sheet is up.
  Impact: the note appears once that sheet is closed. Stays: the same holds
  for a reader chat a notification opens; routing either through whatever
  is presented is its own change.
- **The arrow picks the panel's volume by series name.** Trigger: an
  installed commentary whose series name and Bible book match a bundled
  one of another module. Impact: the panel shows the bundled volume and the
  landing finds no row. Stays: the panel itself has no way to choose a
  module under one series name; none is known to collide.
- **Landings are one for the app.** Trigger: two windows (iPad) each with a
  panel, the arrow tapped in one. Impact: the other window's panel could
  take the landing if its rows for that series and book publish first.
  Stays: rare, harmless (a scroll), and it expires in 15 s.

A second round ran because the writing-sheet fix answers a P2 in ordinary
use.

### Round 2 (Codex, against 818cbf5, at 7c7bd60)

Fixed, each with a test that bites:
- **A verse its translation holds but its scheme doesn't number lost Open
  in Reader** in that same translation (the bundled Septuagint's Proverbs
  24:35, a regression from mapping every jump): `ReaderDestination.start`
  opens the verse itself where source and reader are one translation holding
  its row. `ReaderPlacesTests.testAVerseOpensInItsOwnTranslationWhereItsSchemeLacksIt`
  (bit: without it, nil).
- **The landing's hold swallowed a drag's verse** that settled within it: a
  drag of the reader (`ToolPanelScrollable.readerBeganDragging`) or of the
  panel ends the hold. `CommentaryLandingListTests` (bit: the drag's verse
  was held off).

Stopped here: both rounds found the same class, a landing that doesn't
reach the row it was made for (round 1, the reader's jump undoing it;
round 2, the next two below). Left, for the lead:
- **The panel shows the reader's chapter, not the note's** (again; above).
- **An outside note's landing can be taken by the panel already open.**
  Trigger: a commentary link from outside, its note's arrow tapped while
  the scene's reader under the plan screen shows that series, book and
  chapter. Impact: that panel lands and clears the landing during the
  0.1 s before `PlanView` pushes the new reader, whose panel then scrolls
  by verse: the first row at the verse where several share it. Stays: the
  landing would need an owner (the reader the arrow opens), which the
  root sheet can't name before `PlanView` makes it; the same design
  question as one landing for the app.
- **A writing opened from a writing leaves the outer sheet up** when the
  inner one's arrow opens the reader by a link (P3). Trigger: a writing
  linked from a writing already in a sheet. Impact: the outer writing's
  sheet covers the reader. Stays: the dismissal would need to run up the
  chain of linked-writing sheets; one level, the usual case, is fixed.

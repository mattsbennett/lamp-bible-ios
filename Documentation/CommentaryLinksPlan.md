# Commentary links on the phone (P4, core RichModulesPlan 6.7)

What the phone does with a link a module, a writing or a commentary names,
item by item, with what each left open.

## Decisions

Taken with the plan (the lead's recommended options):

- A linked commentary unit opens in a **note sheet**; the sheet's arrow goes
  to the reader at the unit's passage with the panel on that commentary,
  landed on the **row** (not the block inside it). Where the note is filed
  under a chapter the reader isn't showing (another numbering's, as
  Malachi 4 beside a Hebrew-numbered Malachi 3, or no chapter at all), the
  panel opens the note's own chapter, marked as away from the reader's,
  with a way back (owner, via core-56; "The panel opens the note's own
  chapter" below).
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
  and `notesPanelVisible`, asks `CommentaryLandings.shared.land(_:readerStart:)`
  (`Lamp Bible/Data/CommentaryLanding.swift`), closes the sheet and moves
  the reader to the start.
- The panel computes `commentaryLanding(in:)` only on rows published for
  the request it shows (`commentaryRowsRequest == commentaryRequest`), and
  only once its reader has arrived at the start, in its chapters or on the
  note's own page (`CommentaryLanding.rowToLand`; "The panel opens the
  note's own chapter" below); `UIKitVerseList(landing:onLanded:)`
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
- **A reader numbered differently gets commentary by its own chapter
  number.** Resolved: the panel reads the English chapters a reader's
  chapter covers ("The panel reads the English chapters a reader's chapter
  covers (core-97)", below). (Was "The panel shows the reader's chapter, not the note's";
  the arrow's case is answered by "The panel opens the note's own chapter"
  below.) Trigger: a reader whose chapters differ from English (a
  Hebrew-numbered Malachi 3, the Septuagint's Psalms), reading on with no
  arrow. Impact: the panel shows the commentary's chapter of that number,
  which may not cover the verses in view (Malachi 3 without the English
  4:1–6). Stays: which commentary chapter a reader's chapter shows is for
  core's verse mapping to answer, for every reader, not the arrow's alone.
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
  panel, the arrow tapped in one, the other window's reader already at the
  chapter the arrow sends its own reader to. Impact: that other panel
  takes the landing first: a scroll, or the note's own page under the
  away bar, whose way back undoes it. A panel whose reader is elsewhere
  waits for it to arrive, and the landing expires there unused. Stays:
  rare, harmless, and it expires in 15 s.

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
- **The panel shows the reader's chapter, not the note's** (again; above):
  the arrow's case is now answered ("The panel opens the note's own
  chapter").
- **An outside note's landing can be taken by the panel already open.**
  Trigger: a commentary link from outside, its note's arrow tapped while
  the scene's reader under the plan screen shows that series and is
  already at the chapter the arrow opens. Impact: that panel lands, or
  opens the note's page, and clears the landing during the 0.1 s before
  `PlanView` pushes the new reader, whose panel then shows the reader's
  chapter, scrolled by verse: the first row at the verse where several
  share it, or no row of a note filed elsewhere. Stays: the
  landing would need an owner (the reader the arrow opens), which the
  root sheet can't name before `PlanView` makes it; the same design
  question as one landing for the app.
- **A writing opened from a writing leaves the outer sheet up** when the
  inner one's arrow opens the reader by a link (P3). Trigger: a writing
  linked from a writing already in a sheet. Impact: the outer writing's
  sheet covers the reader. Stays: the dismissal would need to run up the
  chain of linked-writing sheets; one level, the usual case, is fixed.

## The panel opens the note's own chapter (owner, via core-56)

When the note sheet's arrow lands on a note filed under a chapter the
reader isn't showing (Malachi 4 beside a Hebrew-numbered Malachi 3, the
Septuagint's Psalms) or under none, the panel opens the note's chapter
(core's `page(…chapterNumber: unit.chapterNumber…)`, the page of no
chapter included), marks that it is away from the reader's chapter, and
offers a way back. The reader still moves by `readerOpens`.

- **Pages.** `CommentaryPanelChapters` (`.numbered(range)` or `.unfiled`,
  `Lamp Bible/Data/CommentaryPanelPages.swift`) is what
  `CommentaryPanelPages.load` and both databases' `commentaryPanelPages`
  read, page by page (`pageNumbers`); the `ClosedRange` overloads forward.
  `CommentaryPanelRequest` holds it in place of its first and last chapter,
  and `CommentaryPanelRequest.shown(series:reader:away:fontSize:)` gives the
  away page while the away applies, else the reader's chapters.
- **When it goes away.** The landing carries the note's `chapterNumber` and
  `readerStart`, the arrow's verse in the reader's numbering
  (`CommentaryLandings.land(_:readerStart:)`). `CommentaryLanding.take`
  waits until the reader holds `readerStart` (`CommentaryReaderPlace.holds`),
  then is `.here` where the note's book and chapter are among those the
  panel shows beside the reader (`CommentaryReaderPlace.shown`), else
  `.away`, a nil chapter included. Here, there is no bar and verse sync
  stays on. The shown list is built from core's
  `LampVersification.englishChapters(covering:of:in:)` (Hebrew Malachi 3
  shows the English 3 and 4, LXX Psalm 50 shows Psalm 51), and the panel's
  own request with it (core-97, below), changing nothing here. Waiting is
  load-bearing: decided before the reader moved, the reader's own jump
  would end it; and the list's landing waits too
  (`CommentaryLanding.rowToLand`), so an LXX reader on Psalm 51 sent to its
  Psalm 50 doesn't land on the English Psalm 51's note and lose it.
- **When it ends.** `CommentaryPanelAway.settled` from one
  `onChange(initial: true)` on the panel's body, whichever tool shows,
  keyed on the pending serial, the series and the reader's place
  (`CommentaryAwayInputs`): the way back, the reader's book or chapters
  changing (not a verse within them), the series changing, a newer landing
  here, or the panel being made anew. A landing taken away is given up as
  it is taken, the away holding its unit and serial
  (`CommentaryPanelAway.landingsGivenUp`), and an away ended gives its own
  up, so neither a panel made anew nor coming back within 15 s takes it
  again. It survives a switch to Notes or Chat and back,
  and a change of text size: the list is made anew and lands on the
  away's unit again (a list change now clears its landed serial).
- **Sync while away** is off both ways, at the list
  (`UIKitVerseListController.syncsWithReader`): the reader's verse moves
  nothing, the list reports none, and it claims and ends no scroll of the
  coordinator's. Verse ids can't be compared across numberings: a
  Hebrew-numbered Joel 4:1 sent to English Joel 3 rows would drag the list
  to its last row. `ScrollSyncCoordinator` is untouched.
- **The bar.** `CommentaryAwayBar`, the collapsed header's pill
  (`HeaderGlass`, caption, 30 pt), an overlay at the top of the commentary
  content, over its loading and empty states too; the whole capsule is the
  button: "Malachi 4 · Back to Malachi 3", "Malachi · …" for the page of no
  chapter, "… · Back to Genesis 1–3" for a plan reading
  (`CommentaryPanelAway.barTitle`). The list's top inset grows by its
  height. Beside the reader it sits under the shared header
  (`sharedHeaderHeight + windowSafeArea.top`, as the Chat panel's top is).
  The front-matter entry and "does not include" name the book shown.

Tests (each bit; the smallest undoing edit, seen failing, then restored):
`CommentaryLandingTests` —
`testALandingWaitsForItsReaderThenOpensTheNotesChapter` (Malachi 4 beside
Malachi 3 away, nil chapter away to the unfiled page, John 3 waiting at
John 1 then here, chapter 4 here in a reading of 3–5, another book away,
and home by the shown list: Hebrew Malachi 3 shown as 3 and 4 holds the
note on 4, LXX Psalm 50 shown as 51 holds 51's note and not 50's; bit:
without the arrival guard the waits came back away; judged by the
reader's own numbers, the shown-list cases failed; with the shown list
the first chapter alone, the reading's chapter 4 went away),
`testAnAwayLastsWhileItsReaderAndSeriesStay` (bit: an away kept without
`applies` outlived the reader's move, the return and another series),
`testARowOnThePageBeingLeftIsNotLandedOn` (bit: landing a waiting
landing, or deciding without the arrival guard, landed on the LXX reader's
Psalm 51 row before it moved), `testTheRequestShownIsTheAwayPageWhileItApplies`
(bit: a request ignoring the away kept the reader's chapter);
`testALandingIsForItsSeriesAndBookAndGoesStale` updated for `land(_:readerStart:)`.
`CommentaryLinkReadTests.testAUnitFiledUnderNoChapterIsOnThePanelsUnfiledPage`
(bit: the unfiled page asked as chapter 0 held no row).
`CommentaryLandingListTests.testAListApartFromItsReaderNeitherFollowsNorLeads`,
hosted (bit: without the `scrollToVerse` guard the reader's verse moved
the list to row 3; without the report gate the coordinator took 1:12).
`CommentaryAwayBarTests.testTheBarNamesThePageAndTheReadersPlace` (bit: a
nil chapter printed "Malachi 0").

Seen: the bar alone over rows, light and dark
(`CommentaryAwayBarTests.testTheBarIsDrawn`), and the panel's list on a
note's own page (an installed John volume's chapter 2 beside a reader at
John 1, landed, "John 2 · Back to John 1" over its first row), light and
dark (`CommentaryLinkReadTests.testTheNotesOwnPageIsDrawnUnderTheAwayBar`),
drawn to `/tmp/pc-away` on the test host. `ToolPanelView` itself, hosted
in a test window, loads its rows and takes the away (traced) but never
redraws after its first frame, as the notes harness found before, so its
parts are hosted as it lays them out. Not seen: the trip in a running app
(Septuagint Psalm 51's note, the reader scroll leaving the panel still,
the way back, sync resuming), and the bar beside the reader in a
horizontal split on an iPad, where its top is taken from the Chat panel's
(`sharedHeaderHeight + windowSafeArea.top`) and not checked.

### Review (Codex, against 2deb3ac)

Fixed, each with a test that bites:
- **A reader that left its chapter while Notes or Chat showed, and came
  back, found the away page again** with sync off: the away's observer
  lived in the commentary's content. It is on the panel's body now.
  `CommentaryLinkReadTests.testThePanelSettlesTheAwayWhileNotesShow` hosts
  the panel in Notes (bit: with the observer back in the commentary's
  content, the landing was never settled).
- **A panel made anew before its away page's rows arrived took the same
  landing again**, the landing still pending: a landing taken away is now
  given up as it is taken. `CommentaryLandingTests.testAnAwayGivesUpTheLandingsItTakesAndEnds`
  (bit: without it, a taken landing stayed pending).

No second round: neither is a P0 or P1, data loss or a change of a shared
shape, and the P2 needs a round trip through another tool.

Left: none from the review. From the design, as above: the bar in a
horizontal split is not seen. A reader numbered differently, reading on
with no arrow, got commentary by its own chapter number (the left entry
under items 6–7): resolved below.

## The panel reads the English chapters a reader's chapter covers (core-97)

Core's record 0097, the phone's half. Beside a reader numbered otherwise
than English, the panel, when not away, shows the English chapters the
reader's chapters cover, and its verse sync crosses between the two
numberings. Core main a09b96e's API fit as given; nothing new was asked
of core.

- **The reader's numbering.** `CommentaryReaderNumbering`
  (`Lamp Bible/Data/CommentaryLanding.swift`): the reader translation's
  `LampVersification` (`TranslationDatabase.versification(of:)`), read
  off main once per translation
  (`ToolPanelView.loadCommentaryNumbering`, a task on the panel's body,
  keyed on `readerTranslationId ?? userSettings.readerTranslation`), and
  kept (`CommentaryReaderNumbering.known`) for an installed translation
  until translations change (`TranslationDatabase.forgetCoverage`, and
  the panel's `.translationsDidChange`), so a panel made anew has it on
  its first frame. The panel maps by it in memory.
- **The chapters shown.** `CommentaryReaderNumbering.place(book:chapters:)`
  gives `CommentaryReaderPlace.shown`: each reader chapter's
  `englishChapters(covering:of:in:)`, joined in order, each once (a plan
  reading maps each of its chapters). A chapter the numbering lacks keeps
  its own number, as the panel always read it. Until the numbering is
  read, the panel neither reads rows nor settles an away (both wait on
  `currentCommentaryNumbering`), so it never reads the raw-number page
  first, and a landing on a covered chapter can't go away early.
- **The request.** `CommentaryPanelChapters.covering([CommentaryChapter])`
  beside `.numbered` and `.unfiled`: a list of (book, chapter), which may
  cross books (the Septuagint's Ezra 13 is Nehemiah 3 and 4).
  `CommentaryReaderPlace.panelChapters` gives `.numbered(reader.chapters)`
  where the chapters shown are the reader's own numbers, so an
  English-numbered reader, or one at a chapter that maps to itself, reads
  exactly as before (one book, no earlier passages); else `.covering`,
  with the request's `book` the first covered chapter's (the front matter
  and "does not include" name it). An empty list (the Septuagint's
  Psalm 151) reads nothing and shows the existing "No commentary for this
  chapter".
- **The read.** `CommentaryPanelPages.read(_:bundled:user:)`, which the
  panel's `readCommentaryRows` now calls: each book of the request in
  order, bundled volume first then the user's; covered pages read with
  `includingEarlierPassages` on every page
  (`CommentaryPanelChapters.includesEarlierPassages`); rows made once over
  the joined list (`CommentaryPanelPages.rows(_ contents:)`), a unit read
  twice drawn once by `LampExactID`, each row with its own volume's
  abbreviations and pictures. Coverage is true where the series has any of
  the books.
- **Verse sync.** `ReaderVerseMapping`, given to the list as
  `UIKitVerseList.verseMapping`, at the list
  (`UIKitVerseListController`), where both directions already pass:
  `scrollToVerse` takes the reader's verse (the coordinator's
  `currentVerse` and `readerDidScrollToVerse` stay in the reader's
  numbering) and looks for a row at any of
  `counterparts(of:in: .standard(.english))`, the closest preceding the
  first where none, by verse rather than row order. A row moves the
  reader by one rule,
  core's `LampVersification.readerVerse(forEnglish:through:in:loaded:)`
  (core 76e8e13/db20e77, for both apps; the phone's interim static of the
  same shape is gone): walk the row's English `sv…ev` in order, take every
  counterpart of each in the reader's numbering, in its order, and
  return the first the reader has laid out (`loaded`:
  `ScrollSyncCoordinator.readerHolds`, the verses its text measured, a plan
  reading's and no more); none, and nothing is reported. A row on a
  chapter's head (a verse 0 English doesn't title) stands for the
  chapter's first verse; a title the reader keeps as a row is loaded like
  a verse, and one kept only as a heading lands on its chapter's verse 1,
  as `readerOpens` did (both core's). The rows carry their end
  (`VerseItem.endVerse`, `UIKitVerseList.endVerse`).
  `verseMapping(book:chapters:)` is nil where every verse of the reader's
  chapters is its own English counterpart both ways, and the list compares
  ids as before. While away, sync stays off as before.
- **Home.** With `shown` built from the mapping, a landing on any covered
  chapter is `.here` (`CommentaryLanding.take`): no bar, sync on.

Recorded edges: a covered chapter is read whole (core-97's Joel 3 shows
all of English Joel 2); covered pages carry the passages an earlier
chapter starts and runs into them, which a reader's own chapter, read as
before, does not.

Tests (each bit; the smallest undoing edit, seen failing, then restored
from a kept copy and checked with `git diff`):
`CommentaryPanelCoveringTests` (`CommentaryPanelPagesTests.swift`; an
installed series of Ezra, Nehemiah, Psalms, Malachi and Romans volumes,
and translations written straight to the database) —
`testASeptuagintReaderSeesTheEnglishPsalmsItsPsalmCovers` (LXX Psalm 50
shows 51's notes; Psalm 9 shows 9 and 10, a note on 9:20–10:2 once;
Psalm 151 the empty page),
`testAHebrewReaderSeesBothEnglishChaptersOfMalachi3`,
`testAChapterCoveringAnotherBookReadsThatBooksVolume` (Ezra 13 reads both
pages from Nehemiah; a reading of Ezra 10–13 reads Ezra 10 and
Nehemiah 3–4), `testANoteBetweenTwoCoveredChaptersIsShown` (Russian
Romans 14 shows 14 and 16, the note filed under 15 running into 16, not
15's own), `testAnEnglishReaderReadsAsBefore` (`.numbered`, no earlier
passage, no mapping; a Hebrew reader at Genesis 1 likewise).
Bit: `place` without its shown list failed all five mapped cases and the
landing test; the rows without the dedupe drew 9:20–10:2 twice; earlier
passages off lost the Romans 15 note; one book only lost Nehemiah from the
Ezra reading; `panelChapters` always covering failed the English case
(Psalm 49's note came in); no early return for an empty list read the
Psalm 151 page as "does not include".
`CommentaryLandingTests.testALandingOnACoveredChapterIsAtHome` (Hebrew
Malachi 3, a note on English 4: here, no away, landed on; a note on 2
away; bit: without the shown list, away).
`CommentaryLinkReadTests.testThePanelSettlesTheAwayWhileNotesShow` now
reads the reader's numbering first, as an earlier panel would have (a
hosted panel never redraws after its first frame; without the kept
numbering it waited for it, and the landing was never settled: seen in the
whole-target run before `known`).
`CommentaryLandingListTests.testAListSyncsAcrossItsReadersNumbering`,
hosted (an LXX reader's 50:12 and 50:3 bring the English 51:10 and 51:1
rows; the English 51:6 row moves the reader to 50:8; bit: unmapped,
the reader's verse left the list at its first row, and the list reported
19051006).

### Review (Codex, against 61197b6, at cd2e6a3)

Fixed, each with a test that bites:
- **A numbering read before its translation arrived was kept as
  English**, and one replaced under its ID kept its old mapping: only an
  installed translation's is kept, and `forgetCoverage` forgets them all
  (`forgetAll`, a generation guarding a read in flight); the panel reads
  again on `.translationsDidChange`.
  `CommentaryPanelCoveringTests.testTheReadersNumberingIsReadAgainWhenTranslationsChange`
  (bit: caching the failed read kept it; without `forgetAll` the change
  left it kept).
- **A row whose verse opens outside the reader's chapters moved the
  reader** to the closest preceding verse it has: beside the Septuagint's
  Ezra 13, the English Nehemiah 4:10 is its Ezra 14:4.
  `ReaderVerseMapping.readerVerse(forRow:)` gives nil outside the reader's
  book and chapters.
  `CommentaryLandingTests.testARowsVerseMovesTheReaderOnlyWhereItOpensInItsChapters`
  (bit: 15014004).
- **Raw ids were used where the reader lacks an English verse**: the
  Septuagint's Genesis 35 has no 35:21, and its English note moved the
  reader to 35:20. `verseMapping` checks both directions. Same test (bit:
  no mapping for Genesis 35).
- **The closest preceding row was found by row order**, which joined
  covered chapters needn't keep (a Russian Romans 14–16 is English 14, 16,
  15): `scrollToVerse` takes the greatest preceding verse, its last row.
  `CommentaryLandingListTests.testTheClosestPrecedingRowIsFoundByVerse`,
  hosted (bit: landed on 15:1's row for the reader's 14:25).

A second round ran: the first is a P2 in ordinary use (a first sync, the
reader's translation arriving after its setting).

### Round 2 (Codex, against 61197b6, at a2debca)

Rebased onto main 633126a (the translation track) and core 9097f3e
first; no conflicts.

Round 2 found the same class as round 1's second and fourth findings:
the panel chose one destination in the reader and then checked it. So
the fix is one rule for every destination rather than three more
patches (above, under Verse sync): the first loaded counterpart of the
row's whole passage. `readerOpens` and the verse-0 rows it needed are
gone from the panel; the loaded set answers what `holds` did.

Fixed, each with a test that bites:
- **The fixtures could publish to a synced library**:
  `CommentaryPanelCoveringTests.installSeries` skips when sync is on, as
  the link tests do. (A skip; the test host has no synced library to bite
  it with.)
- **The first counterpart alone was checked**: the English Isaiah 63:19 is
  the Russian 63:19 and 64:1, and beside Isaiah 64 the scroll was dropped.
- **A plan reading's unloaded verse passed a chapter check**: a reading
  of Romans 14:1–23 in a text whose 14:24–26 is English 16:25–27 sent
  16:25's note to the unloaded 14:24, and the reader to 14:23.
- **A ranged note starting before the chapter moved nothing**: NIC's Joel
  2:18–32 beside Brenton's Joel 3 now goes to 3:1.

`CommentaryLandingTests.testARowTakesTheReaderToItsFirstCounterpartTheReaderHasLoaded`
holds every case of both rounds (Isaiah, Joel, Romans, Ezra 13, Genesis 35,
a title row, a chapter's head) and the static itself. Bit: the first
counterpart alone lost Isaiah's 64:1; the start alone lost Joel; no
loaded check sent Romans to 14:24 and Ezra to 14:4; without the head
rule Malachi 4's introduction went nowhere.
`CommentaryLandingListTests.testAListSyncsAcrossItsReadersNumbering` now
lays out the reader's Psalm 50, and a reading stopping at 50:10 is sent
nothing for the English 51:10 (bit: with every verse taken as loaded, the
list sent 19050012).

### Round 3 (Codex, against 633126a, at a0c254d)

Three P2s, each fixed with a test that bites; no round 4, as none changes
a shared shape:
- **A row was deduplicated by its start before it was resolved**: beside
  Brenton's Joel 3, a note on 2:18–27 (nothing loaded) recorded 2:18, and
  the next, on 2:18–32, was never sent to 3:1. The list now resolves each
  row once as it reaches the reading line (by row id), records only a
  verse it resolved to, and dedupes by that reader verse.
  `CommentaryLandingListTests.testTheNextRowAtAVerseIsReportedWhereTheFirstWentNowhere`,
  hosted (bit: deduping by the row's verse left the reader's verse stale).
- **A malformed `ev` walked every book number up to it, on main**: the rule
  bounds the passage to `sv`'s book (an `ev` in another book reads as `sv`
  alone; one past the book's end, as its end). Core now owns the walk and
  bounds it to a scheme's books, so the phone's 400-verse cap went with
  its interim rule.
  `testARowTakesTheReaderToItsFirstCounterpartTheReaderHasLoaded` (bit:
  unbounded, an `ev` of 30,000,000,000,000 took 3.7 s and reached 3:1 from
  2:18; with no limit, Psalm 1:1–150:6 reached 150:1).
- **A numbering read before a same-ID replacement could be kept**:
  `CommentaryReaderNumbering` carries the generation it was read in;
  `isCurrent` compares it with the kept numberings' (`forgetAll` moves it
  on). The panel drops a stale read as it lands, and never uses a stale
  copy it holds.
  `CommentaryPanelCoveringTests.testTheReadersNumberingIsReadAgainWhenTranslationsChange`
  (bit: with `isCurrent` always true, a read from before the change was
  current).


### Core's readerVerse (Codex, one round)

- P2, settled by core (0f1c899) and passed by the phone: `loaded` can't tell a title the
  reader keeps only as a heading from a title verse a plan reading left
  out, so core's verse-1 fallback takes the second for the first.
  Trigger: a plan reading from verse 1 of a psalm whose title the reader
  stores as verse 0 (Russian Orthodox 115:0), and a commentary row on that
  title. Impact: the reader moves to the reading's first verse, beside the
  title, where it used to stay. The fix is core's (telling the rule which
  titles are stored as verses); the phone calls it as given.
  Core's `readerVerse` took `holds` (the verse-0 question `readerOpens`
  asks); the phone reads each translation's title rows once with its
  numbering (`TranslationDatabase.titleVerses`, off main) and answers it
  from that set as the list scrolls.
  Codex on that: the title rows are read by `ref % 1000 = 0`, which the
  unique (translation_id, ref) key covers (TAHOT's 116 titles: 9.5 ms by
  `verse`, 0.5 ms by `ref`); a failed read isn't kept, so the next panel
  reads the titles again (untested: the read can't be made to fail in the
  test host).

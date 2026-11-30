# Commentary panel: pages and rows from core (P2 of core's RichModulesPlan step 6)

Plan for the phone's commentary panel (`Lamp Bible/View/ToolPanelView.swift`)
to take which units a chapter shows, their order, how they fold and what
stands above them from core (`LampCommentaryReader.page`,
`LampCommentaryOutline`), and to drop its own chapter query and fold.
Handed over by lamp-bible-core-56 on 2026-11-29, planned by Fable from the
three checkouts and checked against them. The code is the authority; this
file records what was decided and why.

## What "delete the phone's own query" means before core 6.2

Core decides the page: which units, in what order, how they fold, and the
titles above. The phone fetches its own stored rows by primary key for the
ids core returned, only to draw them, because core's `LampCommentaryUnit`
carries plain text until 6.2 and the phone draws annotated text (passages,
Strong's numbers, footnotes). That by-id fetch sits in one function, in the
same read as core's `page`, so 6.2 deletes it in one hunk.

Rejected: drawing core's plain text (loses every link); keeping the phone's
chapter query and converting its rows for the outline (the phone would
redo core's `hasChildren` and ancestor reads).

## Facts the plan rests on (checked)

- The phone stores a unit's id and parent as `<module>:<id>`
  (`ModuleSyncManager.copyCommentaryUnits`), so core's
  `LampCommentaryUnit.id` is `<module>:<module>:<id>`. Bodies are matched by
  `unitID`, never `id`.
- The id passed to `page` is `commentary_books.module_id` for the series and
  book (the bundled cross references' module is `crossrefs`, not `XRef`);
  name `book.seriesFull ?? series`, abbreviation `book.seriesAbbrev`.
- The bundled database's `commentary_units` has `module_id` and the
  `parent_id` index, holds TSKe and XRef only, and has no parents: nothing
  folds there and nothing stands above.
- Both databases are GRDB `DatabaseQueue`s; the bundled one isn't
  reentrant, so the new read must not call a method that opens its own read.
- The Mac reads through `LampLibrary.commentary` but still folds by itself
  and draws no ancestors; only its call's parameters are reused.
- `page` is called with `reference: nil`, `includingEarlierPassages: false`,
  once per chapter of the range, as today. With a range, earlier passages
  would list a unit twice.

## Rules

- **Rows:** one `LampCommentaryOutline`, every page `add`ed; one
  `outline.rows(of:)` over the whole range's units, the pages concatenated
  in order (core-56), so a heading ending one chapter folds into the next
  chapter's first row where it is that row's parent, as core's coming rule
  does. A title-only row joins the next row's trail only where it is that
  row's ancestor by `parent_id`; sibling headings no longer fold (owner's
  decision).
- **Titles above the page** (core-56): only above each page's first row:
  that row's `sections(above:)`, less any title already drawn (a row's own
  title, or a title in an earlier trail), then the row's own trail,
  outermost first. Never `sections(above:)` above any other row; that is the
  agent's form, for a note served alone. Interim: core 6.2b gives this as
  `Row.opening`, and `openingTitles` goes then.

## Order of work

1. **Rows, pure.** `Lamp Bible/Data/CommentaryPanelPages.swift`:
   `CommentaryPanelRow { index, unit: LampCommentaryUnit, body: CommentaryUnit,
   abbreviations, outlineTrail }`, `CommentaryPanelPages.rows(pages:bodies:
   abbreviations:)`, `openingTitles(above:in:drawn:)`. Tests from hand-made
   pages: a chain folds and siblings don't; ancestors once, above the first
   row only; a first row with no trail of its own still gets them; a range
   doesn't repeat a section already a row; a heading ending a chapter folds
   into the next chapter's first row. A unit with no stored row takes no
   row, and the chapter's next row opens it.
2. **The read.** `CommentaryPanelPages.load(in db:, book:, series:,
   chapters:)` calls `page` per chapter and fetches bodies by `unitID` in
   chunks of 500; `commentaryPanelPages(seriesFull:bookNumber:chapters:)` on
   each database, the series-to-book lookup taking `db`. Tests: a compiled
   `lateVolume` imported as a volume and as a series file (prefixed ids);
   parity with a frozen chapter `SELECT`; each bundled series.
3. **The panel.** One load task keyed on series, book and range, applied
   only if still current; rows in state; the cell draws `row.body`; the
   preview's occurrences walk the bodies in page order. Delete
   `commentaryItems`, `CommentaryUnitData` and the chapter queries left
   without callers.

## Left for 6.2

- `CommentaryPanelRow.body` and the by-id fetch go when core's unit carries
  its stored columns; the cell then draws core's parts.
- The phone's record gains nothing to migrate beyond v46.
- No link following (core 6.7, P4), and no earlier passages.

## Decided with core-56

- Titles above a page are subtracted by title for now, since
  `sections(above:)` returns strings, so an ancestor sharing a row's title
  would be dropped (not seen in NIC or ESVSB). Core 6.2b gives the rule
  itself as `LampCommentaryOutline.Row.opening`, matched by unit id, each
  ancestor named once where it first applies; the phone then takes
  `row.opening` and matches no titles.
- Ranges: one `rows(of:)` call over the whole range, and each chapter's
  first row takes the titles above it less what is drawn.
- The 97 ESVSB chapters where a later row has an off-page ancestor the
  first row lacks are covered by core's rule: until 6.2b that ancestor is
  named nowhere on the phone.

## Review findings

Codex's review of the three items found three things, all fixed:

- Stored rows were asked for by module as well as id, and an unanalyzed
  database took the module's index and scanned the series for each batch
  (865,000 instructions for a chapter of NIC against 4,800). They are now
  asked for by the primary key alone; a test pins the query plan.
- A load a chapter change had cancelled could still publish its rows, since
  the request it compared against was the one it was started with. It now
  checks for cancellation first.
- The opening line was cut to two lines, so a long one (the study Bible's
  Revelation 14) lost its nearest section, named nowhere else. It wraps in
  full.

The last two are view state, with no unit test: the cancellation check is
one guard, and the line's wrapping was seen rendered.

Codex's second round found one more to fix: a load the reader had moved on
from still held the database's queue through every chapter of its range,
its detached worker not cancelled with the view's task. The read is now a
child of that task (`@concurrent`, so still off the main actor), and stops
between chapters and batches; a test pins it. Left as they are:

- **Core's page decodes every unit's scripture links,** which the panel
  doesn't use: about 150 ms for two chapters of NIC against 6–8 ms before,
  in a debug build. Stays: core 6.2b computes them on access, and the read
  is off main and cancellable meanwhile.
- **Test imports could publish.** Trigger: running these tests on a host
  with a live sync backend. Impact: fixtures left in that library. Stays:
  the existing test-import pattern; simulators have none.
- **Unit ids differing only in Unicode normalisation share a body.** The
  class P1 accepted; core compares unit ids by bytes from 6.7b.

## Core 6.2b on the phone: the read and the openings (items 1 and 2)

Planned by Fable against phone da55333 and core e058c39. Core's unit now
carries its row's stored columns, and `LampCommentaryOutline.Row.opening`
names the sections a page or range starts inside.

- **The read is core's alone** (c37421e). `CommentaryPanelPages.load`
  makes core's statements and no others: the by-id fetch of
  `commentary_units`, `CommentaryPanelContent.bodies` and the filter on
  them are gone. Each row carries a `CommentaryDrawnUnit`, decoded in the
  read, off the main thread, from the unit's introduction, translation and
  commentary columns in that order; a column that doesn't decode is no
  part. The cell, its padding and the preview's reference list walk the
  decoded parts, so nothing decodes JSON on main as the panel draws. The
  search sheet keeps its stored row and draws it through the same value.
  Blocks are not drawn yet: a unit given blocks still draws their copy in
  its commentary column (item 4 switches to `storedParts`).
- **Openings from core** (baed1bd). A row's trail is `row.opening +
  row.titles`. Core names each section once, above the first row under
  it, and tells sections apart by unit id, so the note filed a chapter
  after its passage now opens with that passage, and a section sharing a
  row's title is still named. `openingTitles` is gone.
- The phone compiled unchanged at core e058c39; its unit suite passed
  there (681 tests) before the change.

### Measurement

NIC Romans 1–2 (339 units) in the iPhone simulator's test host, Debug, on
this Mac (ios-67b), by `CommentaryPanelTimingTests`: one cold run, then 20
warm, median and minimum. Each point ran under this Mac's build lock with
the simulator already booted, after the load average fell.

Two rounds, each A, B, C in turn; 1-minute load average before each run.

| Point | `load` median / min (ms) | `rows` median / min (ms) | Load |
|---|---|---|---|
| A: phone da55333, core 1820e7a | 48.9 / 46.9, 59.3 / 54.0 | 2.1 / 1.9, 2.4 / 2.2 | 5.45, 4.01 |
| B: core e058c39, phone unchanged | 42.7 / 37.2, 35.6 / 30.9 | 4.2 / 3.5, 3.4 / 3.0 | 4.20, 4.38 |
| C: after item 1 | 29.2 / 28.1, 27.7 / 25.7 | 9.4 / 8.8, 8.9 / 8.3 | 4.45, 4.40 |

Off the main thread, `load` and `rows` together (medians) go from 51–62
ms at A to 39–47 at B and 37–38 at C, and C's `rows` includes decoding
every row's columns, which at A and B the cell did on the main thread as
each row drew. Earlier runs that booted the
simulator themselves read about twice as slow (A 106 ms, B 63 ms median)
and are set aside.

`load` is core's pages (and at A and B the stored rows by id); `rows` is
folding and, at C, decoding each row's columns, work the cell did on the
main thread before. The import names the copy by a fresh id: the file
names its module inside, and the importer takes a file only under that id,
so the test rewrites the copy's ids before importing it.

### Review findings

Codex's review (gpt-6.2-sol, xhigh, against da55333) found one thing,
fixed:

- **[P3] A superseded load still decoded every row** after its pages were
  read, the rows pass now being where columns are decoded. The pass checks
  for cancellation before each row and throws; the panel gives no rows for
  a cancelled load (9a27d7f). A test pins it.

No second round: the one finding was a P3 with no change to a shared
shape.

## Core 6.2b on the phone: blocks in the panel (items 3 and 4)

- **Book views in a commentary.** `BookTextStyler` and `BookSectionDocument`
  take a containing kind (`"commentary"` here), so a bare passage target is
  a commentary note and a bare section names nowhere. A document can be
  built from decoded blocks, with the footnote numbers given explicitly: a
  book section's come from its whole book's notes, so no default could
  stand in. `BookTextStyle.tool` keeps the panel's sizes down to 12.
- **What a row draws.** Core's `storedParts`: blocks, where they draw
  anything, stand where their copy is stored; the other columns draw as
  stored. The blocks' document is built in the read, at the panel's size
  (the request carries the size only, so a typeface or spacing change
  reads nothing again), with markers numbered by core's
  `LampCommentaryUnit.footnoteNumbers` (5216ea7). Pictures draw as not
  there until core 7.1's folders land. The phone's text columns keep their
  `[<id>]` markers.
- **Labels.** Core's `LampCommentaryUnit.verseLabel` (07a4201, 3711bc7)
  for the panel and the search sheet: every untitled unit is labelled by
  its verses, sections and pericopes included, and a range into the next
  chapter names both chapters. The phone's own two copies are gone.
- **Links in blocks.** A marker opens its note, a passage its preview (in
  the translation its link names, if any), a Strong's number the lexicon,
  a web link the system. The passages the blocks cite are gathered in the
  read, in drawn order, for the previews' Previous and Next.
- Seen in the simulator: ESVSB Genesis 1, light and dark, labels, bold
  lead words, italics and scripture links drawn by the book views.

### Review findings

Codex (gpt-6.2-sol, xhigh, against da55333) over items 1–4:

- **[P2] Block citations missing from the previews' Previous and Next.**
  Real: every ESVSB note is blocks, so a tapped citation opened a preview
  of one. Fixed: each block's scripture runs are gathered in the read and
  appended in order. Left: a tap in blocks names no place in them, so a
  passage cited twice in a chapter opens at its first citation, with the
  rest still to step through.
- **[P2] A block link's translation dropped.** Fixed: the preview opens in
  the translation the link names, on its own, as the book reader's does.
- **[P3] A typeface or spacing change reread the chapter.** Fixed: the
  request carries the font size, the only part a read uses.
- **[P3] A link with both a web address and a book target does nothing.**
  Left. Trigger: a commentary block link carrying both. Impact: a link that
  looks tappable opens nothing; no 2.3 commentary today writes one.
  Stays because the right fix is the panel opening book places, which
  comes with links (core 6.7, the phone's P4), not keeping the address.

Second round (against da55333, after those fixes):

- **[P2] A link to a verse missing from Previous and Next.** Real, rare
  (ESVSB has none). Fixed: citations are read from the links drawn, a
  scripture annotation's and a verse link alike, so the previews step
  through what a tap opens.
- **[P2] A top-level picture's caption loses its links** while the picture
  is missing. Left. Trigger: an image or audio block outside a figure with
  an annotated caption. Impact: its links and markers draw as plain text.
  No commentary today has one (ESVSB's units' pictures are all in figures,
  whose captions keep theirs; its front matter's 10 top-level pictures have
  no captions), and it is P1's rule for the book reader
  too; it goes with drawing commentary pictures, after core 7.1.
- **[P2] Leaving a preview opened in a named translation** jumps to the
  same verse number in the reader's, which can be another passage where
  numbering differs. Left. Trigger: a block link naming a translation
  numbered differently. Impact: the reader opens at the wrong verse. The
  book reader does the same; core's `LampVersification.readerOpens`
  (d501347) is the fix, in links (the phone's P4).

No third round: the one fix resolves a rare P2 with a test that bites.

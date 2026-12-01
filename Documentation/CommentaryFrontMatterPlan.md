# Commentary front matter on the phone (P3 of core's RichModulesPlan step 6)

Plan for the phone to read and draw a 2.3 commentary's front matter: the
sections a volume files under its book ("Introduction to Genesis", its
Author, Date, Outline…), read by core's
`LampCommentaryReader.frontMatterSections` and `frontMatterSection`
(`lamp-bible-core/Sources/LampCore/LampCommentaryReader+FrontMatter.swift`)
and drawn with the book reader's views. Planned by Fable against iOS
eb47625, core 3711bc7, Mac b735ef58 and ESVSB; built against core fd680c0.
The code is the authority; this file records what was decided and why.

## Decisions

- Every section is filed under a book in core; there is no series-wide
  front matter. The 2.2 `commentary_series`/`front_matter_json` columns are
  left alone.
- A section is opened by its module, its book and the id its author gave it
  (`CommentaryFrontMatterPlace`), never by its stored row id: a series
  install names a row `<series>:<series>:<book>:front:<id>`, a volume
  `<module>:<book>:front:<id>`. Ids are compared by their bytes
  (`LampExactID`), as core and SQLite compare them.
- The entry (item 3) opens the volume's only top-level section, whose list
  below is the contents; a volume with several top-level sections opens a
  plain list of them all.
- A page lists every section below it, indented, always; the book reader
  lists children only for an empty section, which would hide the children
  of ESVSB's six parents that have text.
- Pictures: `mediaByID` is `[:]` until commentary pictures are kept (after
  core 7.1), then filled in this same read from
  `LampCommentaryReader.media(in:module:bookNumber:)`. It must arrive with
  the page: `BookContentBlockView.==` compares its document, not its media.

## Item 1: the read (done)

`Lamp Bible/Data/CommentaryFrontMatterPages.swift`:

- `CommentaryFrontMatterPlace` (module, book, author's section id or nil for
  the top, an optional `LampBlockAnchor`), `==` and hash by bytes.
- `CommentaryFrontMatterContents`: a book's module, number, series and
  volume names, `place(of:)` and `trail(above:)` (titles), over core's
  outline `LampCommentaryFrontMatterContents` (0108), which gives
  `entryTitle`, `entrySectionID`, `section`, `ancestors(of:)`, `below(_:)`
  and `neighbours(of:)`, all by bytes: a section under one not listed is a
  top, two rows of one id aren't a loop, and each row sits under its own
  parent.
- `CommentaryFrontMatterPage`: the contents, the section, its blocks as a
  `BookSectionDocument` of kind `commentary` (a bare passage target is a
  note; a bare section names nowhere), the passages it cites in drawn
  order, and `mediaByID` (`[:]`).
- `CommentaryFrontMatterLoad`: `.page`, `.top(contents)` for several
  top-level sections, `.missing(contents?)` (nil: the module is in neither
  database).
- `CommentaryFrontMatterPages.contents`, `.page`, `.load` (inside a
  caller's read, `Task.checkCancellation()` between steps) and `read`, the
  `@concurrent nonisolated` read off main, bundled first, nil only when
  cancelled, modelled on the panel's `readCommentaryRows`.
- On both `ModuleDatabase` and `BundledModuleDatabase`, each one read and
  opening none inside: `static commentaryBook(moduleID:bookNumber:in:)`
  (module `COLLATE BINARY`; the P4 links work adds the same static, to be
  merged), `commentaryFrontMatter(_:fontSize:)`, and
  `commentaryFrontMatterContents(seriesFull:bookNumber:)` for item 3.

Tests: `Lamp BibleTests/CommentaryFrontMatterPagesTests.swift`.

### ESVSB timings

Measured once by a throwaway test on this Mac (iPhone 17 Pro simulator, iOS
27.2, Debug), the decompressed ESVSB series file opened read-only, under the
build lock with the 1-minute load at 5.8. `CommentaryFrontMatterPages.load`
whole; cold is a fresh connection's first read, warm the median of seven
after it; the parts are medians of five.

| Page | Cold | Warm | Contents | Section | Document + citations |
|---|---|---|---|---|---|
| Revelation's top (`sectionID: nil`, 22 sections) | 1.6 ms | 0.5 ms | 0.2 ms | 0.1 ms | 0.01 ms |
| Chronicles Key Themes (78 KB, 10 blocks) | 30.9 ms | 32.0 ms | 0.3 ms | 7.1 ms | 23.0 ms |

Styling the large section's text is most of it, all off the main thread;
the book reader styles a section the same way. minitail gave the same shape
(0.7/0.5 ms and 33.9/33.7 ms).

## Item 2: the pages (done)

`Lamp Bible/View/CommentaryFrontMatterView.swift`:

- `CommentaryFrontMatterPageView(place:text:onOpen:onPreview:onStrongs:)`, a
  destination with no stack or sheet of its own: loads by `.task(id:)` on
  its request, awaiting `CommentaryFrontMatterPages.read` as a child, and
  publishes only if the request is still the page's; skips the read when
  it comes back on screen holding that request. It lands on
  `place.anchor` once a load. Previous and Next step in place, as the book
  reader's footer does; a section in the list or the trail is handed to
  `onOpen`, which pushes it.
- `CommentaryFrontMatterPageBody`: the trail (each title a link to its
  section), the title, the blocks through `BookContentBlockView` at
  `BookTextStyle.tool` in a `LazyVStack` with `.id(index)`, every section
  below indented by how far below it is (`CommentaryFrontMatterList`), and
  Previous/Next cards.
- A passage opens the verse preview at its citation with the page's other
  citations to step through, as the panel opens a unit's; one naming its
  translation opens alone. A Strong's number opens the lexicon. Another
  section or a book opens nothing until item 4 (now: through the link
  sheet).
- `CommentaryFrontMatterSheet(root:translationID:onNavigateToVerse:)`, the
  interim host, deleted by item 4 for P4's link sheet: a `NavigationStack` over a path of places,
  Close, and the verse preview and lexicon sheets as the panel presents
  them.
- `BookContentBlockView` is no longer private, and the book reader's landing
  scroll is lifted into `landOnBlock(_:child:with:landed:)`
  (`BookModuleView.swift`), which the reader and the page both call.

Seen rendered from ESVSB (`ImageRenderer`, the body unscrolled, at the
smallest and largest tool sizes, light and dark): Genesis (empty root,
eleven sections listed), Acts (lead paragraph, then the sections), Revelation
(the depth-2 schools and millennial views indented under their parents),
Chronicles Key Themes (its comparison table) and Numbers Outline ("Image
unavailable"). One block of Key Themes at size 24 is over 20,000 points
tall, past what `ImageRenderer` draws; it was seen at size 12.

## Review findings left unfixed

Codex's review of items 1–2 (`gpt-6.2-sol`, against eb47625):

- **A passage link the preview's step list leaves out.** Trigger: a block
  holding a link such as `lampbible://reader?reference=43002011`. A tap
  goes through `CommentaryBlockLink` (`LampbibleURL.parse`), which opens it
  as a passage; `CommentaryBlockCitation.citations` reads links with
  `LampApplicationLink` and doesn't list it. Impact: that tap opens a
  preview of its passage alone, and stepping through the page's other
  passages skips it. Stays: both are shared code in
  `CommentaryRenderer.swift`, which the P4 links work is changing now, and
  the commentary panel has the same gap today; the two parsers should be
  made one there. ESVSB's front matter writes its passages as scripture
  annotations, which both read.

Fixed from the same review: the bundle's "no such section" no longer hides
the front matter of a module installed under a bundled module's id
(`CommentaryFrontMatterPages.preferring`), and a list indents a section
nested deep no further than four steps (`CommentaryFrontMatterList.Entry.indent`).

## Item 3: the entry in the panel (done)

`Lamp Bible/View/ToolPanelView.swift`:

- One `@State` (`CommentaryFrontMatterEntry`: the request it answers and the
  volume's contents, nil where the series lacks the book), one
  `.task(id:)` keyed by series and book beside the rows' task, read by
  `@concurrent nonisolated private static readCommentaryFrontMatterEntry`
  (bundled first, then the user's, as `readCommentaryRows`; nil only when
  cancelled), published only if the panel still asks for that request, and
  skipped when the request is the one held: a chapter change in the same
  book reads nothing. Shown only for the request it was read for.
- The sheet is P4's link sheet (`commentaryLinkPage`), opened at
  `.frontMatter(place)`: the volume's only top-level section, or from the
  top (`sectionID: nil`, the list) where there are several
  (`CommentaryFrontMatterEntry.place`).
- `CommentaryUnitCell` takes `frontMatterTitle`/`onFrontMatterTap`, given
  only where `row.index == 0`: one line (`CommentaryFrontMatterEntryButton`)
  above the first cell's trail. The same button sits under "No commentary
  for this chapter". The list's items are unchanged, so its indices are too
  (P4 item 6).

Test: `CommentaryFrontMatterPagesTests.testTheEntryReadsASeriesVolumeByItsName`
(as a volume and in a series: its module, sections, title and what a tap
opens; a book the series lacks gives nil; a 2.2 volume gives contents with
no sections and no entry).

## Item 4: links (done)

- `CommentaryLinkRead`'s `.frontMatter(row, block:)` arm gives
  `.frontMatter(CommentaryFrontMatterPlace)` from `block?.row ?? row` (the
  section's author id) and `block?.anchor`; a front-matter link that core
  resolves to nothing in an installed volume gives
  `.missingSection(in: series)`, P1's "Section Not Found" alert
  (`CommentaryLinkOpening.alert`). A module in neither database opens
  nothing. The opener asks the user's database when the bundle's volume
  says missing (`CommentaryLinkOpener.preferring`), as
  `CommentaryFrontMatterPages.preferring` does.
- `CommentaryLinkPage.frontMatter(place)` is a destination of the link
  sheet; `CommentaryFrontMatterPageView` hands its commentary and book
  places to the sheet (`onCommentaryPlace`, `onBookPlace`), so a section
  linked from a note, or a note from a section, pushes over the page that
  linked, and Back returns to it.
- `BookTextStyler.placeURL(for:)` gives a front-matter target core's
  address, in a book and in a commentary.
- `CommentaryFrontMatterSheet`, the interim host, is deleted.

Tests: `CommentaryLinkReadTests.testFrontMatterOpensItsSectionOrIsMissing`
(was "opens nothing"), `testTheBundleGivesWayWhereItHasNoSuchSection`;
`BookPlaceLinkTests.testAFrontMatterTargetOpensByItsAddress` (was "has no
link").

## Item 5

The docs and stale comments (see the P3 plan). The comments items 3 and 4
touched no longer say front matter opens nothing.

### Review (Codex, items 3–4, against 2d0c6de)

Fixed: the entry now takes an installed volume's front matter where the
bundle's volume of the same series has none (`CommentaryFrontMatterEntry.preferring`),
and the tests' imports are skipped when sync is on.

Left:
- **The entry isn't read again when the volume changes under it.** Trigger:
  library sync replacing the open series' volume with one that has front
  matter (or none) while the panel stays on the same book. Impact: the entry
  stays as read until the series or book changes or the panel is rebuilt.
  Stays: keyed by series and book by design, so a chapter change reads
  nothing; the rows read again on a chapter change, and a module
  notification could drop the held entry if this shows up.
- **A front-matter link into a module installed without that book's volume
  opens nothing** rather than the missing-section alert: no volume of the
  module for the book is the same answer as no module.

## Search

The phone's search asks core for front matter with the units
(`includesCommentaryFrontMatter`), as the Mac does. A section's hit carries
`frontMatterPlace`, read from core's `.commentaryFrontMatter` place, keeps
core's id (it names no unit), shows its book under the title, and opens in
the link sheet at its place.

Review (Codex, two rounds against 23cff53). Fixed: a test still named the
removed `topSections`; the link sheet's passages now open in the reader a
result opens (`resultsReader`); the row names the book by core's
`LampBibleReferenceFormatter`, which needs no bundled database.

Left:
- **Front matter ranks after a commentary's units on a tie.** Core's
  `gather` appends a module's front-matter hits after its units, and the
  merge breaks equal scores by position, so a common word (ESV Study Bible,
  "covenant") puts the first section hundreds of results down. Core's merge,
  shared with the Mac: passed to core.
- **A hit opens the bundle's copy where both databases hold the section.**
  The result doesn't carry its database, and the read prefers the bundle.
  Unreachable today: the bundled database has no `commentary_front_matter`
  table.

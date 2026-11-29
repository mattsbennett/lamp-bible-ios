# Book reader: rich blocks (P1 of core's RichModulesPlan step 6)

Plan for the phone's book reader (`Lamp Bible/View/BookModuleView.swift`) to
draw what core's 2.3 block model holds: figures by their parts, table row
spans, small capitals, link and scripture targets, and a section's anchor.
Handed over by lamp-bible-core-56 on 2026-11-28. Planned by Fable from the
code in all three checkouts, then checked against it. This is a plan: the
code is the authority, and this file records what was decided and why.

## Facts the plan rests on (checked)

- The phone opens no place links today. Its only `LampApplicationLink` use is
  `LampbibleURL.parse` (`DevotionalBlockRenderer.swift`), which returns nil
  for `.book` and `.commentaryFrontMatter` and opens `.commentaryPassage` as
  its verse.
- Nothing finds a note from a `.commentaryPassage`, in core or on the phone.
  The phone's `CommentaryUnit` reads no `declared_id`. core-56: the rule is
  core step 6.7, `LampCommentaryReader.resolve`, kept as one copy; the phone
  writes none. Until P4 wires it, a `bookScriptureTarget` opens its passage.
- The Mac draws none of this yet, so there are no Mac decisions to reuse.
- `LampBookSectionIndex` reads a figure's `content` only. The phone styles a
  figure's parts itself, off the main thread. core-56 will add an index
  reading that takes a figure by its parts, and fix core's stale comments,
  after P1 and the Mac's M1 land.
- A top-level table's legend is drawn but not yet searched; core puts it in
  search text after P1 and M1 land, and has converted books rebuilt.

## Order of work

1. **Row-span tables.** A custom `Layout` (`BookTableGrid`) over the pure
   `BookTableFrames`: column widths as today, each cell measured at its own
   width, rows sized in two passes (single-row cells first, then spanning
   cells smallest span first, each sharing its shortfall equally among its
   rows), covered slots not drawn, gaps drawn empty.
2. **Small capitals.** `BookTextStyler` in its own file; `bookSmallCaps` runs
   get `uppercaseSmallCaps()` of the view's own font at draw, through one
   shared inline-text view.
3. **Figures by their parts**, in `LampBookDrawnText.lines(of:figures:
   .asParts)` order (title, subtitle, caption, each child, notes, legend),
   never the figure's `content`; legends as a key.
4. **Places in a book.** `bookLinkTarget` opens through
   `LampApplicationLink(target:containingKind: "book", containingModuleID:)`;
   the reader handles `.book`, and a section's anchor scrolls to the block
   with that `id`, else to the top. Styler and `open` change in one commit.
5. **A citation's note** (`bookScriptureTarget`): P4, on core's resolver.

## Decisions taken (recommended options)

- A figure is unboxed: a wide child table runs into the margin by design.
- A figure's image child draws its own caption only, not the media entry's,
  which would repeat the figure's caption.
- A legend's key gives each entry a colour by its order in the legend, a
  swatch and its title. Its label is left out: labels are keys the data
  matches by ("good-king"), not words for a reader, and the cells never show
  them. A tinted cell tells VoiceOver its entry's title.
- A figure's title is a level-three heading's size, so it is no smaller
  than the headings it holds.

## Review findings left as they are

From Codex's review of the figures item, each a decision, not an oversight:

- **Citations in a figure's parts aren't indexed.** `LampBookSectionIndex`
  reads a figure's `content`. Trigger: a figure stored without core's
  projection (compiled before 8e69210) whose parts cite a passage or a
  footnote. Impact: that passage opens alone in the preview rather than
  among the section's citations, and the footnote is missing from the
  section's list. Stays: core-56 adds an index reading by parts after P1.
- **A top-level table's legend isn't searched.** Trigger: searching for a
  phrase found only in such a legend. Stays: core puts legends into search
  text after P1 and the Mac's M1, and has books rebuilt.
- **The key's colours repeat from the seventh entry.** Trigger: a figure
  and its child tables with seven or more titled entries. Impact: two
  entries share a tint. Stays: no book seen has more than a handful.
- **A long sparse table builds its grid to collect its text.** Trigger: a
  table with a legend and many empty slots. Impact: some extra work while a
  section is prepared, off the main thread. Stays: tables are small, and
  the walk shares the drawing's own code, so the two can't drift apart.

From Codex's review of the place links:

- **Book, section and block IDs compare as Swift strings.** Trigger: two
  IDs that differ only in Unicode normalisation. Impact: one taken for the
  other. Stays: the same class the translation caches already accept;
  module IDs are ASCII in every book seen.

(Codex's second round on the figures also asked that a label given two titles show both,
and that a figure holding only a marker still draw it. Both are fixed.)

From core-56's Codex review of the whole of P1, three findings, all fixed:
a table's columns now keep every minimum before the rest is shared (and
when the minimums don't fit, each gives up the same part of what it has
above the narrowest); a link to a figure's child scrolls on to that child,
the reader's place still kept by the figure; and picking a section from
Contents or the footer outruns another book's lookup still pending. The
last has no unit test: it is view state, a counter `select` and
`openPlace` both advance. Trigger for it to matter: a section picked in
the moment between tapping a link to another book and that book's
sections being read, a lookup of a few milliseconds.

Codex's review of those fixes found two more, both fixed: three columns
whose minimums each passed an equal split still asked for more than the
reader had, and now shrink toward an equal split; and a picture still
loading held a fixed 200 pt, so a link that landed on a figure's later
part could be pushed off screen when it arrived. A picture whose size the
book records now holds its own shape while it loads. Left: one whose size
isn't recorded still holds 200 pt. Trigger: a link to a figure's part
below such a picture, fetched from the web, much taller or shorter than
200 pt. Impact: the part lands off screen by the difference. Stays: the
fix is the book recording its pictures' sizes, which core's compiler can
do; the reader has nothing to measure until the picture arrives.

## Known gaps left for later

- Following a link inside a book overwrites the saved reading position, and
  there is no way back.
- An image's caption is drawn as plain text, so its links and markers aren't.
- Links into a book from outside the reader (a commentary note, a writing)
  still open nothing; `.book` is handled in the reader only.

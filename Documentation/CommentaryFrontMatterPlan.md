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
- `CommentaryFrontMatterContents`: a book's sections without blocks in
  core's order, with `entryTitle`, `top`, `ancestors(of:)`,
  `trail(above:)`, `below(_:)`, `neighbours(of:)` and `place(of:)`, all by
  bytes; a parent chain that loops ends.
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

TBD

## Item 2: the pages (next)

`Lamp Bible/View/CommentaryFrontMatterView.swift`: a destination page view,
and an interim sheet that item 4 deletes.

## Items 3–5

After the P4 links work lands: the panel's entry, links into front matter,
and the docs and stale comments (see the P3 plan).

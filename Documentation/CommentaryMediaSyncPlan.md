# Commentary pictures in sync (core RichModulesPlan 7.3, the phone's half)

The phone's half of syncing a commentary's pictures, landing the same day as
core 7.1 (`LampSyncFileKind.commentaryMedia`) and the Mac's 7.2. Planned by
Fable against core's 7.1 branch (32c3745), checked against the code. The
code is the authority; this file records what was decided and why.

## Contract

- Server: `CommentaryMedia/<module>/<filename>`. Media class: never listed,
  uploaded only where absent, never deleted as a file; a removed
  commentary's pictures stay on the server.
- Phone home: `CommentaryMediaCache/<module>/`, a sibling of
  `ModuleMediaCache`. First `ModuleMediaCache/<module>/`, then
  `ModuleMediaCache/Commentaries/<module>/` (7.1's second review: the cache
  is keyed by module id across kinds and sync leaves a removed module's
  cache behind, so a book's leftovers would have been published as a
  same-id commentary's), then out of the per-module namespace altogether
  (third review: an old book whose id is `Commentaries` has files there).
  Book media stays at `ModuleMediaCache/<module>/`. Core builds both
  (`cacheFolders(…kind:…)`), so neither a book nor any other module named
  `Commentaries` needs a case on the phone.
- Fetched at install, as a book's are.

## Facts (checked)

- Key everything by `modules.id`, never `series_id`: a single volume has no
  series id; for a series file they are equal.
- `commentary_books.media_json` is stored already (v46), and core 6.4
  (9d6c8e1) reads it: `LampCommentaryReader.media(in:module:bookNumber:)`,
  scoped by `module_id`. No migration, and no SQL of the phone's own.
- Nothing on the phone lists or cleans `ModuleMediaCache` by module id;
  `deleteAllMedia(for:)` has no caller in the app.
- `bookFolders(for:)` builds `cache/<id>` from any id, including server-named
  ones, so it moves onto core's builder (`cacheFolders(kind: .book)`), which
  gives no folders for an id with no folder name or a same-kind clash.
- Core's API (round 3; exact names with the final sha):
  `cacheFolders(…kind:…)` (`.commentary` gives `CommentaryMediaCache/<m>`
  as read, install and kind-only; `.book` gives `ModuleMediaCache/<m>`);
  `outgoing`, `installURL(forCommentaryRemotePath:…)` and
  `referencedMedia` take `commentaries:` (the installed ids), `remotePaths:`
  and a folder-building closure, which core passes the full id list for the
  case-clash check; exact signatures come with 7.1's final sha.
- At `LibrarySyncPass.swift` :416 `isPlanned` and :518 `confirmsByReading`
  break on the new case; :549 module path, :1052 install (its inner switch
  announces `.book`), :1139 delete and :1369 `localURL(forMedia:)` default.

## Order of work

1. **Build against 7.1, unplanned.** `.commentaryMedia` in `isPlanned`'s
   false arm and `confirmsByReading`'s true arm. Planned before item 4, the
   pass would record pictures taken with nothing written. Test: one
   published elsewhere isn't brought down, gets no record, stays a member.
2. **Folders** (`ModuleMediaStorage`): `commentaryFolders(for:among:)` and
   `commentaryMediaURL(filename:moduleId:among:)` over core's builder (no DB
   read inside); `bookFolders` on core's builder.
   Tests: found under `CommentaryMediaCache/<id>/`, not
   `ModuleMediaCache/<id>/`; nested or web names nil; existing book tests
   unchanged.
3. **Fetch at install** (`ModuleSyncManager`): `commentaryMediaItems` (one
   read: core's `LampCommentaryReader.media(in:module:)` and the commentary
   ids) into 7.1's `referencedMedia(ofCommentary:media:…)` overload;
   `downloadCommentaryMedia(moduleId:from:)` mirroring
   `downloadBookMedia`; hooked after a commentary install. Tests: two
   volumes naming one file fetch it once; one published elsewhere with its
   picture on the server but not in the manifest arrives; a failing storage
   fails the download and keeps nothing.
4. **The pass**: gather through core's `outgoing(commentaries:…)` (no new
   read); module path `Commentaries/<id>.lamp`; install and `localURL`
   through core; kept-off widened to "core gives this module no folder
   here"; delete keeps the file; a commentary installed in the pass joins
   the list; `isPlanned` true for `.commentaryMedia`, and `gather()` puts in
   `Gathered.withheld` every `CommentaryMedia/<m>/…` member whose `<m>` is
   not installed here as a commentary when the pass gathers (core-56: 7.1
   adds no per-path planning hook, and `plannedKinds` takes a kind). A
   withheld path is neither fetched, published nor recorded, and stays a
   member, so a removed or manifest-only commentary never costs the phone
   its pictures. Tests: a removed book's leftover beside a
   same-id commentary never reaches `CommentaryMedia/`; a second pass brings
   nothing; removing
   the commentary leaves the server file and its membership; a member of a
   commentary not held here is not planned.

## Decisions

- A picture the server lacks at install is "not there yet"
  (`fileNotFound`), not a failed install; other errors still throw. The pass
  fetches any manifest member later. (Strict mirroring re-imported the whole
  commentary every pass.)
- First sync fetches a commentary's pictures twice (planned as members,
  then by the install), as books do: accepted, and recorded by core.
- A commentary the phone doesn't hold has none of its pictures planned, so
  a removed commentary's pictures don't come down to phones. Withheld by
  path, a leftover in an uninstalled commentary's kind-only folder isn't
  published either.
- `cacheFolders(kind: .commentary)` is kind-only, so a contested id needs no
  refusal on the phone.
- Hashing in `gather()` follows the book pattern; measure with ESVSB.
- Each row in the panel keeps its own verse label ("v. 3"); the Mac
  heads a run where the start verse changes. Same text, each app's style
  (core-56).
- `<module>` is one plain ASCII name, enforced by core's `kind(of:)` (from
  the Mac's 7.2 work). A commentary with another id syncs no pictures: core
  gives it no folders, and the install-time fetch skips it with that reason
  rather than throwing.
- Core's `settleExistingMedia` adds identical bytes already on the server to
  `written`, books included; nothing on the phone.
- Core downloads and installs in path order, so `Commentaries/<m>.lamp`
  installs before `CommentaryMedia/<m>/…`. The install fetches only what
  isn't on disk, but a planned member download doesn't check. Since a member
  is planned only when its commentary was installed at gather time, a first
  install takes its pictures once, by name. A reinstall in a pass, with
  pictures missing on disk, can fetch them twice: accepted.

## As built (items 2–4, against core 49b302b)

Every name and line the plan cites held at 49b302b; the pass's lines sat
one to seven lower after item 1. What the code settled beyond the plan:

- `bookFolders` is `cacheFolders(kind: .book, otherModulesOfKind: [])`:
  no folder for an ID that is no folder name, and books whose IDs differ
  only in case keep the folder they shared, as before (a case-clash rule
  for books is the book-leftovers follow-up's).
- The install-time fetch builds `CommentaryIDs` from the commentaries in
  the database and, in a pass, the library's paths (`libraryPaths`), so a
  case twin the library names gives it no folder, as in the pass.
- A commentary's picture whose name differs only in case from one already
  in its folder isn't taken (`mediaNameTaken`): on the phone's volume it is
  the same file, and core's collision check sees only one pass's
  downloads. A book's picture has the same gap; that is the book follow-up's.
- A commentary whose ID isn't one plain name: the install asks core
  (`LampBookMediaFiles.unsynced(commentaryID:)`, 7.1 at 63e3ddd), logs
  core's reason, fetches nothing and doesn't throw. Core's
  `referencedMedia` already gives such an ID nothing.
- Withholding is wider than members: every manifest entry, and every
  file core gathers, under a commentary not held here. Core gathers from a
  server-named commentary's folder, so without the second half, what a
  removed commentary left here that the library lacks would go up.
- "Core gives this module no folder" means a case clash between commentary
  IDs (an ASCII ID is always a folder name). Such a picture is installed
  as nothing, as a book's kept off is, and its member is held without a
  file afterwards, so it isn't fetched again. A folder present only under
  another spelling (`isNamedAsItself`) still fails as `mediaNotKept`, and
  says so every pass.
- Not done: measuring `gather()`'s hashing with ESVSB.

## Review

Codex (gpt-6.2-sol, xhigh) against da55333, one round. Fixed: a picture
differing only in case replacing one held here (on the simulator the
removal before the copy left the old file and the copy failed with a raw
error, so the overwrite didn't reproduce there; the phone now refuses it by
name whatever the volume does), and the install-time fetch ignoring the
library's commentary IDs. Neither fix met the bar for a second round.
Left as it is:

- **The pass after a first install reads each picture once more.**
  Trigger: a pass installs a commentary whose pictures are already members.
  The pass withholds them (the commentary wasn't held when it gathered),
  and the install fetches them by name without recording a revision. The
  next pass finds each file here unrecorded, offers it `ifAbsent`, is
  refused, and reads the server's copy to settle it (core's
  `settleExistingMedia`), which records it. Impact: one extra download of
  each picture, once per commentary installed; nothing is lost or
  published wrongly, and later passes are quiet. Why it stays: the plan
  accepted fetching twice on first sync, as books do. Recording the
  install's reads needs a fetch that returns revisions, and records written
  outside core's pass. That is a change to the shared install path, for
  books and commentaries together, not this item.

## Out of scope

Drawing commentary pictures (6.2); book leftovers (`outgoing(books:)`, a
core follow-up); pictures beside a local `.lamp`; the notes-import writers.

### Second round (against da55333)

- **[P2] A download replaced a folder where the picture goes,** removing
  it and everything in it (a folder the reader made in Files). Fixed for
  every kind of picture: a folder in the way is never removed; the picture
  isn't taken and the pass says why (`mediaPlaceIsAFolder`). The test saw
  the folder's file deleted without the fix.
- **[P2] An install-time fetch by a name the library spells otherwise**
  can take the other file's bytes on a case-insensitive store. Left.
  Trigger: a commentary naming `plate.jpg` where the manifest names only
  `Plate.jpg`. Impact: the wrong bytes under the right name, then the next
  pass refuses the manifest's spelling. Rare, and the same class as the
  first round's case twin; the store compares names, not the phone.
- **[P2] A picture missing at install isn't fetched until the next pass**
  that something else starts. Left: the plan's decision ("not there yet";
  any manifest member is fetched later), and the cost is a picture shown
  late, not lost.
- **[P3] A case twin is downloaded before being refused,** each pass until
  one completes. Left: rare, and costs one download per pass, nothing kept.

No third round: the one fix guards a rare loss, with a test that bites,
and changes no shape.

### On core 7.1's final (f30292e)

- The case-alias fetch by name left above is closed by core:
  `referencedMedia` skips a name the server holds only under another
  spelling.
- Core's `downloadMissing` now reports a folder at a picture's place as
  `DownloadError.placeIsAFolder` without fetching or touching it. The phone
  takes that, for every kind of module, as it takes a picture not on the
  server yet: the picture isn't kept, the rest arrive and the install
  stands. The pass's own `mediaPlaceIsAFolder` stays: it guards the pass's
  copy of a download, which core's fetch by name doesn't make.

## Drawing them (6.2 on the phone)

The panel's units, the front-matter pages and their figures draw a
commentary's pictures from `CommentaryMediaCache/<module>/`, never from
`ModuleMediaCache/<module>`.

- **Read with the page.** `CommentaryMedia.read(in:module:bookNumber:)`
  runs inside the read that makes the rows or the page: core's
  `LampCommentaryReader.media(in:module:bookNumber:)` once a chapter range
  (`CommentaryPanelPages.load`) and once a front-matter page, then, only
  where the list names any, the commentary ids the folder is told apart
  from (`SELECT id FROM modules WHERE type = 'commentary'`, the install-time
  fetch's statement). Core's entries become `MediaReference`s there, off
  main; one of a kind the views don't draw is left out, as a book's would
  fail to decode. `BookContentBlockView.==` ignores `mediaByID`, so this
  must arrive with the document.
- **Found by kind.** `ModuleMediaView` resolves through the
  `moduleMediaLookup` environment value: `.book` (the default, unchanged)
  or `.commentary(folders)`, which the unit cell and the front-matter page
  set from what they were read with. The lookup now runs off main for both
  kinds (a commentary's checks its folder's spelling on disk).
- **Not here yet** draws as the book reader draws a picture its book names
  but doesn't hold: `ModuleMediaView`'s "Failed to load image". Nothing is
  fetched; sync does that. A picture id no entry names stays "Image
  unavailable".
- Rows the panel built before a picture arrived show it on the next read
  (a new chapter or size), as for a book.
- Not done: the note sheet's unit (`CommentaryLinkRead`) still draws with
  no pictures; it is one call (`CommentaryDrawnUnit(_:fontSize:media:)`
  with `CommentaryMedia.read` in the same read), left to the note sheet's
  work, which owns that file. The search sheet's units have no blocks.

### Review of the drawing (Codex, gpt-6.2-sol, xhigh, against 2d0c6de)

- **[P2] A picture kept under another spelling was drawn,** an old
  `Plate.png` for a commentary now naming `plate.png`, on a volume that
  ignores case, though sync won't install the new one beside it. Fixed: a
  commentary's lookup takes a file only under the exact name asked for, and
  otherwise draws it as not here, by core's `names(_:itselfAmong:)`. The
  simulator's volume tells case apart, so the test reads through a file
  manager that ignores case; it saw the old file found without the fix. No second round: one small guard, no shared shape.
- **[P3] A picture block naming an audio entry** (the compiler warns but
  keeps it) draws the audio player. Left: the book reader does the same
  for a book's blocks, and the check belongs in `BookBlockView` for both.
- **[P3] A recording not here yet** shows a Play button that does nothing,
  where "Audio unavailable" stood before. Left: the same as a book's
  recording not here; ESVSB has none. Belongs in `ModuleAudioPlayerView`
  for both kinds.

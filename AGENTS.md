# Working in lamp-bible-ios

This is the iPhone and iPad app. [README.md](README.md) describes what it does
and how the repository is laid out.

**Read [`../lamp-bible-core/AGENTS.md`](../lamp-bible-core/AGENTS.md) first.**
Its rules apply here too: shared checkouts, the build lock, `lamp-change-workflow`,
the glossary, and decision records. This file adds what is specific to the phone.

## How this repo relates to core

- Core is a local path package at `../lamp-bible-core`. A build uses whatever
  is on disk there, including a peer's uncommitted work.
- The app also bundles one file from outside the repo:
  `../lamp-bible-modules/modules_db/bundled_modules.db.zlib`. Its translations
  (BSB, KJV, TAGNT, TAHOT, LXX and others) are rows in that database. Don't
  import them as modules for a test.
- Logic that both apps need goes in core, and each app keeps only its display.
  That covers search of every kind, sync rules, Markdown reading, and module
  formats. Don't add a second copy on the phone, and don't hand-patch the
  phone's copy of something core is replacing.
- Core's naming is flipped in one place. Core's "standalone volume" (it has a
  `module_id`) is what this repo calls "traditional", and core's "series file"
  is what `ModuleSyncManager` calls "standalone".
- When core changes the compiled module schema, `CompiledModuleLandingTests`
  fails until the phone's migration lands. Land both on the same day.
- When a core change breaks the phone's build, the two land together. Push the
  phone's half only once core's is on origin.

## Project traps

- The app target lists its sources explicitly. A new Swift file needs entries
  in `project.pbxproj` (build file, file reference, group, Sources phase), and
  `XcodeProjectSourcesTests` checks this. The UI test target lists its files
  too, so a new file there isn't built.
- `-only-testing:` needs the `XCTestCase` class name, such as
  `"Lamp BibleTests/CompiledModuleLandingTests"`. `Lamp_BibleTests.swift` holds
  many classes, and naming the file runs 0 tests without an error. Pass each
  value as one shell argument, since the target name has a space.
- Annotation and tag offsets count Unicode code points. Slice with
  `unicodeScalars`, never `Array(text)` or UTF-16.
- On a device, an enumerator names files under `/private/var/…` while
  `FileManager` gives `/var/…`. Compare `standardizedFileURL.path` on both
  sides. A simulator test reproduces this with a root under `/tmp`.
- SwiftUI: never hang `.task` or `.onAppear` on a `Group` whose content can
  be empty. It runs nothing. Use a `ZStack`.
- `tiptap-editor/` builds `Lamp Bible/Resources/TipTapEditor/index.html`.
  Build it from a clean `npm ci` copy, never through a symlinked
  `node_modules`, and diff the bundle afterwards. Only your change should
  show. The Mac keeps its own, deliberately different copy, so don't copy
  either one over the other. Tell the Mac session when a package is added,
  removed or upgraded, because its notices gate reads this lockfile.
- The system `sqlite3` has no FTS5, so its delete triggers fail. Use Python's
  `sqlite3` module for hand edits to a database.

## Building and testing

- The full suite runs once per change, after the last review round and
  before the push, never once per round; each commit runs focused tests
  (`lampcheck`). Batch mutation checks, and stop a run that stalls for about
  20 minutes. Core's `lamp-change-workflow` skill has the details.
- Run the full suites with `Scripts/phonesuite`, not a bare `xcodebuild test`:

  ```
  ~/.claude/bin/anybuild --name <session> --root <worktree set> --repo lamp-bible-ios -- \
    Scripts/phonesuite
  ```

  `--unit` or `--ui` runs one of the two. It builds once, runs the tests on
  simulators of its own (the unit tests split over two on minitail), and
  fails if any test in the bundle didn't run exactly once. Read its exit
  status and its summary, which names each failure by file and line and gives
  the command to run that test alone; 75 means wait and retry. `Scripts/phonesuite-times.txt`
  only balances the shards: a new or deleted test needs no change there.
  After changing the script, run `Scripts/phonesuite-check`, which needs no
  build. The rest of this section is about focused runs.

- Checks are Debug builds for one architecture on an iOS 27 simulator. Build
  Release only for a device install or a performance measurement. Keep one
  `-derivedDataPath` per session so builds stay incremental.
- Use a simulator that only your session uses. Other sessions' installs kill
  test runs on a shared one, and the failures look random.
- Boot it once and keep it booted for every run your session makes: pass
  its id to each run as `-destination "id=<simulator>"`, with
  `-parallel-testing-enabled NO` as below, or `xcodebuild` boots clones of
  it, as the scheme runs tests in parallel. Make one only if
  your session has none (`xcrun simctl create "Lamp iPhone (<session>)"
  "iPhone 17" com.apple.CoreSimulator.SimRuntime.iOS-27-0`), and boot it
  yourself with `xcrun simctl bootstatus <udid> -b`: `xcodebuild` shuts down
  a simulator it booted when its run ends, and leaves one already booted.
  Shut it down when your session's work is done (`xcrun simctl shutdown
  <udid>`), not after each run. On 2026-12-09 the full suite took 316 s on
  a new simulator, 211 s on one shut down after its last run, and 91 s on
  one kept booted.
- Erase a simulator that has run screen tests before unit tests on it
  (`xcrun simctl erase <udid>`, on minitail for one it made). They launch the
  app normally and leave a converted library behind, and unit tests then fail
  in their hundreds at `UserModulesFixture.swift:30`.
- Run simulator tests through `anybuild`. Minitail takes them on a simulator
  of its own, of the same model as the id you pass, and copies a
  `-resultBundlePath` back. Add `--here` for a timing or a test that writes
  captures to this Mac. Sign them ad hoc, or the app traps at launch in
  `CKContainer`:

  ```
  ~/.claude/bin/anybuild --name <session> --root <worktree set> --repo lamp-bible-ios -- \
    xcodebuild test -project "Lamp Bible.xcodeproj" -scheme "Lamp Bible" \
    -destination "id=<simulator>" -derivedDataPath <derived data> \
    -only-testing:"Lamp BibleTests/<Class>" -parallel-testing-enabled NO \
    CODE_SIGNING_ALLOWED=YES "CODE_SIGN_IDENTITY=-" CODE_SIGN_STYLE=Manual \
    "DEVELOPMENT_TEAM=" "PROVISIONING_PROFILE_SPECIFIER="
  ```

- Pinned SQLite archive digests pass only on iOS 27. An iOS 26 simulator
  writes a different SQLite version into the header. When such a test fails,
  check the simulator before re-pinning anything.
- The simulator can't open TCP to the Mac. Test protocol logic as pure state,
  and leave the wire to a device check.
- Tests never touch real app data or a real synced library. A fixture that
  imports a module must keep sync off.
- To see a screen, add a throwaway test to `Lamp BibleUITests` that saves
  `XCUIScreen.main.screenshot()` PNGs. Set preferences through launch
  arguments, such as `["-notesPanelVisible", "YES"]`. A preference pinned this
  way can't be changed by the app during that launch. Restore the file with
  `git checkout --` afterwards.

## Device installs

- Commit, push and install finished iOS work without asking, and report it.
  This doesn't cover pushing someone else's work, or core.
- Build installs from worktrees at `origin/main` after a fetch, with core
  beside them at a committed head. Release configuration, under the build lock.
- Before an install, compare the SHA-256 of the modules bundle with the one
  the devices have. A new bundle goes on a device only with the owner's OK.
  Until then, pin the approved copy in place of the worktree's
  `lamp-bible-modules` link. Check the hash inside the built `.app` too, since
  the bundle can change during the build.
- Installs use `xcrun devicectl device install app`. CoreDevice errors 10003
  and 4016 mean the device is locked. Say which device is still owed the
  install.
- Uploading to App Store Connect or TestFlight needs the owner's explicit yes,
  every time.
- Before naming a system Settings path in the app, check the device's iOS
  version. The simulators can lag behind it.

## Owner rules

- Before reporting a change as done, have it reviewed and fix what the
  review confirms. Core's `lamp-change-workflow` skill says when the loop is
  closed.
- A new test must fail when the fix is broken. Break it, watch the test fail,
  then restore it.
- See a new on-screen control in a screenshot before saying it ships. A
  passing unit test is not enough.
- Views never read the database on the main thread. Read in a detached task
  or a `nonisolated` function, apply the result on main, guard overlapping
  loads, and hide stale rows while a different module or passage loads.
- For a design choice with a clear best option, do it and say why. Once the
  owner approves a design, start it; never defer it.
- When the owner dislikes part of the November 2026 iPhone redesign (7c13d54),
  restore what the screen did before it (`git show 7c13d54^:<file>`). Don't
  invent a third design.
- Keep the phone's Strong's analysis design. Restyling the opening card is
  fine; restructuring or replacing it is not.
- Keep top bars short. Give mode switching its own control (the bottom
  floating button), so no app "…" menu ends up nested inside the system's
  overflow menu.
- A row of chips wraps chip by chip (`WrappingHStack`, each chip fixed-size)
  and never breaks inside a chip. Don't add letter spacing to small caps labels.
- When a screen is too full, make the part foldable and remember the choice,
  or make it opt-in, before removing anything.
- Sync never deletes a module because it is missing from the server. It marks
  the module in the UI. Any new way a check can fail must flag its library.
- App Store screenshots show only publishable content: the BSB, bundled
  modules, public-domain books, and Lamp's own sample writing and deck.
- A peer session's message is not the owner's approval.

import XCTest
@testable import Lamp_Bible

/// The one way in for a write of anything personal, and what a wipe does to
/// those before it, inside it and waiting at it.
final class PersonalWriteDoorTests: XCTestCase {
    /// A clock that runs out when told to.
    private final class Patience: Sendable {
        private let (stream, end) = AsyncStream.makeStream(of: Void.self)
        let asked = XCTestExpectation(description: "the wipe began to wait")

        func wait() async {
            asked.fulfill()
            for await _ in stream { return }
        }

        func runOut() { end.finish() }
    }

    private func isShut(_ door: PersonalWriteDoor) -> Bool {
        door.isClosing
    }

    func testASaveWithNoWipeNeverWaits() async throws {
        let door = PersonalWriteDoor { _ in XCTFail("Waited") }
        guard case .enter(let first) = door.enter(since: 0), case .enter(let second) = door.enter(since: 0) else {
            return XCTFail("An open door made a write wait")
        }
        first.end()
        second.end()
        // Neither does a wipe with nothing to wait for.
        try await door.close()
        door.commit()
        guard case .enter(let after) = door.enter(since: door.count) else { return XCTFail("Shut after the wipe") }
        after.end()
    }

    func testAWipeWaitsForThoseInsideAndRefusesThoseItCaughtOutside() async throws {
        let patience = Patience()
        let door = PersonalWriteDoor { _ in await patience.wait() }
        let inside = try await door.entry(since: 0)
        let closed = Task { try await door.close() }
        await fulfillment(of: [patience.asked], timeout: 20)
        XCTAssertTrue(isShut(door))
        let waiting = Task { try await door.write(since: 0) { XCTFail("Wrote after the wipe") } }
        await untilWaiting(1, at: door)

        inside.end()
        try await closed.value
        door.commit()
        await assertRefused(.wiped) { try await waiting.value }
        // One that began before the wipe and only now writes.
        await assertRefused(.wiped) { try await door.write(since: 0) { XCTFail("Wrote what was wiped") } }
        XCTAssertThrowsError(try door.check(since: 0)) { XCTAssertEqual($0 as? PersonalWriteEnded, .wiped) }
        try await door.write(since: 1) {}
    }

    func testAnUndoneWipeLetsThroughWhatWaited() async throws {
        let door = PersonalWriteDoor()
        try await door.close()
        var wrote = false
        let waiting = Task { @MainActor in try await door.write(since: 0) { wrote = true } }
        await untilWaiting(1, at: door)
        door.reopen()
        try await waiting.value
        XCTAssertTrue(wrote)
        XCTAssertEqual(door.count, 0)
    }

    func testAWipeStoppedPastItsCommitTurnsAwayThoseWaiting() async throws {
        let door = PersonalWriteDoor()
        try await door.close()
        let waiting = Task { try await door.write(since: 0) { XCTFail("Wrote what recovery will take") } }
        await untilWaiting(1, at: door)
        door.leaveUnfinished()
        await assertRefused(.unfinished) { try await waiting.value }
        await assertRefused(.unfinished) { try await door.write(since: 0) {} }
        // Recovery's own turn at the door, and the commit that opens it.
        try await door.close()
        await assertRefused(.unfinished) { try await door.write(since: 0) {} }
        door.commit()
        await assertRefused(.wiped) { try await door.write(since: 0) {} }
        try await door.write(since: 1) {}
    }

    func testAWriteThatNeverEndsStopsTheWipe() async throws {
        let patience = Patience()
        let door = PersonalWriteDoor { _ in await patience.wait() }
        let stuck = try await door.entry(since: 0)
        let closed = Task { try await door.close() }
        await fulfillment(of: [patience.asked], timeout: 20)
        var wrote = false
        let waiting = Task { @MainActor in try await door.write(since: 0) { wrote = true } }
        await untilWaiting(1, at: door)
        patience.runOut()
        do {
            try await closed.value
            XCTFail("Wiped over a write under way")
        } catch let error as PersonalWritesBusy {
            XCTAssertTrue(error.nothingCleared)
            XCTAssertEqual(error.localizedDescription,
                           "Something is still being saved on this device, so nothing was cleared. Try again in a moment.")
        }
        try await waiting.value
        XCTAssertTrue(wrote)
        stuck.end()
        try await door.close()
    }

    /// What a write calls must not queue behind the wipe that waits for it.
    func testAWriteInsideAnotherIsPartOfIt() async throws {
        let patience = Patience()
        let door = PersonalWriteDoor { _ in await patience.wait() }
        let (stream, go) = AsyncStream.makeStream(of: Void.self)
        let inside = expectation(description: "the write went in")
        let outer = Task {
            try await door.write(since: 0) {
                inside.fulfill()
                for await _ in stream { break }
                try await door.write(since: 0) {}
                await Task { XCTAssertTrue(door.isInside) }.value
                // Detached work inherits nothing, so it's handed a place.
                let handed = try XCTUnwrap(door.handOn())
                try await Task.detached {
                    XCTAssertFalse(door.isInside)
                    try await door.run(as: handed) { try await door.write(since: 0) {} }
                }.value
            }
        }
        // A wipe ahead of it would find nobody to wait for.
        await fulfillment(of: [inside], timeout: 20)
        let closed = Task { try await door.close() }
        await fulfillment(of: [patience.asked], timeout: 20)
        go.finish()
        try await outer.value
        try await closed.value
    }

    /// A task that outlives the write it came from arrives as anyone does.
    func testATaskPastItsWriteGoesToTheDoor() async throws {
        let door = PersonalWriteDoor()
        let (stream, go) = AsyncStream.makeStream(of: Void.self)
        let late = try await door.write(since: 0) {
            XCTAssertTrue(door.isInside)
            return Task {
                for await _ in stream { break }
                XCTAssertFalse(door.isInside)
                XCTAssertNil(door.handOn())
                try await door.write(since: 0) { XCTFail("Wrote as part of a write that was over") }
            }
        }
        try await door.close()
        door.commit()
        go.finish()
        await assertRefused(.wiped) { try await late.value }
    }

    /// Joining is one step with finding the write still under way. Between
    /// two, it could end, the wipe go ahead, and the joiner come in behind it.
    func testNothingJoinsAWriteAsItEnds() async throws {
        for _ in 0..<400 {
            let door = PersonalWriteDoor()
            let parent = try await door.entry(since: 0)
            let closed = Task { try await door.close() }
            await until("the door is shut") { isShut(door) }
            async let ended: Void = Task.detached { parent.end() }.value
            async let joined = Task.detached { parent.handOn() }.value
            await ended
            guard let joined = await joined else {
                try await closed.value
                continue
            }
            let after = expectation(description: "closed over the joiner")
            after.isInverted = true
            let watch = Task {
                try await closed.value
                after.fulfill()
            }
            await fulfillment(of: [after], timeout: 0.002)
            joined.end()
            try await watch.value
        }
    }

    func testTidyingNeverWaits() async throws {
        let door = PersonalWriteDoor()
        let sweep = try XCTUnwrap(door.sweep(since: 0))
        sweep.end()
        try await door.close()
        XCTAssertNil(door.sweep(since: 0))
        door.commit()
        XCTAssertNil(door.sweep(since: 0))
    }

    // MARK: The source

    /// Each of these writes something personal where it is declared, so its
    /// caller must say when it began, or which write it is part of.
    private static let writers: [String: [String]] = [
        "Data/WritingStore": [
            "ensureMediaFolder", "saveImage", "saveAudio", "sourceFolder", "ensureMyWriting", "saveNew", "saveKeptCopy",
            "saveHeld", "putBack", "recover", "delete", "createModule", "updateModule", "importStore", "reset", "conflicts", "resolve",
        ],
        "Data/NotesStore": [
            "createNotesModule", "updateNotesModule", "saveChapter", "recoverChapter", "importNotes", "reset", "conflicts",
            "resolve", "savePicture", "picturesAfterAdding", "movePictures",
        ],
        "Data/HighlightStore": [
            "removeSearchHit", "deleteSet", "makeSet", "rename", "deleteModule", "writeHere", "writeHereAfterWaiting",
            "writeLibrary",
        ],
        "Data/HighlightManager": [
            "changeTheme", "createHighlightSet", "deleteHighlightSet", "removeHighlight", "updateHighlight",
        ],
        "Data/HighlightWrites": ["changeTheme", "makeSet", "deleteSet", "firstSet", "persist"],
        "Data/DevotionalSharingManager": ["importFromFile", "importAndSave"],
        "Data/NotesImportExportManager": ["importNotesFromMarkdownString"],
        "Utility/MarkdownConverter": ["importNotesFromMarkdown", "importDevotionalsFromMarkdown"],
        "View/DevotionalView": ["keepAsCopy", "performSave"],
        "View/WritingFilesSheet": ["save", "saveRestored", "writeRestored", "saveAsCopy", "put", "delete"],
        "View/WritingReviewSession": ["reserveCarry", "owe", "settle", "follow"],
        "View/ModuleManagerView": ["createModule", "importMarkdownToModule"],
        "View/ToolPanelView": ["noteEditorWrote"],
    ]

    /// Functions of a writer's name that write nothing themselves, which go
    /// through one that says when it began.
    private static let others: [String: Int] = [
        "View/ModuleManagerView.createModule": 1,  // The form's, on its own `since`.
        "View/DevotionalView.performSave": 1,      // Goes in, then runs the one that writes.
        // The list's, the page's and the source editor's, on their own `since`.
        "View/WritingFilesSheet.save": 3,
        "View/WritingFilesSheet.delete": 3,
    ]

    /// Functions that write through core without saying when they began, and why.
    private static let insideAlready: [String: [String]] = [
        // Private, called from one that says.
        "WritingStore": ["saveLibraryEdit", "deleteFromLibrary", "noteDeletedHere", "libraryConflicts"],
        // `legacyName` is inside `makeSet`.
        "HighlightStore": ["legacyName", "importFile"],
        // Each goes in itself, or is handed the write it is part of.
        "WritingFilesSheet": ["recordRestore", "change"],
        "WritingReviewSession": ["record"],
        // Under the pass gate, which a wipe waits for.
        // The others are private, called from one that says.
        "NotesStore": ["adoptInstalledModules", "applyVerseNoteOperations", "libraryConflicts"],
        "LibraryConversion": ["install", "attempt", "fetch", "fetchReadOnlyModule", "discardArchive", "eraseLibraryRows"],
        // The wipe itself, and the debug reset.
        "ModuleDatabase": ["wipeAllSyncableData", "debugReset"],
        // An installed module's file, and a notice read.
        "ModuleSyncManager": ["importModule", "dismissRescueNotice"],
        // Private, called from `perform`, which goes in on the count its
        // target carries.
        "ModuleManagerView": ["removePersonal"],
        // On a copy of its own.
        "PersonalConversionDryRun": ["stage", "join"],
        // Screenshots, in a debug build.
        "DevotionalView": ["seed", "seedReviewMarksDemo"],
        // The screen tests' own library, in a debug build.
        "LampBibleApp": ["install"],
    ]

    /// A new way to write through core has to come in by the door too.
    func testNothingWritesThroughCoreAroundTheDoor() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lamp Bible")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        var found: [String: Set<String>] = [:]
        for case let url as URL in files where url.pathExtension == "swift" {
            let names = try Self.coreWritersNotSaying(in: String(contentsOf: url, encoding: .utf8))
            if !names.isEmpty { found[url.deletingPathExtension().lastPathComponent] = Set(names) }
        }
        XCTAssertEqual(found, Self.insideAlready.mapValues(Set.init))
    }

    /// What core's library does, as the app calls it. A call named in neither
    /// is one that nobody has said is a write or not.
    func testEveryCallToTheLibraryIsKnownToWriteOrNot() throws {
        let reads: Set<String> = [
            "devotional", "devotionals", "editableModule", "editableModules", "exportModule",
            "heldWriting", "heldWritingModificationDates", "heldWritingSavedAt", "heldWritingTitles", "highlightColorsInUse",
            "highlightPassage", "highlightSets", "highlightThemes", "installedDatabaseURL",
            // The app's own over core's two listings.
            "checkedModuleFiles", "checkedModules",
            "isWritingUnsent", "isWritingWaiting", "itemsHeldElsewhere", "moduleVerseNotes", "notesAndHighlights", "pendingErasure",
            "pendingRescueNotices", "pendingSyncConflictPairs", "pendingSyncConflicts", "personalArchive",
            "personalChangeStamp", "personalDeletionLedger", "personalHighlightsDocument", "personalRevision", "pictureFault", "removalsWaiting", "searchDatabases", "syncConflictCopies", "verseHighlights",
            "verseNotes", "writingDeletion", "writingImportStore",
            // Of the app's own that share the name: the quizzes, a
            // translation's file, the module list.
            "reload", "install", "destination", "nameSharing", "path", "sections",
            // Installed modules only, which a wipe leaves.
            "remove", "removeQueuingForSync",
        ]
        let regex = try NSRegularExpression(pattern: #"\blibrary\s*\.\s*(\w+)\("#)
        var called = Set<String>()
        for url in try Self.sources() {
            let code = try String(contentsOf: url, encoding: .utf8)
            for match in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                called.insert(String(code[Range(match.range(at: 1), in: code)!]))
            }
        }
        let writes = Set(Self.coreWriters)
        XCTAssertEqual(called.subtracting(reads).subtracting(writes).sorted(), [])
        XCTAssertEqual(reads.intersection(writes), [])
    }

    /// A list's count is renewed as the list is read again, so only what is
    /// built from the list reads it, and keeps it.
    func testAListsCountIsReadOnlyAsSomethingIsChosenFromIt() throws {
        let held = try NSRegularExpression(pattern: #"\b(?:library|writes|[hH]ighlight(?:Manager|Writes)(?:\s*\.\s*shared)?)\s*\.\s*since\b"#)
        let own = try NSRegularExpression(pattern: #"(?:since:|=)\s*since\b"#)
        let declared = try NSRegularExpression(pattern: #"(?m)^    (?:[\w@]+(?:\(set\))? )*(?:func|var) (\w+)"#)
        var found: [String: Set<String>] = [:]
        for url in try Self.sources() {
            let file = url.deletingPathExtension().lastPathComponent
            let code = try String(contentsOf: url, encoding: .utf8), all = NSRange(code.startIndex..., in: code)
            let names = declared.matches(in: code, range: all)
            var reads = held.matches(in: code, range: all)
            if ["HighlightManager", "HighlightWrites"].contains(file) { reads += own.matches(in: code, range: all) }
            for read in reads {
                let name = names.last { $0.range.location < read.range.location }.flatMap { Range($0.range(at: 1), in: code) }
                found[file, default: []].insert(name.map { String(code[$0]) } ?? "none")
            }
        }
        XCTAssertEqual(found, [
            "ModuleManagerView": ["beginSelection", "listRow"],
            "HighlightManager": [
                // A theme's, as its editor opens.
                "deletion", "target", "themeEdit",
                // What is on the page now, in the turn it was asked for.
                "removeHighlightsForVerse",
            ],
            // What Search shows now, the same.
            "HighlightWrites": ["removeSearchHit"],
        ])
    }

    /// A removal is for the servers the records name, and a wipe forgets them
    /// for what it erases. So a personal one is recorded inside its own write.
    func testARemovalIsQueuedOnlyInItsWrite() throws {
        let queue = try NSRegularExpression(pattern: #"\bLampSyncRemovedModules\s*\.\s*(?:update|forget)\("#)
        let functions = try NSRegularExpression(pattern: #"\bfunc (\w+)(?:<[^>]*>)?\("#)
        var found: [String: Set<String>] = [:]
        for url in try Self.sources() {
            let code = try String(contentsOf: url, encoding: .utf8), all = NSRange(code.startIndex..., in: code)
            let declared = functions.matches(in: code, range: all)
            for call in queue.matches(in: code, range: all) {
                let around = try XCTUnwrap(declared.last { $0.range.location < call.range.location })
                let name = try String(code[XCTUnwrap(Range(around.range(at: 1), in: code))])
                let start = try XCTUnwrap(Range(around.range, in: code)).lowerBound
                let said = try Self.parameters(ofFunctions: name, in: String(code[start...])).first ?? ""
                if said.range(of: #"\bin write: PersonalWriteDoor\.Entry\s*(?:,|$)"#, options: .regularExpression) == nil {
                    found[url.deletingPathExtension().lastPathComponent, default: []].insert(name)
                }
            }
        }
        XCTAssertEqual(found, [
            // Installed modules only.
            "LibrarySyncPass": ["recordClaimedRemoval"],
            // Under the pass gate.
            "LibraryRecordsMove": ["handOver"],
        ])
    }

    private static func sources() throws -> [URL] {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lamp Bible")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    func testNoWriteTakesTheCountAsItWrites() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Lamp Bible")
        for (file, names) in Self.writers {
            let code = try String(contentsOf: app.appendingPathComponent(file + ".swift"), encoding: .utf8)
            for name in names {
                let found = try Self.parameters(ofFunctions: name, in: code)
                XCTAssertFalse(found.isEmpty, "\(file).\(name)")
                let silent = found.filter { !Self.saysWhenItBegan($0) }.count
                XCTAssertEqual(silent, Self.others["\(file).\(name)", default: 0], "\(file).\(name)")
            }
        }
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let code = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(try Self.lateCounts(in: code), [], url.lastPathComponent)
        }
    }

    func testTheSourceCheckSeesWhatItIsFor() throws {
        func check(_ code: String) throws -> Bool {
            let found = try Self.parameters(ofFunctions: "save", in: code)
            XCTAssertEqual(found.count, 1)
            return Self.saysWhenItBegan(found[0])
        }
        XCTAssertTrue(try check("func save(_ a: Int, then: () -> Void = {}, since count: Int) {"))
        XCTAssertTrue(try check("func save(_ a: Int, in write: PersonalWriteDoor.Entry) {"))
        XCTAssertFalse(try check("func save(_ a: Int) {"))
        XCTAssertFalse(try check("func save(_ a: Int, since count: Int = 0) {"))
        XCTAssertFalse(try check("func save(_ a: Int, since count: Int? = nil) {"))
        for late in ["door.write(since: door.count) {", "store.save(a, since: store.database\n.personalWrites.count)",
                     "func save(_ a: Int, since count: Int = 0) {", "init(a: Int, since: Int = 0) {",
                     "store.recover(a, openedAfter: door.deletions, since: count)", "func put(openedAfter deletions: Int = 0) {"] {
            XCTAssertEqual(try Self.lateCounts(in: late).count, 1, late)
        }
        let direct = "{ try await phone.library.saveVerseNote(note) }"
        XCTAssertEqual(try Self.coreWritersNotSaying(in: "func keep(_ a: Int) " + direct), ["keep"])
        XCTAssertEqual(try Self.coreWritersNotSaying(in: "func keep(_ a: Int, since count: Int) " + direct), [])
        XCTAssertEqual(try Self.coreWritersNotSaying(in: "func mark() { try reviewStore.update(writingID: id) { $0 } }"), ["mark"])
    }

    /// What core's library writes with.
    private static let coreWriters = [
        "savePersonalDevotional", "putBackWriting", "deletePersonalDevotional", "deleteImportedWriting",
        "deleteEditableModuleWriting", "importPersonalDevotional",
        "resolveWritingConflictKeepingBoth", "createEditableModule", "updateEditableModule", "deleteEditableModule",
        "makeInstalledModulesEditable", "saveVerseNote", "setPersonalVerseNote", "deleteVerseNote", "saveHighlightSet",
        "deleteHighlightSet", "ensureDefaultHighlightSet", "recordHighlightSetModuleID", "saveHighlightTheme",
        "deleteHighlightTheme", "saveVerseHighlight", "deleteVerseHighlight", "deleteVerseHighlights", "moveVerseHighlight",
        "importPersonalStudyData", "applyVerseNoteOperations", "recoverWriting", "recoverNote", "resolveWritingConflict",
        "resolveNoteConflict", "resolveNoteConflictByDeleting", "discardSyncConflict", "sweepStaleSyncConflicts",
        "setAsideSyncConflicts", "mergePersonalDeletionLedger", "importHighlightSetForSync", "importNotesForSync",
        "importWritingsForSync", "importEditableModule", "erasePersonalData", "clearPendingErasure", "discardInstalledCopy",
        "installReporting", "acknowledgeRescueNotice",
    ]

    /// The functions around each call to what core writes personal data with.
    private static func coreWritersNotSaying(in code: String) throws -> [String] {
        let library = coreWriters.joined(separator: "|")
        let stores = "reviews?|marks|store|reviewStore|documents|documentStore"
        let calls = try NSRegularExpression(
            pattern: #"\blibrary\s*\.\s*(?:\#(library))\("#
                + #"|\b(?:\#(stores))\s*\.\s*(?:updating|update|save|write|remove|removeDocument)\((?:[^)\n]*writingID:|LampWritingReview)"#
        )
        let functions = try NSRegularExpression(pattern: #"\bfunc (\w+)(?:<[^>]*>)?\("#)
        let all = NSRange(code.startIndex..., in: code)
        let declared = functions.matches(in: code, range: all)
        return try calls.matches(in: code, range: all).compactMap { call in
            guard let around = declared.last(where: { $0.range.location < call.range.location }),
                  let start = Range(around.range, in: code)?.lowerBound,
                  let name = Range(around.range(at: 1), in: code).map({ String(code[$0]) }) else { return "none" }
            let generic = code[start...].prefix { $0 != "(" }.contains("<")
            let said = generic ? nil : try parameters(ofFunctions: name, in: String(code[start...])).first
            return said.map(saysWhenItBegan) == true ? nil : name
        }
    }

    private static func saysWhenItBegan(_ parameters: String) -> Bool {
        parameters.range(
            of: #"\b(?:since(?: count)?: Int|in write: PersonalWriteDoor\.Entry)\s*(?:,|$)"#, options: .regularExpression
        ) != nil
    }

    /// The count taken as it's given, or a default that stands for one.
    private static func lateCounts(in code: String) throws -> [String] {
        let pattern = #"\bsince:\s*[\w.\s]*\b(?:personalWrites|door)\s*\.\s*count\b|\bsince(?: count)?: Int\??\s*="#
            + #"|\bopenedAfter:\s*[\w.\s]*\b(?:personalWrites|door)\s*\.\s*deletions\b|\bopenedAfter(?: deletions)?: Int\??\s*="#
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap {
            Range($0.range, in: code).map { String(code[$0]) }
        }
    }

    private static func parameters(ofFunctions name: String, in code: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: #"\bfunc \#(name)\("#)
        return regex.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap { match in
            guard let start = Range(match.range, in: code)?.upperBound else { return nil }
            var depth = 1
            var end = start
            while end < code.endIndex {
                if code[end] == "(" { depth += 1 }
                if code[end] == ")" { depth -= 1 }
                if depth == 0 { break }
                end = code.index(after: end)
            }
            return code[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: Helpers

    private func untilWaiting(_ count: Int, at door: PersonalWriteDoor) async {
        await until("\(count) waiting at the door") { door.waitingCount >= count }
    }

    private func assertRefused(
        _ why: PersonalWriteEnded, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Let through", line: line)
        } catch { XCTAssertEqual(error as? PersonalWriteEnded, why, line: line) }
    }
}

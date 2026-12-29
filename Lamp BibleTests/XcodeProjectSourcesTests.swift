import XCTest

/// The Xcode project is the only thing that builds this app. There is no
/// package globbing a `Sources` directory as there is on the Mac side: every
/// file is listed by hand in `project.pbxproj`, which is also how files get
/// added here. Three ways that list goes wrong:
///
/// * the same file listed twice. Xcode is of two minds about this. It skips
///   the second copy with a "Skipping duplicate build file" warning and builds
///   happily, which is how `DevotionalView.swift` stayed duplicated for
///   months; and it also refuses the same project outright with "Multiple
///   commands produce … DevotionalView.stringsdata", which is a bewildering
///   thing to meet in a project nobody knowingly broke;
/// * a file on disk that no target compiles. Nothing reports this at all: an
///   unreferenced view is simply absent from the app, and a test file nobody
///   registered passes forever by never running;
/// * a listed file that is no longer on disk. Xcode does stop for this one,
///   so all that is added here is saying which file and which target.
final class XcodeProjectSourcesTests: XCTestCase {
    private var repositoryRoot: URL {
        // Resolve /tmp to /private/tmp, as the enumerator names files.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
    }

    /// The directories each hand-maintained target owns, and what it compiles
    /// from outside them. `Shared` belongs to the app and the widget both, so
    /// it is named rather than walked.
    private static let handMaintained: [(name: String, directories: [String], shared: Set<String>)] = [
        ("Lamp Bible", ["Lamp Bible"], ["WidgetSharedModels.swift"]),
        ("Lamp BibleTests", ["Lamp BibleTests"], []),
        ("Lamp BibleUITests", ["Lamp BibleUITests"], []),
    ]

    // MARK: - The guards

    private func viewSource(_ name: String) throws -> String {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/View/\(name).swift")
        return try String(contentsOf: file, encoding: .utf8)
    }

    func testStoppedWritingViewWiring() throws {
        let source = try strippingTrivia(viewSource("DevotionalView")).filter { !$0.isWhitespace }
        func check(_ code: String, line: UInt = #line) {
            XCTAssertTrue(source.contains(code.filter { !$0.isWhitespace }), code, line: line)
        }
        check("private var mode: DevotionalViewMode { get { saveLine.access.mode(for: requestedMode) }")
        check("""
            .onDisappear {
                syncPollingTask?.cancel()
                if store.usesLibrary && (fullScreenImageItem != nil || openDeck != nil) { return }
                saveTask?.cancel()
                let departure = WritingSaveLine.Departure(liveEdit)
                let closing = hasUnsavedChanges ? saveNowSync(departure) : nil
                saveUnreported(departure)
                saveLine.putBack = nil
                countOpen(nil)
                unstored?.retainIfStopped(saveLine, dirty: hasUnsavedChanges, closing: closing, departure: departure)
                onBack?()
            """)
        check("""
            let finalText = line.pageText(text)
            departure.received(finalText)
            markdownContent = finalText
            """)
        check("""
            .onAppear {
                saveLine.putBack = { id, write in await putBack(id, in: write) }
                countOpen(LampExactID(devotional.id))
                unstored?.remove(liveEdit)
            """)
        check("beforeStop: readMarkdownBeforeStop")
        check("""
            private func readMarkdownBeforeStop() async {
                guard mode == .edit, editMode == .markdown, let page = tiptapCoordinator else { return }
                let generation = documentGeneration
                guard let live = await Self.readPage(page, within: 1),
            """)
        check("markdownContent = saveLine.pageText(live) hasUnsavedChanges = true")
    }

    /// The assistant opens in one place, after a last look that nothing is
    /// over its writing. The page is got ready for one thing at a time: a
    /// second beside it would be given nothing.
    func testTheAssistantOpensOnlyOverAWritingWithNothingOverIt() throws {
        let source = try strippingTrivia(viewSource("DevotionalView")).filter { !$0.isWhitespace }
        func count(_ code: String) -> Int { source.components(separatedBy: code.filter { !$0.isWhitespace }).count - 1 }
        XCTAssertEqual(count("""
            guard assistantRequest == request, aiFeatures.isEnabled, !saveLine.access.isOver,
                  navigator?.isUncovered(saveLine.current(openedAs)) ?? true else { return }
            askingAssistant = AssistantOpening(
            """), 1)
        XCTAssertEqual(count("askingAssistant =") - count("askingAssistant = nil"), 1, "Another place opens it")
        XCTAssertEqual(count("""
            await pin?.value
            await earlier?.value
            guard assistantRequest == request, let (chosen, saving) = await prepareSavedPage(
            """), 1)
        XCTAssertEqual(count("await prepareSavedPage("), 2, "A pin's, and the assistant's")
    }

    /// What a form starts with is loaded once, not over what was chosen or
    /// typed when it is seen again.
    func testFormsAreFilledInOnce() throws {
        for (file, form, load) in [
            ("WritingFilesSheet", "WritingDocumentEditor", "text = editing.source?.text"),
            ("DevotionalView", "MetadataEditorSheet", "details = WritingDetails(devotional.meta)"),
            ("DevotionalView", "LinkEditorSheet", "detectReference()"),
        ] {
            let source = try strippingTrivia(viewSource(file)).filter { !$0.isWhitespace }
            let body = try XCTUnwrap(source.components(separatedBy: "struct\(form):View{").dropFirst().first)
                .components(separatedBy: ":View{")[0]
            XCTAssertTrue(body.contains(".onFirstAppear{" + load.filter { !$0.isWhitespace }), form)
        }
    }

    /// A server being typed in isn't closed for a link.
    func testTheServerFormsStayForLinks() throws {
        let source = try strippingTrivia(viewSource("SettingsView")).filter { !$0.isWhitespace }
        for form in ["WebDAVConfigSheet", "WebDAVSetupSheet"] {
            let body = try XCTUnwrap(source.components(separatedBy: "struct\(form):View{").dropFirst().first)
                .components(separatedBy: ":View{")[0]
            XCTAssertTrue(body.contains("draft.server!=saved") && body.contains(".staysForLinks(whileUnsaved:"), form)
            XCTAssertEqual(body.contains("isSaving=true"), body.contains("isSaving:isSaving)"), form)
        }
    }

    /// A link back to a writing closes what the writing shows over itself.
    /// A form always counts as unsaved, or is closed too.
    func testEverySheetOfAWritingClosesForALinkBackOrStays() throws {
        let source = try strippingTrivia(viewSource("DevotionalView"))
        let view = try XCTUnwrap(source.components(separatedBy: "struct DevotionalView: View {").dropFirst().first)
            .components(separatedBy: "\nstruct ")[0]
        let comeBack = try XCTUnwrap(view.components(separatedBy: "func comeBack(").dropFirst().first)
            .components(separatedBy: "\n    }\n")[0]
        let sheets = try NSRegularExpression(pattern: #"\.(?:lampSheet|lampCover)\s*\(\s*(?:isPresented|item):\s*\$(\w+)"#)
        let text = view as NSString
        let found = sheets.matches(in: view, range: NSRange(location: 0, length: text.length))
        XCTAssertGreaterThan(found.count, 10)
        for (index, sheet) in found.enumerated() {
            let name = text.substring(with: sheet.range(at: 1)), start = sheet.range.location
            let end = found.dropFirst(index + 1).first?.range.location ?? text.length
            let shown = text.substring(with: NSRange(location: start, length: end - start))
            let closes = comeBack.contains("\(name) = false") || comeBack.contains("\(name) = nil")
            XCTAssertTrue(closes || shown.contains(".staysForLinks()") || shown.contains(".staysForLinks(isSaving:"), name)
            // Waiting for the page to answer is no reason to tell the person.
            let own = shown.components(separatedBy: "\n        }\n")[0]
            XCTAssertEqual(own.contains("insertion = nil"), own.contains(".staysForLinks(isSaving: insertion != nil)"), name)
        }
    }

    private func rawSheets(in code: String) throws -> Int {
        // An enum's case of the same name takes no such label.
        try capture(#"\b(?:sheet|fullScreenCover)\s*\(\s*(?:isPresented|item)\s*:"#, in: strippingTrivia(code)).count
    }

    /// One shown any other way has no host, so a link waits for it to close.
    func testEverySheetHasAHostForLinks() throws {
        for raw in [
            "Text(a).sheet(isPresented: $isUp) {}", ".sheet(item: $item) { _ in }", ".fullScreenCover(isPresented: $isUp) {}",
            ".sheet(\n    isPresented: Binding(get: { a }, set: { _ in })\n) {}", ".fullScreenCover (item : $item, onDismiss: {}) { _ in }",
            "sheet(item: $item) { _ in }",
        ] { XCTAssertEqual(try rawSheets(in: raw), 1, raw) }
        for other in [
            ".lampSheet(isPresented: $isUp) {}", ".lampCover(item: $item) { _ in }", "return .sheet(on: nil, replacesLast: false)",
            "// Text(a).sheet(isPresented: $isUp) {}", "nav.sheet(on: id)",
        ] { XCTAssertEqual(try rawSheets(in: other), 0, other) }
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let count = try rawSheets(in: String(contentsOf: file, encoding: .utf8))
            // Its four, and the sheet a link opens.
            XCTAssertEqual(count, file.lastPathComponent == "LampSheet.swift" ? 5 : 0, "\(file.lastPathComponent): use lampSheet or lampCover")
        }
    }

    /// A sheet put on outside the window's navigator isn't told of it.
    func testTheWindowsOwnSheetsAreInsideItsNavigator() throws {
        let code = try strippingTrivia(viewSource("ContentView")).filter { !$0.isWhitespace }
        let parts = code.components(separatedBy: ".navigates(with:navigator)")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0].components(separatedBy: ".lampSheet(").count, 3)
        XCTAssertFalse(parts[1].contains(".lampSheet("))
    }

    func testAQuotationReadsNoDatabaseOnTheMainThread() throws {
        let source = try strippingTrivia(viewSource("DevotionalView")).filter { !$0.isWhitespace }
        let form = try XCTUnwrap(source.components(separatedBy: "structScriptureQuoteSheet:View{").dropFirst().first)
            .components(separatedBy: ":View{")[0]
        XCTAssertTrue(form.contains(".task{if!hasLoaded{awaitloadTranslations()}}"), "It stops as the form closes")
        XCTAssertTrue(form.contains("Task.detached(priority:.userInitiated){((try?TranslationDatabase.shared.getAllTranslations())??[],"
            + "UserDatabase.shared.getSettings().readerTranslation)}.valueguard!Task.isCancelledelse{return}"))
        XCTAssertEqual(form.components(separatedBy: "UserDatabase.shared").count, 2)
    }

    private func writingBypasses(_ code: String) throws -> [String] {
        let patterns = [
            #"\.\s*(?:saveDevotionalEntry|saveHeldDevotionalEntry|saveKeptCopyEntry|saveNewDevotionalEntry|deleteDevotionalEntry|getDevotionalEntry|importDevotionalEntries|getAllWritingIDs|getAllWritingTitles|noteWritingDeletedHere|recordWritingDeletion)\s*\("#,
            #"\bDevotionalEntry\s*\.\s*(?:fetch\w*|filter|all|order|select|deleteOne|deleteAll|exists|updateAll|find|matching|limit)\b"#,
            #"(?i:\b(?:FROM|JOIN|INTO|UPDATE)\s+["\x60\[]?devotional_entries\b|devotional_entries_fts)"#,
            #"\bDevotionalStorage\s*(?:\.\s*shared\b|\()"#,
            #"\bPhoneWritingImportStore\s*\("#,
            #"\bDevotionalMediaStorage\s*\.\s*shared\b"#,
            #"\bDevotionalMediaStorage\s*\(\s*writingDocuments\s*:"#,
            #"\bensureDefaultDevotionalsModule\s*\("#,
            #"\b(?:removePendingModuleConflict|pendingModuleConflictExists)\s*\(\s*(?:moduleId\s*:[^,]+,\s*)?type\s*:\s*\.\s*devotional\b"#,
            #"\bfirstPendingModuleConflicts\s*\(\s*type\s*:\s*\.\s*devotional\b"#,
            #"\bDevotionalConflict\s*\.\s*self\b"#,
            #"\b(?:saveDevotionalChoice|oldWritingConflicts|resolveOldWritingConflict)\s*\("#,
            #"\bwritePersonal\s*\(\s*\.\s*devotional\b"#,
        ]
        var matches = try capture(patterns.joined(separator: "|"), in: code).map { $0[0] }
        // GRDB's instance methods are shared by every record. Recognize
        // explicit types and constructors, without guessing from a name alone.
        if code.contains("DevotionalEntry") {
            let write = #"\s*\.\s*(?:insert|save|update|upsert|delete)\s*\(\s*db\b"#
            // Other functions in the same file reuse names like "entry"
            // for highlights and generic records.
            let functions = code.replacingOccurrences(of: #"\bfunc\s+"#, with: "func ", options: .regularExpression)
            for scope in functions.components(separatedBy: "func ") where scope.contains("DevotionalEntry") {
                let bindings = try capture(#"\b(\w+)\s*(?::|=)\s*DevotionalEntry\b"#, in: scope)
                let receivers = Set(bindings.map { $0[1] })
                let calls = try capture(#"\b(\w+)"# + write, in: scope)
                matches += calls.filter { receivers.contains($0[1]) }.map { $0[0] }
            }
            matches += try capture(#"\bDevotionalEntry\s*\((?:[^()]|\([^()]*\))*\)"# + write, in: code).map { $0[0] }
        }
        return matches.map { $0.filter { !$0.isWhitespace } }
    }

    func testWritingGuardCatchesBypasses() throws {
        let samples = [
            ".saveDevotionalEntry(", ".saveHeldDevotionalEntry(", ".saveKeptCopyEntry(", ".saveNewDevotionalEntry(",
            ".deleteDevotionalEntry(", ".getDevotionalEntry(", ".importDevotionalEntries(", ".getAllWritingIDs(",
            ".getAllWritingTitles(", ".noteWritingDeletedHere(", ".recordWritingDeletion(",
            "DevotionalEntry.fetchOne", "DevotionalEntry\n.filter", "DevotionalEntry.all", "DevotionalEntry.order",
            "DevotionalEntry.select", "DevotionalEntry.deleteOne", "DevotionalEntry.deleteAll", "DevotionalEntry.exists",
            "DevotionalEntry.updateAll", "DevotionalEntry.find", "DevotionalEntry.matching", "DevotionalEntry.limit",
            "removePendingModuleConflict(moduleId: id, type: .devotional",
            "pendingModuleConflictExists(moduleId: id,\n type: .devotional",
            "DevotionalMediaStorage(writingDocuments: root)", "ensureDefaultDevotionalsModule(",
            "let entry = DevotionalEntry(from: item, moduleId: id)\ntry database.write { db in try entry.insert(db) }",
            "func write(_ item: DevotionalEntry) { try database.write { db in try item.save(db) } }",
            "var d: DevotionalEntry = value\ntry d.update(db)",
            "try DevotionalEntry(from: item, moduleId: id).upsert(db)",
            "let copy = DevotionalEntry()\ntry copy.delete(db)",
            "\"from\n devotional_entries\"", "JOIN devotional_entries", "INTO devotional_entries",
            "UPDATE devotional_entries", "devotional_entries_fts", "DevotionalStorage.shared", "DevotionalStorage(",
            "PhoneWritingImportStore(", "DevotionalMediaStorage.shared", "firstPendingModuleConflicts(type: .devotional",
            "oldWritingConflicts(", "resolveOldWritingConflict(",
            "DevotionalConflict.self", "saveDevotionalChoice(", "writePersonal(.devotional",
        ]
        for sample in samples {
            XCTAssertEqual(try writingBypasses(sample).count, 1, sample)
        }
    }

    func testWritingGuardDistinguishesSameNameInOtherFunctions() throws {
        XCTAssertEqual(try writingBypasses("""
            func read(_ entry: DevotionalEntry) { print(entry.id) }
            func save(_ entry: Highlight) { try database.write { db in try entry.insert(db) } }
            """), [])
    }

    // Swift 5 in the app already sends nonisolated async calls off main.
    // The runtime probe alone can't detect losing the explicit guarantee.
    func testWritingWritesExplicitlyLeaveTheCaller() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/WritingStore.swift")
        let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
        for name in [
            "writing", "held", "heldWriting", "canEdit", "storedSecond", "titles", "modificationDates", "list", "all", "usedCategories", "ensureMyWriting",
            "saveHeld", "saveKeptCopy", "saveNew", "recover", "editorAccess", "delete", "publish", "reset", "importStore", "resolve", "conflicts",
        ] {
            let declaration = #"@concurrent\s+nonisolated\s+func\s+\#(name)\s*\("#
            XCTAssertEqual(try capture(declaration, in: code).count, 1, name)
        }
    }

    // Loading whole rows gives the same values on a small fixture. Pin
    // the narrow reads too, so that regression cannot hide behind them.
    func testWritingRevisionUsesOnlyTheHeldSecond() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/WritingStore.swift")
        let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
        // The second one asks only whether a writing core wouldn't delete is still here.
        XCTAssertEqual(try capture(#"library\.heldWritingSavedAt\s*\("#, in: code).count, 2)
    }

    func testWritingTitlesUseTheHeldPairs() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/WritingStore.swift")
        let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
        XCTAssertEqual(try capture(#"library\.heldWritingTitles\s*\("#, in: code).count, 1)
    }

    func testOnlyWritingStoreBuildsTheImportStore() throws {
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            let calls = try capture(#"\bPhoneWritingImportStore\s*(?:\.\s*init\s*)?\("#, in: code)
            XCTAssertEqual(calls.count, file.lastPathComponent == "WritingStore.swift" ? 1 : 0, file.path)
        }
    }

    func testWritingStaysBehindTheStore() throws {
        let allowed = Set([
            "ModuleDatabase", "ModuleModels", "DevotionalModels", "DevotionalStorage", "DevotionalMediaStorage",
            "ModuleSearch", "LibraryConversion", "PersonalConversionDryRun", "Sync/PersonalConversionPreflight",
            "Sync/LibraryConversionPreflight", "Sync/LibrarySyncPass", "Sync/SyncableEntry", "Sync/SyncTypes",
        ].map { "Lamp Bible/Data/\($0).swift" })
        var sites: [String] = []
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let path = String(file.resolvingSymlinksInPath().path.dropFirst(repositoryRoot.path.count + 1))
            if allowed.contains(path) { continue }
            var code = try strippingTrivia(String(contentsOf: file, encoding: .utf8), keepingStrings: true)
            switch path {
            case "Lamp Bible/Data/Sync/LibraryRecordsMove.swift":
                // The diagnostic reads only IDs, and only from the owning store.
                code = code.replacingOccurrences(of: "SELECT id FROM devotional_entries", with: "")
            case "Lamp Bible/Data/WritingStore.swift":
                XCTAssertEqual(try capture(#"LampSync"#, in: code).count, 0)
                continue
            case "Lamp Bible/Data/WritingImporter.swift":
                code = code.replacingOccurrences(
                    of: #"(?ms)^final class PhoneWritingImportStore\b.*?^\}"#, with: "", options: .regularExpression
                )
            case "Lamp Bible/Data/ModuleSyncManager.swift":
                let names = [
                    "exportDevotionalModuleToSQLite",
                    "dropSettledPendingConflicts", "saveDevotionalChoice", "exportModule",
                    "ensureDefaultDevotionalsModule", "oldWritingConflicts", "resolveOldWritingConflict",
                ].joined(separator: "|")
                code = code.replacingOccurrences(
                    of: #"(?ms)^    [^\n]*?\bfunc (?:\#(names))\s*\(.*?^    \}"#,
                    with: "", options: .regularExpression
                )
            default: break
            }
            sites += try writingBypasses(code).map { "\(path):\($0)" }
        }
        let remaining: [String] = []
        XCTAssertEqual(sites.sorted(), remaining.sorted())
    }

    private func notesBypasses(_ code: String) throws -> [String] {
        let patterns = [
            #"\.\s*(?:saveNoteEntry|saveImportedNoteEntry|deleteNoteEntry|getNoteEntry|saveChapterNotes|getNotesForChapter|getNotesForVerse|getAllNotesForBook|getBookNumbersWithNotes)\s*\("#,
            #"\bNoteEntry\s*\.\s*(?:(?:fetch\w*|filter|all|order|select|deleteOne|deleteAll|exists)\b|panelID\s*\()"#,
            #"(?i:\b(?:FROM|JOIN|INTO|UPDATE)\s+["\x60\[]?note_entries\b|note_fts)"#,
            #"\bNoteMedia\s*\.\s*(?:folder|expectedURL|url|map|move)\s*\("#,
            #"\bDevotionalMediaStorage\s*\.\s*notes\b"#,
            #"\bfirstPendingModuleConflicts\s*\(\s*type\s*:\s*\.\s*notes\b"#,
            #"\bNoteConflict\s*\.\s*self\b"#,
            #"\b(?:oldNoteConflicts|resolveOldNoteConflict|resetPersonalModule)\s*\("#,
            #"\bcanonicalNoteKey\b"#,
        ]
        return try capture(patterns.joined(separator: "|"), in: code).map { $0[0] }
    }

    func testNotesStayBehindTheStore() throws {
        let allowed = Set([
            "ModuleDatabase", "ModuleModels", "ModuleSearch", "LibraryConversion", "PersonalConversionDryRun", "ConversionInventory",
            "Sync/PersonalConversionPreflight", "Sync/LibraryConversionPreflight", "Sync/LibrarySyncPass",
            "Sync/SyncableEntry", "Sync/SyncTypes",
        ].map { "Lamp Bible/Data/\($0).swift" })
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let path = String(file.resolvingSymlinksInPath().path.dropFirst(repositoryRoot.path.count + 1))
            if allowed.contains(path) { continue }
            var code = try strippingTrivia(String(contentsOf: file, encoding: .utf8), keepingStrings: true)
            switch path {
            case "Lamp Bible/Data/NotesStore.swift":
                continue
            case "Lamp Bible/Data/ModuleSyncManager.swift":
                let names = [
                    "saveNoteChoice", "dropSettledPendingConflicts",
                    "exportNoteModuleToSQLite", "exportModule",
                    "ensureDefaultNotesModule", "oldNoteConflicts", "resolveOldNoteConflict",
                ].joined(separator: "|")
                code = code.replacingOccurrences(
                    of: #"(?ms)^    [^\n]*?\bfunc (?:\#(names))\s*\(.*?^    \}"#,
                    with: "", options: .regularExpression
                )
            case "Lamp Bible/Data/WritingStore.swift":
                code = code.replacingOccurrences(
                    of: #"try\s+database\.resetPersonalModule\(moduleId: moduleId\)"#, with: "", options: .regularExpression
                )
            default: break
            }
            XCTAssertEqual(try notesBypasses(code), [], path)
        }
    }

    // Count references within individual members, including indirect table
    // names and GRDB requests. A new read in an exempt file still needs review.
    func testLegacyNoteReadsStayBehindOwnership() throws {
        let sites = [
            #"(?i:\bnote_entries\b|\bnote_fts\b)"#,
            #"\bNoteEntry\s*\.\s*(?:fetch\w*|filter|all|order|select|exists|databaseTableName)\b"#,
            #"\b(?:getNoteEntry|getNotesForChapter|getNotesForVerse|getAllNotesForBook|getBookNumbersWithNotes)\s*\("#,
        ].joined(separator: "|")
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            let code = try foldingSQLLiterals(strippingTrivia(text, keepingStrings: true))
            let path = String(file.resolvingSymlinksInPath().path.dropFirst(repositoryRoot.path.count + 1))
            var remaining = try capture(sites, in: code).count
            func allow(_ name: String, _ count: Int = 1, requiring check: String? = nil) throws {
                let members = try capture(#"(?ms)^    [^\n]*?\b(?:func|var) \#(name)\b.*?^    \}"#, in: code)
                let member = members.map { $0[0] }.joined(separator: "\n")
                XCTAssertEqual(try capture(sites, in: member).count, count, name)
                if let check {
                    XCTAssertTrue(member.filter { !$0.isWhitespace }.contains(check.filter { !$0.isWhitespace }), name)
                }
                remaining -= count
            }
            switch path {
            case "Lamp Bible/Data/NotesStore.swift":
                // The installed archive has its own note_entries table.
                // PhoneLibrary checks the exact module ID and kind before reading.
                try allow("installedNotes", requiring: """
                    try database.phone.read(moduleID: moduleId, kind: .notes) { db in
                        try Row.fetchAll(db, sql:
                    """)
                try allow("readChapter", requiring: """
                    let useLibrary = claimed
                    let entries: [NoteEntry]
                    let readOnly: Bool
                    if !useLibrary {
                        entries = try database.getNotesForChapter(
                    """)
                try allow("note", requiring: """
                    if !claimed {
                        let rows = try database.getNotesForVerse(
                    """)
                try allow("all", requiring: """
                    if !claimed {
                        rows = try database.read { db in
                            try NoteEntry.filter(
                    """)
            case "Lamp Bible/Data/ModuleDatabase.swift":
                // Schema, index maintenance and legacy collection migrations.
                try allow("migrator", 35)
                try allow("nameCollectionNotesAsTheMacDoes", 5)
                try allow("nameRemainingCollectionNotesAsTheMacDoes", 4)
                try allow("settleCollectionNoteNames", 6)
                try allow("carryPresenceToCollectionNames", 2)
                remaining -= try capture(#"content: "note_entries"|name: "note_fts""#, in: code).count
                // Transactional ownership probe and guarded personal writes.
                try allow("requireUnclaimedModule")
                try allow("carryMedia")
                remaining -= try capture(#"static let noteSecondStatement = "SELECT last_modified FROM note_entries WHERE id = \?""#, in: code).count
                try allow("resetPersonalModule", 2)
                try allow("deleteNoteEntry")
                try allow("saveChapterNotes")
                try allow("deleteAllEntriesForModule")
                try allow("wipeAllSyncableData")
                try allow("wipeKeepsInstalledEntries", requiring: "if !claims.contains(.notes),")
                try allow("applyPersonalDeletionLedger", requiring: "where !claims.contains(Self.owner(of: kind))")
                // Legacy accessors. Calls to them are checked separately above.
                for name in ["getNoteEntry", "getNotesForChapter", "getNotesForVerse", "getAllNotesForBook", "getBookNumbersWithNotes"] {
                    try allow(name, 2) // Declaration and query.
                }
            case "Lamp Bible/Data/ModuleModels.swift":
                // File format detection and GRDB mapping only.
                try allow("detected")
                remaining -= try capture(#"static let databaseTableName = "note_entries""#, in: code).count
            case "Lamp Bible/Data/ModuleSyncManager.swift":
                // Conflict choices and export for old modules.
                try allow("saveNoteChoice")
                try allow("exportNoteModuleToSQLite")
            // Conversion compares the old rows and archives before the flip.
            case "Lamp Bible/Data/ConversionInventory.swift":
                // The rows a note that couldn't be moved has.
                try allow("notes")
                // Set-aside exports copy a module's own old rows, or all a
                // kind has, and tell whether any are left to move.
                try allow("owned", 2)
            case "Lamp Bible/Data/PersonalConversionDryRun.swift":
                try allow("inspect", 2)
                try allow("inspectEntries")
                try allow("compareCopies")
                try allow("compareArchive", 3)
            case "Lamp Bible/Data/Sync/PersonalConversionPreflight.swift":
                try allow("matchesReadOnlyRows")
                try allow("notes", 2)
                try allow("conflicts")
            case "Lamp Bible/Data/Sync/WipeLeftovers.swift":
                // The rows saved with an item that couldn't be moved.
                try allow("isPersonal", requiring: "try? DatabaseQueue(path: rows.path, configuration: config).read(")
            default: break
            }
            XCTAssertEqual(remaining, 0, path)
        }
    }

    /// The move sets things aside and claims kinds on what it reads. A read
    /// that failed must never pass for "it isn't there" or "it is different".
    func testNoReadTheMoveDecidesOnFailsQuietly() throws {
        let expected: [String: [String: Int]] = [
            "Data/LibraryConversion": ["try?": 15, "fileExists": 3, "contentsEqual": 2],
            "Data/ConversionInventory": ["try?": 1],
            "Data/PersonalConversionDryRun": ["try?": 7, "fileExists": 3],
            "Data/ModuleRebuild": ["try?": 1, "fileExists": 1],
            "Data/Sync/PersonalConversionPreflight": ["try?": 1],
            "Data/Sync/LibraryConversionPreflight": ["try?": 2],
            "Data/Sync/LibraryRecordsMove": ["try?": 5, "fileExists": 4]
        ]
        for (name, counts) in expected {
            let code = try strippingTrivia(String(contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible/\(name).swift"), encoding: .utf8))
            for (call, pattern) in [("try?", #"\btry\?"#), ("fileExists", #"\bfileExists\b"#), ("contentsEqual", #"\bcontentsEqual\b"#)] {
                XCTAssertEqual(try capture(pattern, in: code).count, counts[call, default: 0], """
                    \(name) uses \(call) a different number of times. It answers a failed read like a missing or different file. \
                    If anything is set aside, replaced or claimed on the answer, use a read that throws, such as PathKind(at:). \
                    If the answer only cleans up, or can at worst cost an extra copy, change the count here.
                    """)
            }
        }
    }

    // Count the old readers by owner. Only conversion, old-store CRUD and
    // archive readers may mention the table outside the two routing points.
    func testWritingReadsStayBehindOwnership() throws {
        let sites = [
            #"(?i:\b(?:FROM|JOIN)\s+["\x60\[]?devotional_entries\b)"#,
            #"\bDevotionalEntry\s*\.\s*(?:fetch\w*|filter|all|order|select|exists|databaseTableName)\b"#,
            #"\.\s*(?:getDevotionalEntry|getAllWritingIDs|getAllWritingTitles|getAllDevotionalEntries|getDevotionalsForList|getUsedCategories)\s*\("#,
        ].joined(separator: "|")
        var readers: [String: [String: Int]] = [:]
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("resolveSyncConflict") {
                XCTAssertTrue(try capture(#"\bresolveSyncConflict\s*\("#, in: strippingTrivia(text)).isEmpty, file.path)
            }
            guard text.localizedCaseInsensitiveContains("devotional") || text.contains("getAllWriting")
                || text.contains("getUsedCategories") else { continue }
            let code = try foldingSQLLiterals(strippingTrivia(text, keepingStrings: true))
            let name = file.deletingPathExtension().lastPathComponent
            let member = #"(?m)^    (?! )[^/\n]*?\b(?:func|var|let) (\w+)"#
            var owner = ""
            for match in try capture(member + "|" + sites, in: code) {
                if !match[1].isEmpty { owner = match[1] }
                else { readers[name, default: [:]][owner, default: 0] += 1 }
            }
            let compact = code.filter { !$0.isWhitespace }
            switch name {
            case "ModuleSearch":
                XCTAssertTrue(compact.contains("guarddatabase.isClaimed(.devotional)else{return(try?database.read(tags)"))
                XCTAssertTrue(compact.contains("guard!needsLibraryWriting(request)else{throwPhoneLibrary.ReadError.writingNotLoaded}"))
                XCTAssertTrue(compact.contains("ifneedsLibraryWriting(request){files[.devotional]=tryawaitsearchFiles(.devotional,"))
                XCTAssertTrue(compact.contains("ifletfiles=personal[kind]{returnfiles}"))
            case "WritingStore":
                XCTAssertTrue(compact.contains("else{entry=trydatabase.getDevotionalEntry(id:id)"))
                XCTAssertTrue(compact.contains("WRITINGLISTstore="))
            case "DevotionalPickerView":
                XCTAssertTrue(compact.contains("WRITINGOPENstore="))
            default: break
            }
        }
        XCTAssertEqual(readers, [
            // The names of writings whose backup Settings points to.
            "LibraryConversion": ["form": 1],
            "LibraryRecordsMove": ["inventory": 1],
            "ModuleSearch": ["getAllDevotionalTags": 1, "devotionalResults": 1],
            "WritingStore": ["writing": 1, "held": 1, "titles": 1, "modificationDates": 1, "list": 2, "all": 1, "usedCategories": 1],
            "DevotionalStorage": ["getAllWritingIDs": 1, "getAllWritingTitles": 1, "deleteAllDevotionals": 1,
                                  "getAllDevotionalEntries": 1,
                                  "getDevotionals": 1, "getDevotionalsForList": 1, "getAllTags": 1, "getUsedCategories": 1],
            "ModuleDatabase": ["migrator": 5, "requireUnclaimedModule": 1, "resetPersonalModule": 2,
                               "saveHeldDevotionalEntry": 1, "deleteDevotionalEntry": 1,
                               "saveDevotionalEntry": 1, "writingSecondStatement": 1, "getDevotionalEntry": 1,
                               "deleteDevotionalsForSubscription": 1, "deleteAllEntriesForModule": 1, "wipeAllSyncableData": 1,
                               "wipeKeepsInstalledEntries": 1],
            "ModuleSyncManager": ["saveDevotionalChoice": 2,
                                  "exportDevotionalModuleToSQLite": 1],
            "WritingImporter": ["saveImportedWriting": 2, "importableWritings": 1,
                                "writingRefusal": 1, "deleteImportedWriting": 1, "moduleID": 1],
            "PersonalConversionPreflight": ["writings": 1, "conflicts": 1],
            "PersonalConversionDryRun": ["blankWritings": 2, "writingFileForImport": 1],
        ])
    }

    func testLibraryOperationsSpecifyKinds() throws {
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("makeInstalledModulesEditable") || text.contains("pendingSyncConflicts") else { continue }
            let code = try strippingTrivia(text)
            for name in ["makeInstalledModulesEditable", "pendingSyncConflicts"] {
                XCTAssertTrue(try capture(#"\b\#(name)\s*\(\s*\)"#, in: code).isEmpty, "\(file.path) \(name)")
            }
        }
    }

    func testRegistryFiltersLegacyRowsByClaim() throws {
        var registry = ""
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("ModuleRegistry") else { continue }
            let code = try strippingTrivia(text, keepingStrings: true)
            for block in try capture(#"(?ms)^(?:struct|extension)\s+ModuleRegistry\b.*?^\}"#, in: code) {
                registry += block[0] + "\n"
            }
        }
        func includes(_ fragment: String) -> Bool {
            registry.filter { !$0.isWhitespace }.contains(fragment.filter { !$0.isWhitespace })
        }
        // Other kinds with their own registries don't use the modules table.
        XCTAssertTrue(includes("claims.intersection([.notes, .devotional, .highlights]).union([.dictionary, .book, .commentary])"))
        XCTAssertEqual(try capture(#"(?m)let claims = database\.claimedKinds[ \t]*$"#, in: registry).count, 4)
        XCTAssertTrue(includes("Self.oldModule(id: id, excluding: claims, in: $0)"))
        XCTAssertTrue(includes("if type == .devotional, claims.contains(.devotional) { return try writingModules(in: claims) }"))
        XCTAssertEqual(try capture(#"\boldModules?\s*\("#, in: registry).count, 7)
        XCTAssertEqual(try capture(#"oldModules?\(.*?excluding: excluded\(claims\)\)"#, in: registry).count, 2)
        XCTAssertTrue(try capture(#"(?i:\b(?:FROM|JOIN)\s+modules\b)"#, in: registry).isEmpty)
        XCTAssertTrue(includes("""
            if excluded(claims).contains(type) { return [] }
            return try database.read { try Module.filter(Column("type") == type.rawValue)
            """))
        // Display lookups exclude frozen rows. Creation still has to avoid their IDs.
        XCTAssertTrue(includes("oldModules(excluding: excluded(claims).subtracting(claims))"))
        XCTAssertTrue(includes("Module.exists(db, key: id)"))
        XCTAssertEqual(try capture(#"!claims\.map\(\\\.rawValue\)\.contains\(Column\("type"\)\)"#, in: registry).count, 2)
        XCTAssertEqual(try capture(#"\bModule\s*\.\s*\w+"#, in: registry).map { $0[0] },
                       ["Module.filter", "Module.filter", "Module.exists", "Module.filter"])
    }

    func testConflictScreensStayBehindTheStore() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/ModuleSyncManager.swift")
        let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8), keepingStrings: true)
        let start = try XCTUnwrap(code.range(of: "class ModuleSyncManager:")).lowerBound
        for name in ["init", "resolveConflict", "resolveAllConflicts", "reloadPendingModuleConflicts",
                     "resolveDevotionalConflict", "resolveAllDevotionalConflicts"] {
            let declaration = name == "init" ? name : "func\\s+\(name)"
            let pattern = #"(?ms)^    (?:[@\w]+ +)*\#(declaration)\s*\(.*?^    \}"#
            let bodies = try capture(pattern, in: String(code[start...]))
            XCTAssertEqual(bodies.count, 1, name)
            for body in bodies {
                // The initializer also has the source parameter for the
                // Documents URL and the read-only and app flags.
                let access = #"\bdatabase\s*\.|\bsource\s*\.\s*\w+\s*\("#
                XCTAssertTrue(try capture(access, in: body[0]).isEmpty, name)
            }
        }
        let view = try strippingTrivia(viewSource("NoteConflictView"), keepingStrings: true)
        XCTAssertFalse(view.contains("BundledModuleDatabase"))
    }

    func testNotesGuardCatchesBypasses() throws {
        for sample in [
            "ModuleDatabase.shared\n.getNotesForChapter(", "db.saveNoteEntry(", "db.saveImportedNoteEntry(",
            "db.deleteNoteEntry(", "db.getNoteEntry(", "db.saveChapterNotes(", "db.getNotesForVerse(",
            "db.getAllNotesForBook(", "db.getBookNumbersWithNotes(", "NoteEntry\n.fetchAll", "NoteEntry.filter",
            "NoteEntry.all", "NoteEntry.order", "NoteEntry.select", "NoteEntry.deleteOne", "NoteEntry.deleteAll",
            "NoteEntry.exists", "NoteEntry.panelID(", "\"from\nnote_entries\"", "JOIN note_entries",
            "INTO note_entries", "UPDATE note_entries", "note_fts", "NoteMedia.folder(", "NoteMedia.expectedURL(",
            "NoteMedia.url(", "NoteMedia.map(", "NoteMedia.move(", "DevotionalMediaStorage.notes",
            "firstPendingModuleConflicts(type:\n.notes", "NoteConflict.self", "manager.oldNoteConflicts(",
            "manager.resolveOldNoteConflict(", "canonicalNoteKey", "database.resetPersonalModule(",
        ] {
            XCTAssertFalse(try notesBypasses(sample).isEmpty, sample)
        }
    }

    /// Pin the remaining sync calls by owner, method and count. This
    /// checks call sites, not control flow inside a permitted function.
    func testHighlightsStayBehindTheStore() throws {
        let allowed = Set([
            "ModuleDatabase", "LibraryConversion", "PersonalConversionDryRun",
            "Sync/PersonalConversionPreflight", "Sync/LibraryConversionPreflight"
        ].map { "Lamp Bible/Data/\($0).swift" })
        let calls = [
            #"get(?:All)?Highlight(?:Sets?|Themes?|Count)?|getAllHighlights|getUniqueHighlightColors"#,
            #"saveHighlight(?:Set|Theme)?|renameHighlightSets|importHighlight(?:s|Themes)"#,
            #"delete(?:All)?Highlight(?:Set|s|Themes?)?|updateHighlightSetModified|removeHighlightModulesWithoutSets"#,
            #"moveHighlightLedgerKeys|flattenedHighlightSetNames|nameHighlightSetsAsTheMacDoes"#,
            // The manager has similarly named methods with different labels.
            #"getHighlights(?=\s*\(\s*setId:)|updateHighlight(?=\s*\(\s*id:)"#,
            #"createHighlightSet(?=\s*\([^)]*\bmodule:)"#,
            #"highlightSets(?=\s*\(\s*forTranslation:)|highlights(?=\s*\(\s*setIDs:)"#
        ].joined(separator: "|")
        let pattern = #"\bfunc\s+(\w+)\s*\(|\.\s*(\#(calls))\s*\("#
        var sites: [String: Int] = [:]
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let path = String(file.resolvingSymlinksInPath().path.dropFirst(repositoryRoot.path.count + 1))
            if allowed.contains(path) { continue }
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("Highlight") || source.contains("highlight") else { continue }
            var code = try strippingTrivia(source)
            if path == "Lamp Bible/Data/HighlightStore.swift" {
                // Core names some of its own the same. There `library` is core's.
                code = code.replacingOccurrences(of: #"\blibrary\s*\.\s*\w+"#, with: "", options: .regularExpression)
            }
            if path.hasPrefix("Lamp Bible/View/") {
                let direct = #"\bModuleDatabase\s*\.\s*shared\s*\.\s*\w*[Hh]ighlight\w*\s*\("#
                XCTAssertTrue(try capture(direct, in: code).isEmpty, path)
            }
            var owner = ""
            for match in try capture(pattern, in: code) {
                if !match[1].isEmpty { owner = match[1] }
                else { sites["\(path):\(owner).\(match[2])", default: 0] += 1 }
            }
        }
        XCTAssertEqual(sites, [
            "Lamp Bible/Data/ModuleSyncManager.swift:exportHighlightModuleToSQLite.getHighlightSets": 1,
            "Lamp Bible/Data/ModuleSyncManager.swift:exportHighlightModuleToSQLite.getAllHighlights": 1,
            "Lamp Bible/Data/ModuleSyncManager.swift:exportHighlightModuleToSQLite.getHighlightThemes": 1,
        ])
    }

    /// A personal kind read only from the library: its store asks whether it
    /// has moved in one place, by a question that throws, and leaves the old
    /// store alone. The records' move counts what is left to move.
    func testMovedPersonalKindsAskForTheirClaimByRefusing() throws {
        let asks = #"\bisClaimed\(\s*(?:ModuleType\s*)?\.highlights\s*\)|\bclaimedKinds\s*\)?\s*\.\s*contains\(\s*(?:ModuleType\s*)?\.highlights\b"#
        var asked: [String: Int] = [:]
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let count = try capture(asks, in: strippingTrivia(String(contentsOf: file, encoding: .utf8)), acrossLines: true).count
            if count > 0 { asked[file.lastPathComponent] = count }
        }
        XCTAssertEqual(asked, ["LibraryRecordsMove.swift": 1])
        for name in ["HighlightStore", "HighlightWrites", "HighlightManager"] {
            let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/\(name).swift")
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            XCTAssertEqual(try capture(#"\bclaimed(?:Kinds)?\b|\bdatabase\s*\.\s*(?:read|write)\b"#, in: source).map { $0[0] }, [], name)
            XCTAssertEqual(try capture(#"\bphone\s*\.\s*library\b"#, in: source).count, name == "HighlightStore" ? 1 : 0, name)
        }
    }

    func testProductionWritingHasK26AgreementMap() throws {
        let data = repositoryRoot.appendingPathComponent("Lamp Bible/Data")
        let conversion = try String(contentsOf: data.appendingPathComponent("LibraryConversion.swift"), encoding: .utf8)
        let code = try strippingTrivia(conversion)
        let body = try XCTUnwrap(capture(#"\bfunc\s+productionKinds\b[^{]*\{([^}]*)\}"#, in: code).first?[1])
        XCTAssertTrue(body.contains(".devotional"))

        let notes = try String(contentsOf: data.appendingPathComponent("NotesStore.swift"), encoding: .utf8)
        let builder = try XCTUnwrap(capture(#"struct\s+NotesSyncSnapshot\b(.*?)\n\}"#,
                                            in: strippingTrivia(notes, keepingStrings: true), acrossLines: true).first?[1])
        XCTAssertTrue(builder.contains("Writing/") || builder.contains("ModuleType.devotional.libraryFolder"),
                      "The K26 agreement map must cover Writing/")
    }

    func testOnlyCoreRunsTheLibraryPass() throws {
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("LampSyncBundlePass") || text.contains("PhonePassLibrary") else { continue }
            let code = try strippingTrivia(text)
            XCTAssertTrue(try capture(#"\bLampSyncBundlePass\s*(?:\.\s*init\s*)?\("#, in: code).isEmpty, file.path)
            XCTAssertFalse(code.contains("PhonePassLibrary"), file.path)
        }
    }

    func testProductionKindsSourceIncludesHighlightsNotesAndWriting() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/LibraryConversion.swift")
        let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8), keepingStrings: true)
        let body = try XCTUnwrap(capture(#"\bfunc\s+productionKinds\b[^{]*\{([^}]*)\}"#, in: code).first?[1])
        XCTAssertEqual(body.filter { !$0.isWhitespace },
                       #"environment["XCTestConfigurationFilePath"]==nil?[.quiz,.plan,.dictionary,.book,.commentary,.translation,.highlights,.notes,.devotional]:[]"#)
        // The live job takes exactly this list.
        let enabled = try XCTUnwrap(capture(#"\bstatic\s+let\s+enabledKinds\s*=\s*([^\n]*)"#, in: code).first?[1])
        XCTAssertEqual(enabled.trimmingCharacters(in: .whitespaces), "productionKinds(in: ProcessInfo.processInfo.environment)")
    }

    func testEveryUITestAppUsesTheLaunchEnvironment() throws {
        var constructors = 0
        for file in try swiftFiles(under: "Lamp BibleUITests") {
            let source = try String(contentsOf: file, encoding: .utf8)
            let code = try strippingTrivia(source).filter { !$0.isWhitespace }
            constructors += code.components(separatedBy: "XCUIApplication()").count - 1
            if code.contains("XCUIApplication()") {
                let helper = try strippingTrivia(source, keepingStrings: true).filter { !$0.isWhitespace }
                XCTAssertTrue(helper.contains(
                    #"funclampApplication()->XCUIApplication{letapp=XCUIApplication()app.launchEnvironment["LAMP_UI_TEST"]="1"returnapp}"#
                ), file.lastPathComponent)
            }
        }
        XCTAssertEqual(constructors, 1, "Use lampApplication() so the app skips the records move")
    }

    func testMoveTriggersStayConnected() throws {
        func code(_ path: String) throws -> String {
            let file = repositoryRoot.appendingPathComponent("Lamp Bible/" + path)
            return try strippingTrivia(String(contentsOf: file, encoding: .utf8)).filter { !$0.isWhitespace }
        }
        let app = try code("LampBibleApp.swift")
        XCTAssertTrue(app.contains("funccameToForeground(){ModuleDatabase.shared.conversionGate.setBackground(false)"))
        XCTAssertTrue(app.contains("funcwentToBackground(){ModuleDatabase.shared.conversionGate.setBackground(true)"))
        XCTAssertEqual(app.components(separatedBy: ".setBackground(").count, 3)
        let foreground = try XCTUnwrap(capture(#"funccameToForeground\(\)\{(.*?)privatestaticfuncwentToBackground"#,
                                               in: app).first?[1])
        XCTAssertTrue(foreground.contains("UserSettingsSyncManager.shared.startSync()"))
        XCTAssertTrue(foreground.contains("try?awaitSyncCoordinator.shared.syncAll()"))
        XCTAssertTrue(app.contains("guard!first||SyncCoordinator.shared.shouldTryFirstPasselse{return}"))
        let pass = try code("Data/Sync/LibraryPassController.swift")
        let run = try XCTUnwrap(capture(#"staticfuncrunIfMigrated\(storage:(.*?)privatestaticvargateWaiters"#,
                                        in: pass).first?[1])
        XCTAssertTrue(run.contains("atActiveEndpoint(storage,modules:.shared,checks:.shared,waiting:waiting,ready:{awaitSearchIndexMaintenance.waitUntilFinished()}"))
        XCTAssertTrue(run.contains("{begin()letpass="))
        XCTAssertTrue(run.contains("letarchiveRevision=storageisWebDAVModuleStorage&&!isInUse(at:storage)?knownArchiveRevision():nil"))
        XCTAssertTrue(run.contains("pass.runIfMigrated(conversion:.live,knownArchiveRevision:archiveRevision)"))
        let schedule = try XCTUnwrap(capture(#"staticfuncschedule\(onstorage:(.*?)staticfuncschedule\(after"#,
                                             in: pass).first?[1])
        XCTAssertTrue(schedule.contains("guardisActiveLibraryEndpoint(storage)else{return}tryawaitrunIfMigrated(storage:storage)"))
        let agent = try code("AgentRemote/AgentRemotePanel.swift")
        XCTAssertTrue(agent.contains("funcsendEdits()async{guardModuleDatabase.shared.isSyncClaimed,"))
        XCTAssertTrue(agent.contains("tryawaitSyncCoordinator.shared.syncAll(waiting:false)"))
        XCTAssertTrue(try code("View/DeckLibraryView.swift").contains("tryawaitsync.syncAll(waiting:false)"))
        let coordinator = try code("Data/Sync/SyncCoordinator.swift")
        XCTAssertTrue(coordinator.contains("run:{tryawaitself.syncAll(waiting:false)}"))
        // A test's coordinator has no business with the Keychain.
        XCTAssertTrue(coordinator.contains(
            "guarddatabase.isAppDatabase,letaddress=settings.webdavURLelse{returnnil}"
                + "returnWebDAVKeychain().read()?.password(forSavedAddress:address)"))
        XCTAssertTrue(coordinator.contains(
            "ifdatabase.isAppDatabase{tryWebDAVKeychain().save(password,forServerAt:url,insteadOf:settings.webdavURL){"
                + "tryuserDatabase.saveSyncSettings(updated)}}else"
        ))
        XCTAssertEqual(coordinator.components(separatedBy: "WebDAVKeychain()").count, 3)
        XCTAssertEqual(coordinator.components(
            separatedBy: "username:settings.webdavUsername,password:savedPassword)").count, 3)
        // Each with the server it was given, the switch's and the setup's.
        XCTAssertEqual(coordinator.components(
            separatedBy: "saveWebDAV(url:server.url,username:server.signInName,password:server.password)").count, 3)
        XCTAssertEqual(coordinator.components(separatedBy: "saveWebDAV(url:url,username:username,password:password)").count, 3)
        XCTAssertEqual(coordinator.components(separatedBy: "saveWebDAV(").count, 6)
        XCTAssertTrue(coordinator.contains("funcsyncNow()asyncthrows{tryawaitsyncAll(begin:retryMove)}funcsyncAll(waiting:Bool=true,"))
        XCTAssertTrue(coordinator.contains(
            "withSyncOperation(waiting:waiting){tryawaitrunPass(waiting:waiting&&!database.isSyncClaimed,begin:begin)}"
        ))
        XCTAssertTrue(coordinator.contains("iferrorisLibrarySyncPass.MovedButNotSynced{clearMoveOffer(at:endpoint.librarySource)}"))
        let settings = try code("View/SettingsView.swift")
        XCTAssertTrue(settings.contains("Button{Task{moduleSyncInProgress=truedo{tryawaitsyncCoordinator.syncNow()"))
        // The server tested is the one shown and switched to, and the sheet
        // is told how the switch ended.
        XCTAssertTrue(settings.contains("ifletserver=draft.connected{connectedSection(server)}"))
        XCTAssertTrue(settings.contains("Text(server.url)"))
        XCTAssertTrue(settings.contains("performSwitch(migrateData:choice.migrates,server:choice.server)"))
        XCTAssertTrue(settings.contains(
            "switchEnding=awaitSyncCoordinator.shared.runSwitch(to:newBackend,server:server,migrateData:migrateData)"
        ))
        // As the switch ended, never as things are now.
        XCTAssertTrue(settings.contains(
            "result:switchEnding?.result,destination:switchTarget,ending:switchEnding?.how,move:switchEnding?.move,"
                + "wipedLocal:switchWipesLocal,copiesLeft:switchEnding?.copiesLeft==true,"
                + "wipeUnfinished:switchEnding?.wipeUnfinished==true,"
        ))
        XCTAssertTrue(settings.contains("saving:{tryawaitSyncCoordinator.shared.keepForSetup($0)}"))
        // A saved password is shown, tested and saved only for its own server.
        XCTAssertTrue(settings.contains("WebDAVKeychain().read()?.password(forSavedAddress:provider.url)"))
        XCTAssertEqual(settings.components(separatedBy: "WebDAVKeychain()").count, 2)
        XCTAssertTrue(settings.contains("guard!isSaving,draft.isComplete()else{return}"))
        XCTAssertTrue(settings.contains(
            "letserver=draft.serverdo{tryawaitsyncCoordinator.setWebDAVSettings("
                + "url:server.url,username:server.signInName,password:server.password)onDone(true)}"))
        XCTAssertEqual(settings.components(separatedBy: "WebDAVPasswordField(draft:draft)").count, 3)
        let modules = try code("View/ModuleManagerView.swift")
        XCTAssertTrue(modules.contains("){syncAllModules()}.disabled(isSyncing)"))
        XCTAssertTrue(modules.contains("funcsyncAllModules(){isSyncing=trueTask{do{tryawaitSyncCoordinator.shared.syncNow()"))
    }

    func testSyncRecordsMoveIsEnabledOnlyOutsideXCTest() throws {
        let data = repositoryRoot.appendingPathComponent("Lamp Bible/Data")
        let file = data.appendingPathComponent("Sync/LibraryRecordsMove.swift")
        let code = try strippingTrivia(String(contentsOf: file, encoding: .utf8), keepingStrings: true)
        let enabled = try capture(#"\bstatic\s+let\s+enabled\s*=\s*([^\n]*)"#, in: code)
        XCTAssertEqual(enabled.map { $0[1].trimmingCharacters(in: .whitespaces) },
                       [#"["XCTestConfigurationFilePath", "LAMP_UI_TEST"].allSatisfy { ProcessInfo.processInfo.environment[$0] == nil }"#])
        func compact(_ name: String) throws -> String {
            let url = repositoryRoot.appendingPathComponent("Lamp Bible/" + name)
            return try strippingTrivia(String(contentsOf: url, encoding: .utf8)).filter { !$0.isWhitespace }
        }
        XCTAssertTrue(code.filter { !$0.isWhitespace }.contains(
            "staticfuncatLaunch()async{guardenabled,!ModuleDatabase.shared.isSyncClaimedelse{return}"
        ))
        let app = try compact("LampBibleApp.swift")
        XCTAssertTrue(app.contains("Task(priority:.utility){awaitPhoneLibrary.shared.removeTakenAlongNote()}"))
        XCTAssertTrue(app.contains("awaitSyncCoordinator.shared.launchTask?.valueawaitgate.pass()awaitSelf.realmMigration.valueawaitLibraryRecordsMove.atLaunch()LibraryOpening.open()SearchIndexMaintenance.start()ModuleSyncManager.shared.startReadingConflicts()"))
        // The search upkeep starts nowhere else, and the gate doesn't wait for it.
        XCTAssertEqual(app.components(separatedBy: "SearchIndexMaintenance").count, 2)
        XCTAssertFalse(try compact("Data/LibraryLaunchGate.swift").contains("SearchIndexMaintenance"))
        // Which nothing else starts for the app's own store.
        XCTAssertTrue(try compact("Data/ModuleSyncManager.swift").contains("staticletshared=ModuleSyncManager(database:.shared,readsConflicts:false)"))
        // Nothing but the person's confirmed tap goes past what can't move.
        XCTAssertTrue(app.contains(",action:openWithout)"))
        XCTAssertEqual(app.components(separatedBy: "openWithout").count, 5)
        let conversion = try compact("Data/LibraryConversion.swift")
        XCTAssertTrue(conversion.contains("awaitPhoneLibrary.launchTask.valueawaitSearchIndexMaintenance.waitUntilFinished()"))
        XCTAssertTrue(conversion.contains("guard!database.isSyncClaimed,database.claimedKinds.isSuperset"))
        XCTAssertFalse(conversion.contains("LibraryRecordsMove.atLaunch("))
        let database = try compact("Data/ModuleDatabase.swift")
        XCTAssertTrue(database.contains("if!readOnly,syncClaimed,LibraryRecordsMove.enabled||!isAppDatabase{repairSyncMarker()}"))
        XCTAssertTrue(database.contains(
            "privatevarisMarked:Bool{LibraryRecordsMove.isMarked(libraryAt:phone.library.rootURL,isApp:isAppDatabase)}"
        ))
        XCTAssertTrue(code.contains("(enabled || !isApp) && FileManager.default.fileExists(atPath: marker(in: root).path)"))
        XCTAssertTrue(database.contains("privatefuncopenRetired()throws->Bool{guardmigrate==nil,isMarkedelse{returnfalse}"))
        // One made anew at every launch must not set the app's preferences again.
        XCTAssertTrue(database.contains("letupdatePreferences=isAppDatabase&&!isRetired"))
        XCTAssertTrue(database.contains("guardLibraryRecordsMove.enabled||!isAppDatabaseelse{throwLibraryRecordsMove.Stop.disabled}"))
    }

    func testPersonalPassAndErasureBoundaries() throws {
        var erasers: [String] = []
        var clearers: [String] = []
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard ["erasePersonalData", "clearPendingErasure", "LampSyncLibraryPass", "LampSyncLibrarySide", "LampSyncBundleLedgers"]
                .contains(where: text.contains)
            else { continue }
            let code = try strippingTrivia(text)
            let passes = try capture(#"\bLampSyncLibraryPass\s*(?:\.\s*init\s*)?\("#, in: code)
            XCTAssertEqual(passes.count, file.lastPathComponent == "LibraryPassController.swift" ? 1 : 0, file.path)
            XCTAssertTrue(try capture(#"\bLampSyncBundleLedgers\s*\.\s*apply\s*\("#, in: code).isEmpty, file.path)
            XCTAssertTrue(try capture(#"\bLampSyncLibrarySide\s*(?:\.\s*init\s*)?\("#, in: code).isEmpty, file.path)
            var owner = ""
            for call in try capture(#"\bfunc\s+(\w+)\s*\(|\b(erasePersonalData|clearPendingErasure)\s*\("#, in: code) {
                if call[0].hasPrefix("func") { owner = "\(file.lastPathComponent):\(call[1])" }
                else if call[2] == "erasePersonalData" { erasers.append(owner) }
                else { clearers.append(owner) }
            }
        }
        XCTAssertEqual(erasers.sorted(), ["LibraryConversion.swift:eraseLibraryRows", "ModuleDatabase.swift:debugReset",
                                          "ModuleDatabase.swift:wipeAllSyncableData"])
        XCTAssertEqual(clearers.sorted(), erasers.sorted())
    }

    func testVersePreviewViewsDocumentUnreadablePassages() throws {
        for name in ["SearchView", "ToolPanelView", "ReadingsView", "ReaderView"] {
            let header = try viewSource(name).components(separatedBy: "\nimport ").first ?? ""
            XCTAssertTrue(header.contains("verse preview") && header.contains("read"), name)
        }
    }

    /// Count actual calls in the parity exercise, not a second hand-written
    /// list of names. Include extensions and flag overloads for explicit coverage.
    func testEveryTranslationAccessorHasAParityCall() throws {
        try checkParityCalls("TranslationReads")
    }

    func testTranslationResolutionStaysInResolver() throws {
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("LampTranslationID") || text.contains("complete") ||
                    text.contains("indexCatalog") || text.contains("translationsForIndex") ||
                    file.lastPathComponent == "BundledModuleDatabase.swift" else { continue }
            var code = try strippingTrivia(text)
            if file.lastPathComponent == "BundledModuleDatabase.swift" {
                let start = try XCTUnwrap(code.range(of: "class TranslationDatabase {")).lowerBound
                code = String(code[start...])
                let resolver = try XCTUnwrap(code.range(of: #"(?s)private func resolve\(.*?\n    \}"#,
                                                         options: [.regularExpression], range: nil))
                code.removeSubrange(resolver)
                XCTAssertTrue(try capture(#"(?<!func )\bisTranslationBundled\s*\(|\bcatalog\s*(?:\.\s*rows\s*)?\["#, in: code).isEmpty)
                XCTAssertEqual(try capture(#"catch\s+LampLibraryError\.moduleNotFound"#, in: code).count, 1)
            }
            if file.lastPathComponent != "PhoneLibrary.swift" {
                // UserDatabase's reading progress has an unrelated changes.complete.
                if file.lastPathComponent == "UserDatabase.swift" {
                    code = code.replacingOccurrences(of: "changes.complete", with: "")
                }
                XCTAssertTrue(try capture(#"\.\s*complete\b|\btranslationsForIndex\b|\bindexCatalog\b"#, in: code).isEmpty, file.path)
            }
            XCTAssertTrue(try capture(#"\bLampTranslationID\s*\.\s*held\s*\("#, in: code).isEmpty, file.path)
        }
    }

    func testTranslationProductionRequiresCoreProbe() throws {
        let data = repositoryRoot.appendingPathComponent("Lamp Bible/Data")
        let phone = try strippingTrivia(String(contentsOf: data.appendingPathComponent("PhoneLibrary.swift"), encoding: .utf8))
        let initializer = try XCTUnwrap(capture(#"init\(rootURL:.*?\n    \}"#, in: phone, acrossLines: true).first?[0])
        let compact = initializer.filter { !$0.isWhitespace }
        let defaultProbe = "probe:@escaping@Sendable(LampLibrary,String)throws->Bool={try$0.installedDatabaseExists(moduleID:$1)}"
        XCTAssertTrue(compact.contains(defaultProbe))
        XCTAssertTrue(compact.contains("self.probe={tryprobe(library,$0)}"))
        XCTAssertTrue(phone.contains("static let shared = PhoneLibrary()"))
    }

    /// Scan direct members regardless of indentation, modifiers, attributes
    /// or generic parameters. Keep duplicates so an overload needs its own row.
    private func translationMembers(in source: String) throws -> [String] {
        let code = try strippingTrivia(source)
        let pattern = #"\b(?:class|extension)\s+`?TranslationDatabase`?\b[^{]*\{|[{}]|\b(?:func|var)\s+`?(\w+)"#
        var members: [String] = []
        var depth = 0
        for token in try capture(pattern, in: code) {
            if token[0].hasSuffix("{") {
                if depth > 0 || token[0] != "{" { depth += 1 }
            } else if token[0] == "}" {
                if depth > 0 { depth -= 1 }
            } else if depth == 1 {
                members.append(token[1])
            }
        }
        return members
    }

    func testTranslationMatrixCountsMemberForms() throws {
        let declarations = """
            class TranslationDatabase {
                func generic<T>(_ id: T) {}
                public final func modified(_ id: String) {}
                @MainActor func attributed() {}
                var computed: String {
                    func local() {}
                    return "}"
                }
            }
            extension TranslationDatabase { func added() {} }
            struct Other { var unrelated: Int }
            """
        XCTAssertEqual(try translationMembers(in: declarations), ["generic", "modified", "attributed", "computed", "added"])
    }

    /// The KJV's own notice goes out in the app, for the copy inside it and
    /// for the download.
    func testTheAppCarriesTheKJVsNotice() throws {
        let file = try XCTUnwrap(Bundle.main.url(
            forResource: "CrossWire-KJV-v3.1-NOTICE", withExtension: "txt",
            subdirectory: "Resource Files/Third Party Licenses"
        ))
        let notice = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(notice.contains("either inside the app or as a download"))
        let hashes = try ["as downloaded", "inside the app"].map { copy in
            try XCTUnwrap(capture("Converted JSON SHA-256, \(copy): ([0-9a-f]{64})(?![0-9A-Za-z])", in: notice).first?[1], copy)
        }
        XCTAssertNotEqual(hashes[0], hashes[1])
    }

    func testTranslationAccessorMatrixMatchesSource() throws {
        var members: [String] = []
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("TranslationDatabase") { members += try translationMembers(in: text) }
        }
        // Only this field, these helpers and operations without an ID
        // are outside the matrix. Exempt one declaration per entry.
        let excluded = [
            "index", "resolve", "route", "shape", "counts", "allTranslations", "analyze", "share",
            "forgetCoverage", "forgetAbsences", "installedTranslationIDs", "getAllTranslations",
            "translationsForSearch", "unreadableTranslations"
        ]
        let tests = repositoryRoot.appendingPathComponent("Lamp BibleTests/TranslationReadsTests.swift")
        let source = try strippingTrivia(String(contentsOf: tests, encoding: .utf8), keepingStrings: true)
        let matrix = try XCTUnwrap(capture(#"func testTranslationAccessorMatrix\(.*?\n    \}"#, in: source, acrossLines: true).first?[0])
        let rows = try capture(#"check\("(\w+)","#, in: matrix).map { $0[1] }
        XCTAssertFalse(rows.isEmpty)
        XCTAssertEqual(members.sorted(), (rows + excluded).sorted())
    }

    func testTranslationPublicationRechecksSceneAndCoverage() throws {
        let reader = try strippingTrivia(viewSource("ReaderView"))
        let receive = try XCTUnwrap(capture(#"publisher\(for: \.translationsDidChange\).*?\n        \}"#,
                                            in: reader, acrossLines: true).first?[0])
        for step in ["Self.sceneReplacement(", "waitingTranslationId = replacement.scene.waiting",
                     "replaceTranslation(with: arrived, waitingFor: replacement.scene.waiting,",
                     "next: passage.fetch, landing: passage.landing"] {
            XCTAssertTrue(receive.contains(step), step)
        }
        let load = try XCTUnwrap(capture(#"private func load\(.*?\n    \}"#, in: reader, acrossLines: true).first?[0])
        XCTAssertTrue(load.contains("replaceTranslation(with: fallback, waitingFor: waiting, next: next,"))
        let replace = try XCTUnwrap(capture(#"private func replaceTranslation\(.*?\n    \}"#, in: reader, acrossLines: true).first?[0])
        for step in ["translationId = translation.id", "waitingTranslationId = waiting"] {
            XCTAssertTrue(replace.contains(step), step)
        }
        XCTAssertTrue(receive.contains("Self.sceneTranslationUpdate("))
        XCTAssertTrue(reader.contains("let scene = Self.openingTranslation("))
        // Another reader in the window, or the window, can change it first.
        XCTAssertTrue(receive.contains("guard !showSceneTranslation() else { return }"))
        XCTAssertTrue(reader.contains(".onChange(of: translationId) { showSceneTranslation() }"))
        XCTAssertTrue(receive.contains("translationId = update"))
        XCTAssertTrue(receive.contains("fetch.shouldReload(for: update == nil ? notice.object : nil, translationId: previous)"))
        XCTAssertTrue(receive.contains("fetch.renamed(to:"))
        XCTAssertTrue(reader.contains("database.covers(place.book, translationId: place.translationId) == false"))
        XCTAssertTrue(reader.contains("covers(book, translationId: $0.id) == true"))
        XCTAssertTrue(reader.contains("covers(book, translationId: translationId) == false"))
    }

    /// The place a scroll by hand leaves is checked against the passage first.
    func testAScrollIsKeptOnlyInThePassageShown() throws {
        let reader = try strippingTrivia(viewSource("ReaderView"))
        let commit = try XCTUnwrap(capture(#"func commitVisibleVerseIfNeeded.*?\n    \}"#, in: reader, acrossLines: true).first?[0])
        let check = try XCTUnwrap(commit.range(of: "guard loadState.isPlace(verseId, translationId: translationId) else"))
        XCTAssertLessThan(check.upperBound, try XCTUnwrap(commit.range(of: "currentVerseId = verseId")).lowerBound)
    }

    /// The verse a jump went to is kept once it ends, and a jump is measured
    /// in this reader's own text, not that of the reader opened last.
    func testAJumpIsMeasuredInItsOwnReaderAndItsVerseKept() throws {
        let reader = try strippingTrivia(viewSource("ReaderView"))
        let finish = try XCTUnwrap(capture(#"private func finishScroll\(\).*?\n    \}"#, in: reader, acrossLines: true).first?[0])
        for step in ["let verse = loadState.finishScroll()", "currentVerseId = verse", "updateCurrentPosition(to: verse)"] {
            XCTAssertTrue(finish.contains(step), step)
        }
        XCTAssertFalse(reader.contains("readerTextTop"))
        XCTAssertFalse(reader.contains("ScrollSyncCoordinator.shared.readerScrollView"))
        XCTAssertTrue(reader.contains("ScrollSyncCoordinator.textTop(of: positionTracker.textView, in: $0)"))
    }

    /// Every jump asked of the reader leaves a plan reading that hasn't the
    /// verse, before it looks for the verse in the text on screen.
    func testAJumpOutsideAPlanReadingLeavesIt() throws {
        let reader = try strippingTrivia(viewSource("ReaderView"))
        let jump = try XCTUnwrap(capture(#"onChange\(of: requestScrollToVerseId\).*?\n                \}"#,
                                         in: reader, acrossLines: true).first?[0])
        let leave = try XCTUnwrap(jump.range(of: "exitPlanMode(at: verseId)"))
        XCTAssertTrue(jump[..<leave.lowerBound].contains("withinReading: isWithinCurrentPlanReading(verseId)"))
        for step in ["positionTracker.positions[verseId]", "Self.nearestVerse(to: verseId", "loadVerses("] {
            XCTAssertLessThan(leave.upperBound, try XCTUnwrap(jump.range(of: step)).lowerBound, step)
        }
    }

    /// The question about an offered module goes when its scene is put away
    /// too, which is no time to open the drop folder's sheet.
    func testTheDropFolderFollowsTheQuestionOnlyInFront() throws {
        let content = try strippingTrivia(viewSource("ContentView"))
        let change = try XCTUnwrap(capture(#"onChange\(of: OfferedModuleQuestion\.shared\.prompt\).*?\n            \}"#,
                                           in: content, acrossLines: true).first?[0])
        XCTAssertTrue(change.contains("if prompt == nil, scenePhase == .active { Task { await offerDropFolderImport() } }"))
        // An alert of the app's own is in another window, which the probe
        // under the question can't see.
        XCTAssertTrue(try strippingTrivia(viewSource("OfferedModules")).contains("presentations.isCovered || TopAlert.isUp"))
    }

    /// The old app's choices are read after the gate, so its translation is
    /// looked up in the library, and before a sync pass can start.
    func testTheRealmImportRunsBetweenTheGateAndTheFirstPass() throws {
        let app = try strippingTrivia(String(
            contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible/LampBibleApp.swift"), encoding: .utf8
        )).filter { !$0.isWhitespace }
        XCTAssertTrue(app.contains("awaitgate.pass()awaitSelf.realmMigration.valueawaitLibraryRecordsMove.atLaunch()"))
        // Made where it is awaited, so nothing else can start it sooner.
        XCTAssertEqual(app.components(separatedBy: "realmMigration").count, 3)
        XCTAssertTrue(app.contains("privatestaticletrealmMigration=Task.detached(priority:.userInitiated){"
            + "guardRealmMigrator.hasLegacyFileelse{return}_=BundledModuleDatabase.shared"
            + "awaitPhoneLibrary.waitForLaunch()RealmMigrator.migrateIfNeeded()}"))
        var imports: [String] = [], openings: [String] = []
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            imports += try capture(#"\bRealmMigrator\s*\.\s*migrateIfNeeded\b"#, in: source).map { _ in file.lastPathComponent }
            openings += try capture(#"\bLibraryOpening\s*\.\s*open\b"#, in: source).map { _ in file.lastPathComponent }
        }
        XCTAssertEqual(imports, ["LampBibleApp.swift"])
        // Opening the library lets the sync that waited for it go ahead.
        XCTAssertEqual(openings, ["LampBibleApp.swift"])
    }

    func testCatalogWaitIsBoundedBeforeIndexAndReader() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/LampBibleApp.swift")
        let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
        let wait = try XCTUnwrap(source.range(of: #"if !\(await PhoneLibrary\.waitForLaunch\(\)\) \{\s*pendingListing = PhoneLibrary\.launchTask\s*\}"#,
                                              options: .regularExpression))
        for step in ["LibraryOpening.prepareTranslationIndexes(afterTimeout: pendingListing)", "StrongsIndex.shared.prepare(", "isReady = true"] {
            XCTAssertLessThan(wait.upperBound, try XCTUnwrap(source.range(of: step)).lowerBound, step)
        }
    }

    /// A new text read needs a thread audit, including calls through a
    /// local variable. This counts calls, it cannot follow a moved closure.
    func testTranslationTextReadSites() throws {
        let calls = #"\.\s*(?:getVerses?|getChapters?|getVerseRange(?:Stats)?|getVerseTexts|searchAllTranslations|searchVersesByStrongs|countStrongsOccurrences|analyzeStrongs(?:ByReadingEveryVerse)?|strongsReferences|getHeadingsForChapter|verseSource)\s*\("#
        var counts: [String: Int] = [:]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in files where !["BundledModuleDatabase.swift", "TranslationReads.swift"].contains(file.lastPathComponent) {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.range(of: calls, options: .regularExpression) != nil else { continue }
            let count = try capture(calls, in: strippingTrivia(text)).count
            if count > 0 { counts[file.lastPathComponent] = count }
        }
        XCTAssertEqual(counts, [
            "ChapterListView.swift": 1, "DevotionalView.swift": 1, "HighlightStore.swift": 1, "LexiconView.swift": 3,
            "ModuleSearch.swift": 3, "NotesAndHighlightsView.swift": 1, "ReaderView.swift": 4, "ReadingsView.swift": 1, "SearchView.swift": 6,
            "StrongsAnalysisView.swift": 9, "StrongsIndex.swift": 1, "ToolPanelView.swift": 3, "ViewModel.swift": 1
        ])
        let data = repositoryRoot.appendingPathComponent("Lamp Bible/Data")
        let highlight = try strippingTrivia(String(contentsOf: data.appendingPathComponent("HighlightStore.swift"), encoding: .utf8))
        XCTAssertTrue(highlight.contains("@concurrent nonisolated func length(translation:"))
        let unified = try strippingTrivia(String(contentsOf: data.appendingPathComponent("BundledModuleDatabase.swift"), encoding: .utf8))
        XCTAssertEqual(try capture(#"request: \.text\b"#, in: unified).count, 13)
        XCTAssertTrue(unified.contains("if request == .text && Thread.isMainThread {"))
        XCTAssertTrue(unified.contains("assertionFailure("))
        XCTAssertFalse(unified.contains("userDb.get"))
        XCTAssertEqual(try capture(#"\b(?:userDb|store)\s*\.\s*read\s*[(\{]"#, in: unified).count, 0)
    }

    /// Pin local aliases by file and count. This is a tripwire, not proof
    /// of the receiver's type or that a call goes through the claim.
    func testTranslationRegistryReceivers() throws {
        var calls: [String: [String]] = [:]
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("getTranslation") || source.contains("getAllTranslations") else { continue }
            let found = try registryReceivers(in: strippingTrivia(source))
            if !found.isEmpty { calls[file.lastPathComponent] = found }
        }
        XCTAssertEqual(calls, [
            // TranslationDatabase parameters and local bindings.
            "LampBibleApp.swift": ["database.getTranslation"],
            "ReaderPlaces.swift": ["database.getTranslation", "database.getTranslation"],
            "CommentaryLanding.swift": ["database.getTranslation"],
            "ModuleSearch.swift": ["translationDb.getAllTranslations"],
            "BiblesView.swift": ["database.getAllTranslations"],
            // PhoneCommentaries.prepare runs on the concurrent executor.
            "CommentariesView.swift": ["database.getAllTranslations", "database.getTranslation"],
            "StrongsAnalysisView.swift": Array(repeating: "database.getAllTranslations", count: 4),
            // The two sides of the facade.
            "StrongsIndex.swift": ["database.getAllTranslations", "database.getTranslation"],
            "RealmMigrator.swift": ["translations.getAllTranslations"],
            "ReaderView.swift": Array(repeating: "database.getTranslation", count: 4),
            "BundledModuleDatabase.swift": ["reads.getAllTranslations"],
            "ModuleDatabase.swift": ["TranslationRows.getAllTranslations"],
            // Preflight's inventory of rows that have yet to move, and the import's.
            "LibraryConversionPreflight.swift": ["database.getAllTranslations"],
            "ModuleSyncManager.swift": ["reads.getAllTranslations", "BundledModuleDatabase.shared.getAllTranslations"]
        ])
    }

    private func registryReceivers(in code: String) throws -> [String] {
        let pattern = #"(\b\w+(?:\s*\.\s*\w+)*)?\s*\.\s*(getTranslation(?=\s*\(\s*id\s*:)|(?:getAllTranslations|getTranslationsByLanguage|getTranslationBooks?)(?=\s*\())"#
        return try capture(pattern, in: code).compactMap { match in
            let receiver = match[1].filter { !$0.isWhitespace }
            if receiver == "TranslationDatabase.shared" || receiver.hasSuffix(".translations") { return nil }
            return receiver + "." + match[2]
        }
    }

    func testTranslationRegistryGuardFlagsAliases() throws {
        XCTAssertEqual(try registryReceivers(in: """
            try database.getTranslation(id: id)
            try userDb
                .getAllTranslations()
            try db.getTranslationsByLanguage("en")
            try local.getTranslationBook(translationId: id, bookNumber: 1)
            try local.getTranslationBooks(translationId: id)
            try TranslationDatabase.shared.getTranslation(id: id)
            try store.translations.getAllTranslations()
            """), ["database.getTranslation", "userDb.getAllTranslations", "db.getTranslationsByLanguage",
                   "local.getTranslationBook", "local.getTranslationBooks"])
    }

    func testTranslationSearchCannotSilentlySkipFiles() throws {
        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/TranslationReads.swift")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("ifUnavailable"))
    }

    func testTranslationReadsStayBehindClaim() throws {
        let owners = ["TranslationReads.swift", "TranslationCatalog.swift", "ModuleRebuild.swift",
                      "ConversionInventory.swift", "BundledModuleDatabase.swift", "StrongsIndex.swift"]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in files where !owners.contains(file.lastPathComponent) {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.localizedCaseInsensitiveContains("translation") else { continue }
            var code = try strippingTrivia(text, keepingStrings: true)
            if file.lastPathComponent == "ModuleModels.swift" {
                code = code.replacingOccurrences(of: "SELECT book, chapter, text\n            FROM translation_verses", with: "")
            }
            if file.lastPathComponent == "ModuleDatabase.swift" {
                // Explicit old inventory used by sync before a claim.
                for name in ["getTranslation", "getAllTranslations"] {
                    code = code.replacingOccurrences(of: "TranslationRows.\(name)(", with: "")
                }
            }
            // Preflight reads the old inventory before a claim.
            if file.lastPathComponent == "LibraryConversionPreflight.swift" {
                code = code.replacingOccurrences(of: ".getAllTranslations(bundledOnly:", with: "")
            }
            XCTAssertEqual(try translationBypasses(in: code), [], file.lastPathComponent)
        }
    }

    private func translationBypasses(in code: String) throws -> [String] {
        let patterns = [
            #"(?i:(?<!DELETE )\b(?:FROM|JOIN)\s+["\x60\[]?(?:\w+\.)?(?:translations|translation_(?:books|verses|headings)(?:_fts)?)\b)"#,
            #"\bTranslation(?:Verse|Heading|Book|Module)\s*\.\s*(?:fetch\w*|filter|all|order|select)\b"#,
            #"\b(?:TranslationRows|TranslationVerseSearch|StrongsVerseQuery)\s*\."#,
            #"\bread(?:ForListing)?\s*\(\s*moduleID:[^,]+,\s*kind:\s*\.translation\b"#,
            #"\bLampModuleSearch\s*\.\s*verses\s*\("#,
            #"\bModuleDatabase\s*\.\s*shared\s*\.\s*get(?:Verse\w*|Chapter\w*|Translation(?:Books?)?)\s*\("#,
            #"\.\s*getAllTranslations\s*\(\s*bundledOnly\s*:"#
        ]
        return try capture(patterns.joined(separator: "|"), in: code).map { $0[0] }
    }

    func testTranslationGuardCatchesLegacyReads() throws {
        for sample in ["SELECT * FROM translation_verses", "JOIN main.translation_books", "TranslationHeading.filter(",
                       "TranslationRows.getVerse(", "phone.read(moduleID: id, kind: .translation)",
                       "LampModuleSearch.verses(in: db", "ModuleDatabase.shared.getChapter(",
                       "ModuleDatabase.shared.getTranslation(id: id)", "db.getAllTranslations(bundledOnly: false)"] {
            XCTAssertFalse(try translationBypasses(in: sample).isEmpty, sample)
        }
    }

    func testEveryQuizAccessorHasAParityCall() throws {
        try checkParityCalls("QuizReads")
    }

    func testEveryPlanAccessorHasAParityCall() throws {
        try checkParityCalls("PlanReads")
    }

    func testEveryDictionaryAccessorHasAParityCall() throws {
        try checkParityCalls("DictionaryReads")
    }

    private func checkParityCalls(_ facade: String) throws {
        let files = try swiftFiles(under: "Lamp Bible")
        var accessors: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains(facade) else { continue }
            let source = try strippingTrivia(text)
            // Stop at the matching brace, including one-line extensions.
            let declaration = try NSRegularExpression(pattern: #"\b(?:enum|struct|class|extension)\s+\#(facade)\b[^{]*\{"#)
            for match in declaration.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                let start = try XCTUnwrap(Range(match.range, in: source)).upperBound
                var depth = 1
                let body = source[start...].prefix { character in
                    if character == "{" { depth += 1 }
                    if character == "}" { depth -= 1 }
                    return depth > 0
                }
                let visible = String(body).replacingOccurrences(
                    of: #"\bprivate\s+func\s+(?:read|summary|modules|installedPlans|header|listing|withBook|folders)\b"#, with: "", options: .regularExpression
                )
                accessors += try accessorSignatures(in: visible, declarations: true)
            }
        }
        let test = repositoryRoot.appendingPathComponent("Lamp BibleTests/\(facade)Tests.swift")
        let source = try strippingTrivia(String(contentsOf: test, encoding: .utf8))
        let list = try XCTUnwrap(capture(#"private func answers\b.*?\n    \}"#, in: source, acrossLines: true).first?[0])
        let calls = try accessorSignatures(in: list, declarations: false)
        XCTAssertFalse(accessors.isEmpty)
        XCTAssertEqual(accessors.sorted(), Set(calls).sorted(), "Exercise each \(facade) function in answers")
    }

    // Compare full Swift names, including external labels and defaulted
    // arguments. Keep duplicate declarations so a type-only overload fails
    // closed until it has its own parity check.
    private func accessorSignatures(in source: String, declarations: Bool) throws -> [String] {
        let prefix = declarations ? #"\bfunc\s+"# : #"\b(?:reads|QuizReads|PlanReads|DictionaryReads|BookReads|CommentaryReads|TranslationReads)\s*\.\s*"#
        let function = prefix + #"(\w+)\s*(?:<[^>]+>)?\s*\(((?:[^()]|\([^()]*\))*)\)"#
        return try capture(function, in: source).map { match in
            let arguments = match[2].trimmingCharacters(in: .whitespacesAndNewlines)
            // A chapter pair in a parameter type is one argument.
            let flat = arguments.replacingOccurrences(of: #"\([^()]*\)"#, with: "()", options: .regularExpression)
            let labels = flat.split(separator: ",").map { argument in
                let words = argument.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard words.count == 2, let label = words[0].split(whereSeparator: \.isWhitespace).first
                else { return "_:" }
                return "\(label):"
            }
            return "\(match[1])(\(labels.joined()))"
        }
    }

    /// A reader lays itself out round typing in its own notes and Chat: each
    /// takes the focus that reader watches, not the one kept for the rest.
    func testAReadersNotesAndChatShareItsOwnFocus() throws {
        let reader = try strippingTrivia(viewSource("SplitReaderView"))
        XCTAssertTrue(reader.contains("@StateObject private var noteEditorFocus = NoteEditorFocus()"))
        XCTAssertTrue(reader.contains("noteEditorFocus: noteEditorFocus"))
        let panel = try strippingTrivia(viewSource("ToolPanelView"))
        XCTAssertTrue(panel.contains("focus: noteEditorFocus,"))
        var shared: [String: Int] = [:]
        for file in try swiftFiles(under: "Lamp Bible") {
            let count = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
                .components(separatedBy: "NoteEditorFocus.shared").count - 1
            if count > 0 { shared[file.lastPathComponent] = count }
        }
        // What each has unless given one.
        XCTAssertEqual(shared, ["ToolPanelView.swift": 1, "TipTapPage.swift": 1, "AgentRemotePanel.swift": 1])
    }

    /// Highlights are one reader's, and each `SplitReaderView` is a reader. A
    /// second made for part of one would draw, or mark, another set.
    func testOnlyASplitReaderMakesAReadersHighlights() throws {
        var made: [String: Int] = [:]
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("HighlightManager") else { continue }
            let code = try strippingTrivia(text)
                .replacingOccurrences(of: #"(?s)#Preview\b[^{]*\{.*?\n\}"#, with: "", options: .regularExpression)
            let count = try capture(#"\bHighlightManager\s*(?:\.\s*init\s*)?\(|:\s*HighlightManager\??\s*=\s*\.\s*init\s*\("#, in: code).count
            if count > 0 { made[file.lastPathComponent] = count }
        }
        XCTAssertEqual(made, ["SplitReaderView.swift": 1])

        // `ChapterTextView` does without one in a test, and then marks nothing.
        let text = try XCTUnwrap(capture(#"\bChapterTextView\(\s*verses:.*?scrollToVerseId:"#,
                                         in: strippingTrivia(viewSource("ReaderView")), acrossLines: true).first?[0])
        XCTAssertTrue(text.contains("highlightManager: highlightManager,"))
    }

    /// What Module Manager does to a set goes straight to the store, so it
    /// tells the open readers.
    func testModuleManagerTellsReadersOfASetsNewNameAndDeletion() throws {
        let source = try strippingTrivia(viewSource("ModuleManagerView"))
        for (function, write) in [("func save\\(_ module: Module, in", "store.rename("),
                                  ("fileprivate func perform\\(\\)", "try await perform(in: .shared")] {
            let body = try XCTUnwrap(capture(function + #".*?\n    \}"#, in: source, acrossLines: true).first?[0])
            let written = try XCTUnwrap(body.range(of: write))
            XCTAssertTrue(body[written.upperBound...].contains("await HighlightWrites.shared.externalChange()"), function)
        }
    }

    /// A test can't make the app's own highlight writes, and gives others a
    /// notification centre of its own. The app's hear the one syncs post to.
    func testTheAppsHighlightsHearSyncsNotices() throws {
        let source = try strippingTrivia(String(
            contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible/Data/HighlightWrites.swift"), encoding: .utf8
        ))
        XCTAssertTrue(source.contains("notices ?? (isAppDatabase ? .default : nil)"))
    }

    /// Add Note names the verse whole, and moves the place to its chapter
    /// before the panel is asked for its note.
    func testAddNoteCarriesTheWholeReference() throws {
        XCTAssertTrue(try strippingTrivia(viewSource("ReaderView")).contains("onVerseAction?(verse.ref, .addNote)"))
        let split = try strippingTrivia(viewSource("SplitReaderView"))
        let action = try XCTUnwrap(capture(#"case \.addNote:.*?case \.highlight:"#, in: split, acrossLines: true).first?[0])
        XCTAssertTrue(action.contains("currentVerseId = Self.place(addingNoteTo: verse, reading: currentVerseId)"))
        XCTAssertTrue(action.contains("pendingAddNoteVerse = verse"))
        XCTAssertTrue(split.contains(
            ".modifier(AddNoteRequest(verse: $pendingAddNoteVerse, place: currentVerseId, isPanelVisible: notesPanelVisible))"
        ))
    }

    /// Both sheets about a note's verses offer the note in the way, and
    /// open it as `testEditingTheNoteInTheWayOpensIt` does.
    func testBothVerseSheetsOpenTheNoteInTheWay() throws {
        let source = try strippingTrivia(viewSource("ToolPanelView"), keepingStrings: true)
        for overlap in ["overlappingSection", "editOverlappingSection"] {
            XCTAssertEqual(try capture(
                #"if let \#(overlap) \{\s*Section \{\s*Button \{[^}]*notesPane\.editInstead\(\#(overlap)\)\s*\} label: \{\s*Label\("Edit existing note instead""#,
                in: source, acrossLines: true
            ).count, 1, overlap)
        }
    }

    /// A psalm's title, verse 0, has the chapter note: the add menu offers
    /// no verse note there, and a range starts at a verse.
    func testTheAddNoteMenuOffersNoNoteOnVerseZero() throws {
        let panel = try strippingTrivia(viewSource("ToolPanelView"))
        XCTAssertEqual(try capture(#"if currentVerse > 0 \{\s*Button \{\s*openNote\(forVerse: currentVerse\)"#, in: panel).count, 1)
        XCTAssertEqual(try capture(#"openNote\(forVerse: currentVerse\)"#, in: panel).count, 1)
        XCTAssertEqual(try capture(#"newVerseStart = max\(currentVerse, 1\)"#, in: panel).count, 1)
        XCTAssertEqual(try capture(#"newVerseStart = currentVerse"#, in: panel).count, 0)
    }

    /// A scroll asks whether an open note keeps the place before it moves
    /// it, and the note's closing lets the verse that waited take it.
    func testAScrollDoesNotMoveThePlaceFromAnOpenNote() throws {
        let source = try strippingTrivia(viewSource("ReaderView"))
        let commit = try XCTUnwrap(capture(#"private func commitVisibleVerseIfNeeded\(.*?\n    \}"#, in: source, acrossLines: true).first?[0])
        XCTAssertEqual(try capture(
            #"guard !verseSource\.keepsPlace\(currentVerseId, from: verseId\) else \{ return \}.*currentVerseId = verseId"#,
            in: commit, acrossLines: true
        ).count, 1)
        XCTAssertTrue(source.contains(
            ".modifier(PlaceAfterNote(source: verseSource, place: { currentVerseId }, isReplaced: { [positions] in\n"
                + "            positions.contains { $0.navigator?.hasVerseLink(inPlaceOf: $0.page) == true }\n"
                + "        }, take: commitVisibleVerseIfNeeded) {\n"
                + "            currentVerseId = $0\n"
        ))
        // A note left open under another tool, or under Chat, keeps nothing.
        XCTAssertTrue(try strippingTrivia(viewSource("ToolPanelView")).contains(
            "editingNoteSectionId != nil && panelMode == .notes && !pane.study.isChatOpen"
        ))
    }

    /// Publishing the passage before asking for its marks lets SwiftUI
    /// draw the words once without them. Both sorts of navigation wait.
    func testReaderWaitsForMarksBeforePublishingThePassage() throws {
        let source = try strippingTrivia(viewSource("ReaderView"))
        let load = try XCTUnwrap(capture(#"private func load\(_ destination: VerseFetch\?.*?\n    \}"#,
                                         in: source, acrossLines: true).first?[0])
        XCTAssertTrue(load.contains("await Self.publish("))
        XCTAssertFalse(load.contains("loadState.finish("))
        // Whichever reader the window's place is, its marks are its own.
        XCTAssertTrue(load.contains("\n        highlightManager.beginTranslation(fetch.place.translationId)"))
        // The one place a reading is marked read is where its verses land.
        XCTAssertTrue(load.contains("markRead: markRead"))
        XCTAssertEqual(try capture(#"addCompletedReading\("#, in: source).count, 1)
        let plan = try XCTUnwrap(capture(#"private func loadPlanReading\(.*?\n    \}"#, in: source, acrossLines: true).first?[0])
        XCTAssertTrue(plan.contains("opening: reading.id"))
        let publish = try XCTUnwrap(capture(#"static func publish\(.*?\n    \}"#,
                                            in: source, acrossLines: true).first?[0])
        let marks = try XCTUnwrap(publish.range(of: "await highlightManager.loadHighlights("))
        let finish = try XCTUnwrap(publish.range(of: "state.wrappedValue.finish("))
        XCTAssertLessThan(marks.lowerBound, finish.lowerBound)
        XCTAssertTrue(publish[..<marks.lowerBound].contains("case .plan, .inPlace:"))
        XCTAssertTrue(publish[marks.upperBound...].contains("state.wrappedValue.isCurrent(generation)"))
    }

    // Check the transaction, not just the file. The same files also write
    // unrelated kinds. Keep the few shared helpers and pre-claim migrations
    // below pinned to the exact matches, in order.
    func testPersonalWritesCheckTheClaimInTheirTransaction() throws {
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.range(of: #"(?i)\b(insert|update|delete|replace)\b|\bdb\b|\.\s*delete(?:One|All)\b|"\s*\+|\.\s*(?:appending|joined)\b|\bformat\s*:"#,
                             options: .regularExpression) != nil else { continue }
            let source = try strippingTrivia(text, keepingStrings: true)
            XCTAssertEqual(try personalWriteBypasses(source, file.lastPathComponent), [], file.lastPathComponent)
        }
    }

    // Fold common literal SQL builders before checking the target. This is
    // a source guard, not data flow analysis. It follows the connection
    // named db and cannot resolve aliases or values built in other statements.
    private func foldingSQLLiterals(_ text: String) throws -> String {
        let source = NSMutableString(string: text)
        let literal = #""(?:\\.|[^"\\\r\n])*""#
        let list = #"\#(literal)(?:\s*,\s*\#(literal))*"#
        let builders = try NSRegularExpression(pattern: [
            #"\[\s*(\#(list))\s*,?\s*\]\s*\.\s*joined\s*\(\s*(?:separator:\s*(\#(literal)))?\s*\)"#,
            #"\bString\s*\(\s*format:\s*(\#(literal))\s*,\s*(\#(list))"#,
        ].joined(separator: "|"))
        let range = NSRange(text.startIndex..., in: text)
        for match in builders.matches(in: text, range: range).reversed() {
            func value(_ index: Int) -> String {
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : source.substring(with: range)
            }
            let joined = match.range(at: 1).location != NSNotFound
            let parts = try capture(literal, in: value(joined ? 1 : 4)).map { String($0[0].dropFirst().dropLast()) }
            if joined {
                let separator = value(2).dropFirst().dropLast()
                source.replaceCharacters(in: match.range, with: "\"" + parts.joined(separator: String(separator)) + "\"")
            } else {
                var format = value(3)
                for part in parts {
                    guard let slot = format.range(of: "%@") else { break }
                    format.replaceSubrange(slot, with: part)
                }
                source.replaceCharacters(in: match.range, with: format)
            }
        }
        return (source as String)
            .replacingOccurrences(of: #"\.\s*appending\s*\(\s*(\#(literal))\s*\)"#,
                                  with: " + $1", options: .regularExpression)
            .replacingOccurrences(of: #""\s*\+\s*""#, with: "", options: .regularExpression)
    }

    private func personalWriteBypasses(_ text: String, _ file: String) throws -> [String] {
        let source = try foldingSQLLiterals(text)
        let tables = [
            "modules", "note_entries", "devotional_entries", "devotional_media",
            "devotional_subscriptions", "devotional_publications", "devotional_collection_changes",
            "highlight_sets", "highlights", "highlight_themes", "personal_sync_ledger",
            #"sync_pending_\w+"#
        ]
        let verb = #"(?:INSERT(?:\s+OR\s+\w+)?\s+INTO|REPLACE\s+INTO|UPDATE(?:\s+OR\s+\w+)?|DELETE\s+FROM)"#
        let quote = #"[\"'`\[]?"#
        let schema = #"(?:\#(quote)\w+["'`\]]?\s*\.\s*)?"#
        let target = #"(?:(?:\#(tables.joined(separator: "|")))\b|\\\([^)]+\)|"\s*\+\s*\w+|%(?:\d+\$)?@)"#
        // Literal builders have already been folded. A computed next part
        // can supply the whole table name, including after a join separator.
        let joined = #",(?=(?:[^\[\]]|\[[^\]]*\])*\]\s*\.\s*joined\s*\()"#
        let built = #""\s*(?:\.\s*appending\s*\(|\#(joined))(?=\s*[^"\s\]])"#
        let sql = #"(?i:\b\#(verb)(?:\s+\\?\#(schema)\\?\#(quote)\#(target)|\s*\#(built)))"#
        let receiver = #"(?:\bTable\s*\(\s*"\w+"\s*\)|\b\w+|\))?"#
        let records = #"(?:\#(receiver)\s*\.\s*|\b)(?:insert|inserted|save|saved|update|upsert|(?:insert|upsert|update)AndFetch|updateChanges|delete|deleteOne|deleteAll|updateAll)\s*\(\s*db\b"#
        // Keep the type-based deletes visible even with a differently named connection.
        let deletes = #"\b(?:Module|NoteEntry|DevotionalEntry|DevotionalSubscription|DevotionalPublication|HighlightSet|HighlightEntry|HighlightTheme)\s*\.\s*delete(?:One|All)\s*\("#
        let ledger = #"\b(?:LampPersonalLedgerStore\s*\.\s*\w+|recordPersonalPresence|recordPersonalDeletion)\s*\(\s*db\b(?:\s*,\s*\.?\w+)?"#
        // These private helpers borrow the caller's checked transaction.
        let helpers = #"\b(?:saveNote|recordNoteDeletion|deleteRecordingHighlights)\s*\(\s*db\b"#
        let writes = try NSRegularExpression(pattern: [sql, records, deletes, ledger, helpers].joined(separator: "|"))
        let range = NSRange(source.startIndex..., in: source)
        var remaining = writes.matches(in: source, range: range).map(\.range)
        guard !remaining.isEmpty else { return [] }

        let code = source as NSString
        func checked(_ write: NSRange, in scope: NSRange, kind: String) -> Bool {
            let statement = code.substring(with: write).lowercased().filter { !$0.isWhitespace }
            if statement.hasPrefix("lamppersonalledgerstore.") || statement.hasPrefix("recordpersonal") {
                switch statement.split(separator: ",").last {
                case ".note": return kind == ".notes"
                case ".devotional": return kind == ".devotional"
                case ".highlight", ".highlightset", ".highlighttheme": return kind == ".highlights"
                default: return false
                }
            }
            // Raw ledger SQL and computed targets need their own audited
            // helper. A kind check alone says nothing about their rows.
            if statement.contains("personal_sync_ledger") || statement.contains(#"\("#) || statement.contains("+") ||
                statement.contains("%") || statement.hasSuffix(".appending(") || statement.hasSuffix(",") { return false }
            if statement.contains("modules") || statement.contains("sync_pending_") ||
                statement.hasPrefix("module.") || statement.hasPrefix("syncpending") {
                let before = NSRange(location: scope.location, length: write.location - scope.location)
                let check = #"\btry (?:Self\.|ModuleDatabase\.)?requireUnclaimedModule\([\w.]+, in: db\)"#
                return code.range(of: check, options: .regularExpression, range: before).location != NSNotFound
            }
            if statement.contains("note") { return kind == ".notes" }
            if statement.contains("highlight") || statement.hasPrefix("theme.") || statement.hasPrefix("set.") {
                return kind == ".highlights"
            }
            if statement.contains("devotional") || statement.hasPrefix("dated.") ||
                statement.hasPrefix("subscription.") || statement.hasPrefix("publication.") {
                return kind == ".devotional"
            }
            if statement.hasPrefix("written.") || statement.hasPrefix("duplicate.") || statement.hasPrefix("row.") {
                return kind == ".notes"
            }
            // An untyped entry occurs in all three kinds. Require a literal
            // owner there and fail closed on unfamiliar receivers.
            return statement.hasPrefix("entry.") && [".notes", ".highlights", ".devotional"].contains(kind)
        }

        // Stop at the closing brace at the opening line's indent. A second
        // write in the same function needs its own check.
        func allow(_ start: String, _ expected: [String]? = nil, after check: String? = nil, kind: String? = nil) throws {
            let opening = expected == nil ? start : NSRegularExpression.escapedPattern(for: start) + #"(?!\w)"#
            let scope = try NSRegularExpression(pattern: #"(?ms)^( *+)\#(opening).*?^\1\}"#)
            for match in scope.matches(in: source, range: range) {
                var allowed = match.range
                if let check {
                    let marker = code.range(of: check, range: allowed)
                    guard marker.location != NSNotFound else { continue }
                    allowed = NSRange(location: NSMaxRange(marker), length: NSMaxRange(allowed) - NSMaxRange(marker))
                }
                let inside = remaining.filter { NSLocationInRange($0.location, allowed) }
                if let expected, inside.map({ code.substring(with: $0) }) != expected { continue }
                let owner = match.numberOfRanges == 3 ? code.substring(with: match.range(at: 2)) : kind
                remaining.removeAll { write in
                    guard inside.contains(write) else { return false }
                    guard let owner else { return true }
                    return checked(write, in: allowed, kind: owner)
                }
            }
        }
        try allow(#"[^\n]*?\btry (?:\w+\.)?writePersonal\((\.notes|\.devotional|\.highlights|type|module\.type)\) \{ db in[ \t]*\n"#)
        if file == "UserDatabase.swift" {
            try allow("private func updateSettings", ["settings.save(db"])
            try allow("private static func insertCompletion", ["reading.insert(db"])
            try allow("func removeCompletedReading", ["CompletedReading.deleteOne(db"])
            try allow("func applyPlanProgress", [
                ").save(db", "CompletedReading.deleteAll(db", "settings.save(db"
            ])
        }
        if file == "PersonalConversionDryRun.swift" {
            // The conversion edits only a scratch copy of an unpacked
            // archive. Pin both the connection and its single statement.
            let scratch = """
                    let queue = try DatabaseQueue(path: scratch.path)
                    try queue.write { db in
                        let clear = try db.makeStatement(sql: "UPDATE devotional_entries SET footnotes_json = NULL WHERE id = ?")
            """
            if source.contains(scratch) {
                try allow("private func writingFileForImport", ["UPDATE devotional_entries"],
                          after: "let queue = try DatabaseQueue(path: scratch.path)")
            }
        }
        if file == "PersonalConversionPreflight.swift" {
            // The preflight only reads one ledger entry.
            remaining.removeAll { code.substring(with: $0) == "LampPersonalLedgerStore.entry(db, .note" }
        }
        if file == "ModuleDatabase.swift" {
            // GRDB writes to other kinds, settings and the file manifest.
            try allow("func saveCommentaryBook", ["book.save(db"])
            try allow("func saveCommentaryUnit", ["unit.save(db"])
            try allow("func saveCommentarySeries", ["series.save(db"])
            try allow("func deleteCommentarySeries", ["CommentarySeries.deleteOne(db"])
            try allow("func saveDictionaryEntry", ["entry.save(db"])
            try allow("func importDictionaryEntries", ["entry.save(db"])
            try allow("func importCommentaryBook", ["book.save(db"])
            try allow("func importCommentaryUnits", ["unit.save(db"])
            try allow("func saveTranslation", ["translation.save(db"])
            try allow("func deleteTranslation", ["TranslationModule.deleteOne(db"])
            try allow("func saveTranslationBook", ["book.save(db"])
            try allow("func saveTranslationVerse", ["verse.save(db"])
            try allow("func saveTranslationHeading", ["heading.save(db"])
            try allow("func savePlan", ["plan.save(db"])
            try allow("func savePlanDays", ["day.save(db"])
            try allow("func deletePlan", ["Plan.deleteOne(db"])
            try allow("func saveQuizModule", ["module.save(db"])
            try allow("func deleteQuizModule", ["QuizModule.deleteOne(db"])
            try allow("func importQuizQuestions", ["question.insert(db"])
            try allow("func clearPendingManifestChanges", ["DELETE FROM sync_pending_manifest_changes"])
            try allow("func importPlan", ["plan.save(db", "day.save(db"])
            try allow("func recordSyncUpload", [").save(db", ").save(db"])
            try allow("func recordSyncLocalDeletion", ["SyncFileRecord.deleteOne(db", ").save(db"])
            try allow("func saveLibraryRecords", ["row.delete(db", "row.save(db"])
            try allow("func importTranslation", [
                "translation.insert(db", "book.insert(db", "verse.insert(db", "heading.insert(db"
            ])
            try allow("static func carryPendingSyncToFormatFourPaths", [
                "SyncPendingManifestChange.deleteOne(db", "carried.save(db"
            ])
            try allow("private static func saveNote", [
                "LampPersonalLedgerStore.saveHeld(\n            db, .note", "written.insert(db",
                "written.save(db"
            ], kind: ".notes")
            try allow("private static func recordNoteDeletion", [
                "LampPersonalLedgerStore.recordDeletion(\n            db, .note"
            ], kind: ".notes")
            try allow("private static func deleteRecordingHighlights", [
                "entry.delete(db", "recordPersonalDeletion(db, .highlight"
            ], kind: ".highlights")
            try allow("static func saveNewDevotionalEntry", [
                "LampPersonalLedgerStore.saveHeld(\n            db, .devotional", "dated.save(db"
            ], after: "try requireUnclaimed(.devotional, in: db)", kind: ".devotional")
            try allow("static func removePendingModuleConflict", [
                "DELETE FROM sync_pending_module_conflicts"
            ], after: "try requireUnclaimed(type, in: db)", kind: "type")
            try allow("static func recordWritingDeletion", [
                "LampPersonalLedgerStore.recordDeletion(\n            db, .devotional"
            ], after: "try requireUnclaimed(.devotional, in: db)", kind: ".devotional")
            try allow("static func recordPersonalPresence", [
                "LampPersonalLedgerStore.recordSave(db, kind"
            ], after: "try requireUnclaimed(owner(of: kind), in: db)")
            try allow("static func recordPersonalDeletion", [
                "LampPersonalLedgerStore.recordDeletion(db, kind"
            ], after: "try requireUnclaimed(owner(of: kind), in: db)")
            // These migrations and their helpers ran before v49 created library_claims.
            try allow("var migrator:", [
                "UPDATE modules", "UPDATE modules", "UPDATE modules", "UPDATE modules", "UPDATE modules",
                "UPDATE note_entries", "UPDATE note_entries", "DELETE FROM modules", "UPDATE note_entries",
                "UPDATE modules", "INSERT INTO devotional_entries", "UPDATE modules",
                "INSERT INTO \\(index.name)", "INSERT INTO devotional_collection_changes",
                "INSERT INTO devotional_collection_changes", "INSERT INTO devotional_collection_changes"
            ])
            try allow("static func nameCollectionNotesAsTheMacDoes", [
                "UPDATE note_entries"
            ], after: "try requireUnclaimed(.notes, in: db)")
            try allow("static func nameRemainingCollectionNotesAsTheMacDoes", [
                "INSERT INTO personal_sync_ledger", "UPDATE note_entries"
            ], after: "try requireUnclaimed(.notes, in: db)")
            try allow("static func settleCollectionNoteNames", [
                "UPDATE note_entries", "DELETE FROM note_entries", "INSERT INTO personal_sync_ledger",
                "DELETE FROM personal_sync_ledger"
            ], after: "try requireUnclaimed(.notes, in: db)")
            try allow("static func carryPresenceToCollectionNames", [
                "INSERT INTO personal_sync_ledger"
            ], after: "try requireUnclaimed(.notes, in: db)")
            try allow("static func nameHighlightSetsAsTheMacDoes", [
                "UPDATE highlight_sets", "UPDATE highlight_themes", "DELETE FROM highlights",
                "DELETE FROM highlight_themes", "DELETE FROM highlight_sets", "UPDATE highlight_sets",
                "UPDATE highlights", "UPDATE highlight_themes"
            ], after: "try requireUnclaimed(.highlights, in: db)")
            try allow("static func nameWritingCollectionAsFormatFourDoes", [
                "INSERT INTO modules", "UPDATE \\(table)", "DELETE FROM modules"
            ], after: "try requireUnclaimed(.devotional, in: db)")
            try allow("static func moveHighlightLedgerKeys", [
                "INSERT INTO personal_sync_ledger", "DELETE FROM personal_sync_ledger"
            ], after: "try requireUnclaimed(.highlights, in: db)")
            try allow("private static func deleteModule", [
                "DELETE FROM sync_pending_module_conflicts", "DELETE FROM sync_pending_module_publications",
                "Module.deleteOne(db"
            ], after: "try requireUnclaimedModule(id, in: db)")
            try allow("static func deleteAllEntriesForModule", [
                "DELETE FROM devotional_entries", "DELETE FROM note_entries", "DELETE FROM highlights",
                "DELETE FROM highlight_sets"
            ], after: "try requireUnclaimedModule(moduleId, in: db)")
            try allow("func clearPendingModulePublication", [
                "DELETE FROM sync_pending_module_publications"
            ], after: "try Self.requireUnclaimedModule(moduleId, in: db)")
            try allow("func resetPersonalModule", [
                "recordNoteDeletion(db", "DELETE FROM note_entries", "DELETE FROM devotional_entries"
            ], after: "try Self.requireUnclaimedModule(moduleId, in: db)")
            try allow("func wipeAllSyncableData", [
                "DELETE FROM sync_pending_module_conflicts", "DELETE FROM sync_pending_module_publications",
                "DELETE FROM note_entries", "DELETE FROM devotional_entries", "DELETE FROM highlights",
                "DELETE FROM highlight_themes", "DELETE FROM highlight_sets", "UPDATE modules",
                // Frozen, with their triggers, once sync is claimed.
                "DELETE FROM sync_pending_manifest_changes"
            ], after: "try Self.requireUnclaimed(kind, in: db)")
            try allow("func mergePersonalDeletionLedger", [
                "INSERT INTO personal_sync_ledger"
            ], after: "try Self.requireUnclaimed(Self.owner(of: kind), in: db)")
            try allow("func applyPersonalDeletionLedger", [
                "DELETE FROM \\(table)", "DELETE FROM highlights", "DELETE FROM highlight_themes",
                "DELETE FROM highlight_sets", "entry.delete(db", "theme.delete(db",
                "INSERT OR REPLACE INTO sync_pending_module_publications"
            ], after: "try Self.requireUnclaimed(kind, in: db)")
            try allow("private static func markPendingModulePublication", [
                "INSERT OR REPLACE INTO sync_pending_module_publications"
            ], after: "try requireUnclaimedModule(moduleId, in: db)")
            // The dynamic targets here are search indexes.
            try allow("func installTriggers", [
                "INSERT INTO \\(target)", "INSERT INTO \\(target)", "INSERT INTO \\(target)",
                "INSERT INTO \\(target)"
            ])
            try allow("static func repair", ["INSERT INTO \\(index.name)"])
            try allow("private static func rebuildBySwapping", [
                "INSERT INTO \\(fresh)", "INSERT INTO \\(fresh)"
            ])
            try allow("static func upgrade", ["INSERT INTO \\(index.name)", "INSERT INTO \\(index.name)"])
        }
        if file == "ModuleRebuild.swift" {
            // The destination here is an empty compiled file.
            try allow("private static func copyCommentary", ["INSERT INTO main.\\(table)"])
            try allow("private static func insert", [
                "INSERT INTO main.\\(shape.table.quotedDatabaseIdentifier)"
            ])
        }
        if file == "ModuleSyncManager.swift" {
            XCTAssertTrue(source.contains("try ModuleDatabase.requireUnclaimed(kind, in: db)\n        try copyRows("))
            try allow("private static func copyRows", ["INSERT INTO \\(destination)"])
        }
        return remaining.map { code.substring(with: $0) }
    }

    func testPersonalWriteGuardCatchesBypasses() throws {
        let sample = #"""
            try writePersonal(.notes) { db in
                try db.execute(sql: "DELETE FROM note_entries")
                try db.execute(sql: "DELETE FROM highlights")
            }
            try write { db in
                try entry.insert(db)
                try db.execute(sql: "DELETE FROM " + "note_entries")
                try db.execute(sql: "DELETE FROM " + table)
                try db.execute(sql: "delete FROM note_entries")
                try db.execute(sql: "replace into main.[highlight_themes] VALUES (?)")
                try db.execute(sql: "UPDATE OR ABORT \"devotional_entries\" SET media_json = ?")
                try db.execute(sql: "INSERT OR IGNORE INTO sync_pending_module_conflicts VALUES (?)")
                try db.execute(sql: "DELETE FROM \(table)")
            }
            """#
        XCTAssertEqual(try personalWriteBypasses(sample, "AnotherStore.swift").count, 9)
        for call in ["entry.inserted", "entry.saved", "entry.insertAndFetch", "entry.upsertAndFetch",
                     "entry.updateAndFetch", "insert", "entry.save", "entry.update", "entry.upsert", "entry.updateChanges", "entry.delete",
                     "request.deleteAll", "request.updateAll", #"Table("highlights").deleteAll"#,
                     "LampPersonalLedgerStore.recordSave"] {
            XCTAssertEqual(try personalWriteBypasses("try \(call)(db, .note, key)", "New.swift").count, 1, call)
        }
    }

    func testPersonalWriteGuardChecksBuiltSQL() throws {
        let sql = #"""
            String(format: "DELETE FROM %@ WHERE id = ?", "note_entries")
            "UPDATE ".appending("highlight_sets SET name = ?")
            "DELETE ".appending("FROM ").appending("note_entries")
            ["INSERT", "INTO", "devotional_entries"].joined(separator: " ")
            ["DELETE FROM high", "lights"].joined()
            ["DELETE FROM ", "quiz_questions"].joined()
            String(format: "DELETE FROM %@", table)
            String(format: "UPDATE %1$@ SET name = ?", table)
            "UPDATE ".appending(table)
            ["INSERT INTO ", table].joined()
            """#
        XCTAssertEqual(try personalWriteBypasses(sql, "New.swift"), [
            "DELETE FROM note_entries", "UPDATE highlight_sets", "DELETE FROM note_entries",
            "INSERT INTO devotional_entries", "DELETE FROM highlights",
            "DELETE FROM %@", "UPDATE %1$@", #"UPDATE ".appending("#, #"INSERT INTO ","#
        ])
    }

    func testPersonalWriteGuardRejectsEqualCountSubstitution() throws {
        let original = """
            func savePlan() {
                try plan.save(db)
            }
            """
        XCTAssertEqual(try personalWriteBypasses(original, "ModuleDatabase.swift"), [])
        let swapped = original.replacingOccurrences(of: "plan.save(db)", with: "entry.insert(db)")
        XCTAssertEqual(try personalWriteBypasses(swapped, "ModuleDatabase.swift"), ["entry.insert(db"])

        let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/PersonalConversionDryRun.swift")
        let staging = try strippingTrivia(String(contentsOf: file, encoding: .utf8), keepingStrings: true)
        for (old, new) in [("path: scratch.path", "path: database.fileURL.path"),
                           ("SET footnotes_json = NULL", "SET media_json = NULL")] {
            let changed = staging.replacingOccurrences(of: old, with: new)
            XCTAssertEqual(try personalWriteBypasses(changed, file.lastPathComponent), ["UPDATE devotional_entries"])
        }
    }

    func testPersonalWriteGuardChecksSharedTablesBeforeEachWrite() throws {
        let sample = #"""
            try writePersonal(.notes) { db in
                try module.save(db)
                try db.execute(sql: "UPDATE modules SET name = ?")
                try db.execute(sql: "DELETE FROM sync_pending_module_publications")
                try Self.requireUnclaimedModule(id, in: db)
                try db.execute(sql: "DELETE FROM sync_pending_module_conflicts")
                try LampPersonalLedgerStore.saveHeld(db, .note, id)
                try LampPersonalLedgerStore.recordDeletion(db, .highlight, key)
                try LampPersonalLedgerStore.recordSave(db, kind, key)
                try Self.recordPersonalPresence(db, .devotional, key)
                try db.execute(sql: "DELETE FROM personal_sync_ledger")
            }
            """#
        XCTAssertEqual(try personalWriteBypasses(sample, "New.swift"), [
            "module.save(db", "UPDATE modules", "DELETE FROM sync_pending_module_publications",
            "LampPersonalLedgerStore.recordDeletion(db, .highlight", "LampPersonalLedgerStore.recordSave(db, kind",
            "recordPersonalPresence(db, .devotional", "DELETE FROM personal_sync_ledger"
        ])
    }

    /// Keep the old inventory, migration and write sites narrow. A new query
    /// in ModuleDatabase itself is just as much a bypass as one in a view.
    func testQuizTablesAreReadOnlyThroughQuizReadsRebuildAndInventory() throws {
        let exceptions: [String: [String]] = [
            "LibraryConversionPreflight.swift": [
                "SELECT id FROM quiz_modules ORDER BY name",
                "UNION ALL SELECT id, 'quiz', 0, NULL FROM quiz_modules",
                #"size("quiz_questions", "quiz_module_id", ["question_json", "answer_json"])"#
            ],
            "ModuleDatabase.swift": [
                #"["book_modules", "quiz_modules"]"#, #"("quiz_modules", .quiz)"#,
                #"db.create(table: "quiz_modules""#, #"db.create(table: "quiz_questions""#,
                #".references("quiz_modules""#, #"on: "quiz_questions""#,
                #"db.tableExists("quiz_modules")"#, #"db.columns(in: "quiz_modules")"#,
                "questions_per_reading, age_groups_json\n            FROM quiz_modules", #"db.drop(table: "quiz_modules")"#,
                #"to: "quiz_modules""#, "DELETE FROM quiz_questions", "DELETE FROM quiz_modules",
                "QuizModule.deleteOne"
            ],
            "ModuleModels.swift": [
                #"tables.contains("quiz_modules")"#, #"tables.contains("quiz_questions")"#,
                #"databaseTableName = "quiz_modules""#, #"databaseTableName = "quiz_questions""#
            ],
            "ModuleSyncManager.swift": [
                #"(.quiz, "quiz_modules")"#, #"(.quiz, "quiz_questions")"#
            ]
        ]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in files where !["QuizReads.swift", "ModuleRebuild.swift", "ConversionInventory.swift"].contains(file.lastPathComponent) {
            var source = try String(contentsOf: file, encoding: .utf8)
            guard source.localizedCaseInsensitiveContains("quiz") || source.contains("database") else { continue }
            source = try strippingTrivia(source, keepingStrings: true)
            for allowed in exceptions[file.lastPathComponent] ?? [] {
                source = source.replacingOccurrences(of: allowed, with: "")
            }
            XCTAssertEqual(try quizBypasses(in: source), [], file.lastPathComponent)
        }
    }

    func testPlanTablesAreReadOnlyThroughPlanReadsRebuildAndInventory() throws {
        let exceptions: [String: [String]] = [
            "ICloudModuleStorage.swift": [#""Plans","#],
            "LibraryConversionPreflight.swift": [
                "UNION ALL SELECT id, 'plan', 0, NULL FROM plans",
                #"size("plan_days", "plan_id", ["readings_json"])"#
            ],
            "ModuleDatabase.swift": [
                #"("plans", .plan)"#, #"db.create(table: "plans""#, #"db.create(table: "plan_days""#,
                #".references("plans""#, #"on: "plan_days""#, #"("plans", "source""#, #"("plans", "license""#,
                "Plan.deleteOne"
            ],
            "ModuleModels.swift": [
                #"tables.contains("plans")"#, #"tables.contains("plan_days")"#,
                #"databaseTableName = "plans""#, #"databaseTableName = "plan_days""#
            ],
            "ModuleSyncManager.swift": [
                #"(.plan, "plans")"#, #"(.plan, "plan_days")"#
            ]
        ]
        let reads = [
            #"(?i:\bplan_days\b|["`\[]plans["`\]]|\b(?:FROM|JOIN)\s+(?:[\w.]+\.)?plans\b)"#,
            #"\bPlan(?:Day)?\s*\."#,
            #":\s*(?:\[\s*Plan(?:Day)?\s*\]|Plan(?:Day)?\s*\?)\s*=\s*[^;}]*?\bfetch(?:All|One)\s*\("#
        ]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in files where !["PlanReads.swift", "ModuleRebuild.swift", "ConversionInventory.swift"].contains(file.lastPathComponent) {
            var source = try String(contentsOf: file, encoding: .utf8)
            guard source.localizedCaseInsensitiveContains("plan") else { continue }
            source = try strippingTrivia(source, keepingStrings: true)
            for allowed in exceptions[file.lastPathComponent] ?? [] {
                source = source.replacingOccurrences(of: allowed, with: "")
            }
            XCTAssertEqual(try capture(reads.joined(separator: "|"), in: source).map { $0[0] }, [], file.lastPathComponent)
        }
    }

    /// The kinds read only from the library: whether they have moved is
    /// asked nowhere, and their façades leave the old store alone.
    func testMovedKindsAreReadOnlyFromTheLibrary() throws {
        let asks = #"\bisClaimed\(\s*\.(?:quiz|plan|dictionary|book|commentary|translation)\s*\)"#
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            XCTAssertEqual(try capture(asks, in: source).map { $0[0] }, [], file.lastPathComponent)
        }
        for (name, reads) in [("QuizReads", 0), ("PlanReads", 1), ("DictionaryReads", 0), ("BookReads", 0),
                              ("CommentaryReads", 0), ("TranslationReads", 0)] {
            let file = repositoryRoot.appendingPathComponent("Lamp Bible/Data/\(name).swift")
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            XCTAssertEqual(try capture(#"\bstore\s*\.\s*read\b"#, in: source).count, reads, name)
            XCTAssertFalse(source.contains("claimedKinds"), name)
            XCTAssertTrue(try capture(#"\bclaimed\b"#, in: source).isEmpty, name)
        }
        let plans = try strippingTrivia(String(
            contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible/Data/PlanReads.swift"), encoding: .utf8
        )).filter { !$0.isWhitespace }
        XCTAssertTrue(plans.contains("ifletclaims,!claims.contains(.plan){returntrystore.read"))
        // The conversion places a commentary's or a dictionary's pictures
        // before the kind has moved, and nothing else asks the old store for
        // IDs of these kinds.
        let asked = try uses(of: "oldModuleIDs")
        XCTAssertEqual(asked.declared, ["ModuleDatabase.swift"])
        XCTAssertEqual(asked.used, ["ModuleSyncManager.swift (of: .commentary)", "ModuleSyncManager.swift (of: .dictionary)"])
        // It checks the files of plans it has yet to move, too. Sharing names
        // no claims, which reads the library.
        let files = try uses(of: "installedPlanFiles")
        XCTAssertEqual(files.declared, ["ModuleSharing.swift", "ModuleSharing.swift", "PlanReads.swift"])
        XCTAssertEqual(files.used, ["LibraryConversionPreflight.swift (claims: claims)",
                                    "ModuleSharing.swift ()", "ModuleSharing.swift ()"])
    }

    /// The files that declare a function, and every other mention of it in the
    /// app with what it is given, however it is reached.
    private func uses(of function: String) throws -> (declared: [String], used: [String]) {
        let declaration = #"\bfunc\s+`?\#(function)\b"#
        var declared: [String] = [], used: [String] = []
        for file in try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared") {
            let name = file.lastPathComponent
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            declared += try capture(declaration, in: source).map { _ in name }
            let calls = source.replacingOccurrences(of: declaration, with: "", options: .regularExpression)
            used += try capture(#"\b\#(function)\b`?\s*(\([^)]*\)?)?"#, in: calls).map { "\(name) \($0[1])" }
        }
        return (declared.sorted(), used.sorted())
    }

    /// Tests give `ReadingPlanLibrary` a store of their own. The app reads
    /// and deletes the plans of its own store.
    func testTheAppReadsItsOwnStoresPlans() throws {
        let library = try strippingTrivia(String(
            contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible/Data/ReadingPlanLibrary.swift"), encoding: .utf8
        ))
        let stores = try capture(#"\bdatabase:\s*ModuleDatabase\b([^,)]*)"#, in: library)
        XCTAssertEqual(stores.count, 6)
        XCTAssertEqual(Set(stores.map { $0[1].filter { !$0.isWhitespace } }), ["=.shared"])

        var given: [String] = [], calls = 0
        for file in try swiftFiles(under: "Lamp Bible") where file.lastPathComponent != "ReadingPlanLibrary.swift" {
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            for call in try capture(#"\bReadingPlanLibrary\s*\.\s*\w+\s*\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)"#, in: source) {
                calls += 1
                if let store = try capture(#"\bdatabase:\s*([^,)]+)"#, in: call[1]).first { given.append(store[1]) }
            }
        }
        XCTAssertGreaterThan(calls, 10)
        XCTAssertEqual(given, ["database ?? .shared"])
    }

    /// Tests give the panel, and the manager of links from outside, a store
    /// of their own. The app's read the commentaries of its own store.
    func testTheAppReadsItsOwnStoresCommentaries() throws {
        let app = try strippingTrivia(String(
            contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible/LampBibleApp.swift"), encoding: .utf8
        )).filter { !$0.isWhitespace }
        XCTAssertEqual(try capture(#"\bstore:(?:@escaping)?@Sendable\(\)->ModuleDatabase(=\{[^}]*\})?"#, in: app).map { $0[1] },
                       ["={.shared}", "={.shared}"])
        // The translation a link opens in, too: only a test names another.
        XCTAssertEqual(try capture(#"\btranslations:([^,)]*\)->TranslationDatabase=\{[^}]*\})"#, in: app).map { $0[1] },
                       ["@Sendable()->TranslationDatabase={.shared}"])
        XCTAssertEqual(try capture(#"\btranslations:"#, in: app).count, 1)
        let panel = try strippingTrivia(viewSource("ToolPanelView"))
        XCTAssertEqual(try capture(#"\b(?:var|let)\s+moduleDatabase\b([^\n]*)"#, in: panel).map { $0[1] }, [" = ModuleDatabase.shared"])

        var managers: [String] = [], panels: [String] = []
        for file in try swiftFiles(under: "Lamp Bible") {
            let source = try strippingTrivia(String(contentsOf: file, encoding: .utf8))
            managers += try capture(#"\bDeepLinkManager\s*(?:\.\s*init\s*)?\(([^)]*)\)"#, in: source).map { "\(file.lastPathComponent) \($0[1])" }
            // The panel's own file shows it only in a preview.
            guard file.lastPathComponent != "ToolPanelView.swift",
                  try !capture(#"\bToolPanelView\s*(?:\.\s*init\s*)?\("#, in: source).isEmpty else { continue }
            panels.append(file.lastPathComponent)
            XCTAssertEqual(try capture(#"\bmoduleDatabase\s*:"#, in: source).count, 0, file.lastPathComponent)
        }
        XCTAssertEqual(managers, ["LampBibleApp.swift "])
        XCTAssertEqual(panels, ["SplitReaderView.swift"])
    }

    func testEveryCommentaryAccessorHasAParityCall() throws {
        try checkParityCalls("CommentaryReads")
    }

    func testNewestShelfAndPositionsApplyEvenWhenCancelled() throws {
        let view = try strippingTrivia(viewSource("BookModuleView"))
        let loads = try XCTUnwrap(capture(#"func loadBooks\(\).*?func prepareBookImport"#, in: view, acrossLines: true).first?[0])
        XCTAssertFalse(loads.contains("Task.isCancelled"))
        for check in ["generation == loadGeneration", "generation == positionsGeneration", "shelf == loadGeneration"] {
            XCTAssertTrue(loads.contains("guard \(check) else { return }"), check)
        }
    }

    func testCommentaryReadsStayBehindClaim() throws {
        let exceptions: [String: [String]] = [
            "ModuleDatabase.swift": [
                "SELECT rowid, footnotes_json FROM commentary_units",
                "DELETE FROM commentary_units", "DELETE FROM commentary_front_matter", "DELETE FROM commentary_books",
                "CommentarySeries.deleteOne"
            ],
            "ModuleSyncManager.swift": [
                "SELECT max(rowid) FROM commentary_units"
            ],
            "ModuleSearch.swift": [
                "SELECT id, name FROM modules WHERE type = 'commentary' ORDER BY name",
                "LampModuleSearch.commentarySnippets(for: hits, in: db, query: query)",
                "LampModuleSearch.commentary(in: db, modules: modules, query: query, limit: limit, snippets: snippets)"
            ],
            "CommentaryPanelPages.swift": [
                "LampCommentaryReader.page(", "LampCommentaryReader.media(",
                #"SELECT id FROM modules WHERE type = ?", arguments: [ModuleType.commentary.rawValue]"#
            ],
            "CommentaryFrontMatterPages.swift": [
                "LampCommentaryReader.frontMatterSections(", "LampCommentaryReader.frontMatterSection("
            ],
            "CommentaryLinkRead.swift": ["LampCommentaryReader.resolve(", "LampCommentaryReader.page("],
            "SearchView.swift": [
                "BundledModuleDatabase.shared.read { db in\n            let unit = try CommentaryUnit.filter"
            ]
        ]
        let owners = ["CommentaryReads.swift", "BundledModuleDatabase.swift", "ModuleRebuild.swift", "ConversionInventory.swift"]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in files where !owners.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.localizedCaseInsensitiveContains("commentar") || source.contains("series_meta") else { continue }
            var code = removingOtherKinds(in: try strippingTrivia(source, keepingStrings: true))
            for allowed in exceptions[file.lastPathComponent] ?? [] {
                code = code.replacingOccurrences(of: allowed, with: "")
            }
            XCTAssertEqual(try commentaryBypasses(in: code), [], file.lastPathComponent)
        }
    }

    private func commentaryBypasses(in code: String) throws -> [String] {
        let patterns = [
            #"(?i:\b(?:FROM|JOIN)\s+["\x60\[]?(?:\w+\.)?(?:commentary_(?:books|units|series|front_matter)(?:_fts)?|series_meta)\b)"#,
            #"\bCommentary(?:Rows|Unit|Book|Series|SeriesMeta)\s*\."#,
            #":\s*(?:\[\s*)?Commentary(?:Unit|Book|Series|SeriesMeta)\s*[\]?]\s*=\s*[^;}]*?\bfetch(?:All|One)\s*\("#,
            #"\bread(?:ForListing)?\s*\(\s*moduleID:[^,]+,\s*kind:\s*\.commentary\b"#,
            #"\b(?:LampCommentaryReader\s*\.\s*(?:page|media|resolve|frontMatterSections?)|LampModuleSearch\s*\.\s*commentary\w*)\s*\("#,
            #"\bdatabase\s*\(\s*"user"\s*,\s*of\s*:"#,
            #"\bModule\s*\.\s*filter\s*\([^;\n]*?(?:\.commentary\b|"commentary")"#,
            #"(?i:\b(?:FROM|JOIN)\s+modules\b[^"\n]*\btype\s*=\s*'commentary')"#,
            #"(?i:\b(?:FROM|JOIN)\s+modules\b)[^"]*"+\s*,\s*arguments\s*:\s*\[[^\]]*\bModuleType\s*\.\s*commentary\s*\.\s*rawValue\b"#
        ]
        return try capture(patterns.joined(separator: "|"), in: code).map { $0[0] }
    }

    func testCommentaryGuardCatchesLegacyReads() throws {
        for example in [
            "SELECT * FROM commentary_books", "SELECT * FROM main.commentary_front_matter_fts",
            "try CommentaryUnit.filter(key: id)", "let series: [CommentarySeries] = try query.fetchAll(db)",
            "try LampCommentaryReader.page(in: db)", "try phone.read(moduleID: id, kind: .commentary)",
            #"database("user", of: .commentary)"#
        ] {
            XCTAssertFalse(try commentaryBypasses(in: example).isEmpty, example)
        }
    }

    func testEveryBookAccessorHasAParityCall() throws {
        try checkParityCalls("BookReads")
    }

    func testBookTablesAreReadOnlyThroughBookReadsRebuildAndInventory() throws {
        let exceptions: [String: [String]] = [
            "ModuleDatabase.swift": [
                #"["book_modules", "quiz_modules"]"#, #"("book_modules", .book)"#,
                #"db.create(table: "book_modules""#, #"db.create(table: "book_sections""#,
                #".references("book_modules""#, #".references("book_sections""#, #"on: "book_sections""#,
                #"db.tableExists("book_modules")"#, #"db.columns(in: "book_modules")"#, "ALTER TABLE book_modules",
                "content='book_sections'", "ON book_sections BEGIN", "DELETE FROM book_sections", "DELETE FROM book_modules",
                "CREATE VIRTUAL TABLE book_sections_fts", "INSERT INTO book_sections_fts(book_sections_fts",
                "INSERT INTO book_sections_fts(rowid"
            ],
            "ModuleModels.swift": [
                #"tables.contains("book_modules")"#, #"tables.contains("book_sections")"#,
                #"databaseTableName = "book_modules""#, #"databaseTableName = "book_sections""#
            ],
            "ModuleSyncManager.swift": [
                #"(.book, "book_modules")"#, #"(.book, "book_sections")"#
            ],
            "LibraryConversionPreflight.swift": [
                "FROM modules m LEFT JOIN book_modules b ON b.id = m.id",
                #"size("book_sections", "module_id", ["content_json", "search_text"])"#
            ],
            "ModuleSearch.swift": [
                "LampModuleSearch.bookSnippets(for: hits, in: db, query: query)"
            ]
        ]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        let owners = ["BookReads.swift", "ModuleRebuild.swift", "ConversionInventory.swift", "BundledModuleDatabase.swift"]
        for file in files where !owners.contains(file.lastPathComponent) {
            var source = try String(contentsOf: file, encoding: .utf8)
            guard source.localizedCaseInsensitiveContains("book") else { continue }
            source = try strippingTrivia(source, keepingStrings: true)
            for allowed in exceptions[file.lastPathComponent] ?? [] {
                source = source.replacingOccurrences(of: allowed, with: "")
            }
            source = removingOtherKinds(in: source)
            let reads = [
                #"\bdatabase\s*\(\s*"user"\s*,\s*of\s*:"#,
                #"(?i:\bbook_(?:modules|sections(?:_fts)?)\b)"#,
                #"\bBook(?:Module|Section)\s*\."#,
                #":\s*(?:\[\s*Book(?:Module|Section)\s*\]|Book(?:Module|Section)\s*\?)\s*=\s*[^;}]*?\bfetch(?:All|One)\s*\("#,
                #"\bread(?:ForListing)?\s*\(\s*moduleID:[^,]+,\s*kind:\s*\.book\b"#,
                #"\bLampModuleSearch\s*\.\s*(?:books|bookSnippets)\b"#,
                #"\bModule\s*\.\s*filter\s*\([^;\n]*?(?:\.book\b|"book")"#,
                #"(?i:\b(?:FROM|JOIN)\s+modules\b[^"\n]*\btype\s*=\s*'book')"#
            ]
            XCTAssertEqual(try capture(reads.joined(separator: "|"), in: source).map { $0[0] }, [], file.lastPathComponent)
        }
    }

    func testDictionaryTablesAreReadOnlyThroughDictionaryReadsRebuildAndInventory() throws {
        // Allow the existing landing, migrations and search index maintenance.
        let exceptions: [String: [String]] = [
            "ModuleDatabase.swift": [
                #"db.create(table: "dictionary_entries""#, #"on: "dictionary_entries""#,
                #"t.add(column: "key_type""#, "content='dictionary_entries'",
                "ON dictionary_entries BEGIN", "references_json, metadata_json\n                FROM dictionary_entries",
                "SELECT rowid, lemma, senses_json FROM dictionary_entries", "DROP TABLE dictionary_entries",
                "RENAME TO dictionary_entries", #"db.tableExists("dictionary_entries")"#,
                #"db.columns(in: "dictionary_entries")"#, "ALTER TABLE dictionary_entries",
                #"db.columns(in: "dictionary_articles")"#, "ALTER TABLE dictionary_articles",
                #"db.tableExists("dictionary_articles")"#, "CREATE TABLE dictionary_articles",
                "ON dictionary_articles(", "UPDATE dictionary_entries SET search_text",
                "DELETE FROM dictionary_entries", "DELETE FROM dictionary_articles", "DELETE FROM dictionary_fts",
                #"content: "dictionary_entries""#, #"content: "dictionary_articles""#,
                #"$0.content == "dictionary_entries""#, "$0.tableExists(\"dictionary_entries\")",
                "SELECT rowid, senses_json FROM dictionary_entries"
            ],
            "ModuleModels.swift": [
                #"tables.contains("dictionary_entries")"#, #"databaseTableName = "dictionary_entries""#,
                #"case keyType = "key_type""#, #"container["key_type"]"#, #"keyType = row["key_type"]"#,
                "let entries = DictionaryEntry.filter", "SELECT key FROM dictionary_entries",
                "DictionaryEntry\n            .filter(Column(\"module_id\") == moduleId)"
            ],
            "ModuleSyncManager.swift": [
                "name = 'dictionary_articles'", #"copyCompiled("dictionary_articles""#,
                #"(.dictionary, "dictionary_entries")"#, #"(.dictionary, "dictionary_articles")"#
            ],
            "LibraryConversionPreflight.swift": [
                #"size("dictionary_entries", "module_id", ["lemma", "senses_json", "metadata_json"])"#,
                #"size("dictionary_articles", "module_id", ["blocks_json", "search_text"])"#
            ],
            "LexiconView.swift": ["bundledDb.read({ db in\n                    try DictionaryEntry.strongsEntry"],
            "ModuleSearch.swift": ["case .dictionary: try LampModuleSearch.dictionaryArticleSnippets(for: hits, in: db, query: query)"]
        ]
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        let owners = ["DictionaryReads.swift", "ModuleRebuild.swift", "ConversionInventory.swift", "BundledModuleDatabase.swift"]
        for file in files where !owners.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(try dictionaryBypasses(in: source, allowing: exceptions[file.lastPathComponent] ?? []),
                           [], file.lastPathComponent)
        }
    }

    private func dictionaryBypasses(in source: String, allowing exceptions: [String] = []) throws -> [String] {
        guard source.localizedCaseInsensitiveContains("dictionary") || source.contains("key_type")
                || source.contains("module_metadata") || source.contains("Module") else { return [] }
        var code = try strippingTrivia(source, keepingStrings: true)
        for allowed in exceptions {
            code = code.replacingOccurrences(of: allowed, with: "")
        }
        let reads = [
            #"(?i:\bdictionary_(?:entries|articles|article_media)\b|\bkey_type\b|\b(?:FROM|JOIN)\s+module_metadata\b)"#,
            #"(?i:\b(?:FROM|JOIN)\s+dictionary_(?:articles_)?fts\b)"#,
            #"\bread(?:ForListing)?\s*\(\s*moduleID:[^,]+,\s*kind:\s*\.dictionary\b"#,
            #"\bModule\s*\.\s*filter\s*\([^;\n]*?(?:\.dictionary\b|"dictionary")"#,
            #"\bModule\s*\.\s*fetch(?:One|All)\s*\(\s*[^,()]+\s*(?:,\s*key\s*:|\))"#,
            #"\bDictionaryEntry\s*\."#,
            #"\bLampDictionaryReader\s*\.\s*(?:media|resolve|articles?)\b"#,
            #"\bLampModuleSearch\s*\.\s*dictionary(?:Entries|Articles|ArticleSnippets)\b"#,
            #":\s*(?:\[\s*DictionaryEntry\s*\]|DictionaryEntry\s*\?)\s*=\s*[^;}]*?\bfetch(?:All|One)\s*\("#,
            #"(?i:\b(?:FROM|JOIN)\s+modules\b[^"\n]*\btype\s*=\s*'dictionary')"#,
            #"(?i:\b(?:FROM|JOIN)\s+modules\b)[^"]*"+\s*,\s*arguments\s*:\s*\[[^\]]*\bModuleType\s*\.\s*dictionary\s*\.\s*rawValue\b"#
        ]
        return try capture(reads.joined(separator: "|"), in: code).map { $0[0] }
    }

    func testDictionaryGuardCatchesUnfilteredAndBoundRegistryReads() throws {
        for example in [
            "try Module.fetchOne(db, key: id)",
            "try Module.fetchAll(db)",
            #"""
            try Row.fetchAll(db, sql: "SELECT id FROM modules WHERE name = ? AND type = ?",
                             arguments: [name, ModuleType.dictionary.rawValue])
            """#
        ] {
            XCTAssertEqual(try dictionaryBypasses(in: example).count, 1, example)
        }
        XCTAssertTrue(try dictionaryBypasses(in: """
            // Module.fetchAll(db)
            try Module.filter(Column("type") == "notes").fetchAll(db)
            try Row.fetchAll(db, sql: "SELECT id FROM modules WHERE type = ?", arguments: [ModuleType.notes.rawValue])
            """).isEmpty)
    }

    // Each converted kind must select its own sources before the default.
    private func removingOtherKinds(in source: String) -> String {
        let otherKinds = #"\bswitch\s+kind\s*\{\s*case\s+\.book:\s*databases\s*=\s*try\s+books\.searchDatabases\(filter: filter\)"#
            + #"\s*case\s+\.commentary:\s*databases\s*=\s*try\s+commentaries\.searchDatabases\(filter: filter\)"#
            + #"\s*case\s+\.quiz:\s*databases\s*=\s*try\s+self\.userQuizDatabases\(filter: filter\)"#
            + #"\s*default:\s*databases\s*=\s*\[database\("user", of: kind\)\]\s*\}"#
        return source.replacingOccurrences(of: otherKinds, with: "", options: .regularExpression)
    }

    private func quizBypasses(in source: String) throws -> [String] {
        let code = removingOtherKinds(in: source)
        let reads = [
            #"(?i:\bquiz_(?:modules|questions)\b)"#,
            #"\bQuiz(?:Module|Question)\s*\."#,
            #"\bLampModuleSearch\s*\.\s*quizzes\b"#,
            #"\bdatabase\s*\(\s*"user"\s*,\s*of\s*:"#,
            #":\s*(?:\[\s*Quiz(?:Module|Question)\s*\]|Quiz(?:Module|Question)\s*\?)\s*=\s*[^;}]*?\bfetch(?:All|One)\s*\("#
        ]
        return try capture(reads.joined(separator: "|"), in: code).map { $0[0] }
    }

    func testQuizGuardCatchesOldSourcesAndInferredFetches() throws {
        let comments = try strippingTrivia("""
            let url = "https://example.org" // QuizModule.fetchAll(db)
            /* database("user", of: .quiz) */
            """, keepingStrings: true)
        XCTAssertTrue(try quizBypasses(in: comments).isEmpty)
        for example in [
            #"let old = database("user", of: .quiz)"#,
            #"let all = database("user", of: kind)"#,
            "let modules: [QuizModule] = try query.fetchAll(db)",
            "let question: QuizQuestion? = try store.read { db in\n try query./* inferred */fetchOne(db) }"
        ] {
            let code = try strippingTrivia(example, keepingStrings: true)
            XCTAssertEqual(try quizBypasses(in: code).count, 1, example)
        }
    }

    func testQuizParityGuardDistinguishesOverloadsAndIgnoresComments() throws {
        let declarations = try strippingTrivia("""
            func question(in db: Database, id: Int) {}
            func question(in db: Database, row: Int) {}
            """)
        let calls = try strippingTrivia("""
            reads.question(in: db, id: 1) // reads.question(in: db, row: 1)
            /* reads.question(in: db, row: 2) */
            """)
        XCTAssertEqual(try accessorSignatures(in: declarations, declarations: true), ["question(in:id:)", "question(in:row:)"])
        XCTAssertEqual(try accessorSignatures(in: calls, declarations: false), ["question(in:id:)"])
    }

    /// Opening the writing may be the only read before sync replaces a
    /// document. Counting it must also remember the text its marks name.
    func testWritingDocumentCountLoadsTheReviewTexts() throws {
        let source = try viewSource("DevotionalView")
        let load = #"\bawait\s+WritingDocuments\.load\(\s*writingID:\s*\w+\s*,\s*store:\s*store\s*\)\.count\b"#
        XCTAssertFalse(try capture(load, in: source).isEmpty)
    }

    /// Rebuilding the page's opened bytes from text can pass a round trip
    /// while the writer uses plain UTF-8. Keep the save's result instead.
    func testWritingPageDoesNotRebuildOpenedBytes() throws {
        let source = try viewSource("WritingFilesSheet")
        let assignments = try capture(#"\bheld\s*=(?!=)\s*([^\r\n;}]*)"#, in: source)
        XCTAssertFalse(assignments.isEmpty)
        for assignment in assignments {
            let rhs = assignment[1].filter { !$0.isWhitespace }
            XCTAssertTrue(["WritingDocumentContents(written)", "stored", "file?.contents", "nil"].contains(rhs), assignment[0])
        }
    }

    /// A raw conversion loses the distinction between a signature, a
    /// literal leading mark and bytes the editor must never write back.
    func testWritingFilesUseTheDocumentCodec() throws {
        let source = try viewSource("WritingFilesSheet")
        let raw = [
            #"\bData\s*\(\s*(?:Array\s*\()?(?:[^()]|\([^()]*\))*\.utf8\s*\)"#,
            #"\.data\s*\(\s*using\s*:\s*\.utf8\b"#,
            #"\bString\s*\(\s*(?:decoding|data|validating|bytes)\s*:"#,
            #"\bNSString\s*\(\s*data\s*:"#,
        ].joined(separator: "|")
        XCTAssertEqual(try capture(raw, in: source).map { $0[0] }, [], "Use LampWritingDocumentText")
    }

    /// Only the contents initializer validates the bytes. The page takes
    /// the result of the detached read or write, including on autosave.
    func testWritingSavesReuseDecodedContents() throws {
        let source = try viewSource("WritingFilesSheet")
        XCTAssertEqual(try capture(#"\bLampWritingDocumentText\s*\(\s*opening\s*:"#, in: source).count, 1)
        let start = try XCTUnwrap(source.range(of: "enum WritingDocuments"))
        var code = String(source[start.lowerBound...])
        // `saving` runs what it is given in one too.
        XCTAssertTrue(code.contains("Task.detached(priority: .userInitiated, operation: body).value"))
        for pattern in [#"\bTask\.detached\b.*?\}\.value"#, #"\bawait saving\(.*?\n        \}\n"#] {
            for task in try capture(pattern, in: code, acrossLines: true) {
                code = code.replacingOccurrences(of: task[0], with: "")
            }
        }
        let rebuild = #"\bWritingDocumentContents\s*(?:\(|\.init\b)"#
        XCTAssertTrue(try capture(rebuild, in: code).isEmpty, "Prepare the stored copy in the detached task")
    }

    /// A render of the same preview should only read its prepared drawing.
    func testWritingFilePreviewPreparesTextOncePerInput() throws {
        let source = try viewSource("WritingFilesSheet")
        let preview = try XCTUnwrap(capture(#"struct WritingFilePreview\b.*?\n\}"#, in: source, acrossLines: true).first?[0])
        let task = try XCTUnwrap(preview.range(of: ".task(id:"))
        let body = preview[..<task.lowerBound]
        XCTAssertFalse(body.contains("LampWritingDocumentText.shown"))
        XCTAssertFalse(body.contains("WritingDocumentText.plain"))
    }

    /// Core owns the work line and the session's poll and draws.
    func testTheAppDoesNotDeclareItsOwnWritingReviewWork() throws {
        let compiled = try compiledFiles(in: projectFile())
        let app = Set(try XCTUnwrap(compiled["Lamp Bible"]))
        let files = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        let declaration = #"\b(?:class|struct|enum|actor|protocol|typealias)\s+`?(WritingReviewWork|Reservation|Carry)\b"#
        let session = #"\b(?:func|let|var)\s+`?(reloadIfMoved|drawGeneration|scheduleDraw)\b"#
        var checked: Set<String> = []
        for file in files where app.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for match in try capture(declaration, in: source) {
                XCTFail("\(file.lastPathComponent) declares \(match[1]). Use LampWritingReviewWork in LampCore.")
            }
            for match in try capture(session, in: source) {
                XCTFail("\(file.lastPathComponent) declares \(match[1]). Use LampWritingReviewSession in LampCore.")
            }
            if file.lastPathComponent == "WritingReviewSession.swift" {
                // Even a read that never reaches the page bypasses the poll's write guard.
                let reads = try capture(#"\.\s*(snapshot|review)\s*\(\s*writingID\s*:"#, in: source)
                XCTAssertTrue(reads.isEmpty, "A notice should wake the engine with checkNow()")
            }
            checked.insert(file.lastPathComponent)
        }
        XCTAssertEqual(checked, app)
    }

    /// Reader offsets, tag grouping, search marks, lines, markers and notes
    /// belong to core. Check declarations anywhere in the app target.
    func testReaderOffsetAndStrongsCopiesStayDeleted() throws {
        let compiled = Set(try XCTUnwrap(compiledFiles(in: projectFile())["Lamp Bible"]))
        XCTAssertGreaterThan(compiled.count, 50)
        let sources = try swiftFiles(under: "Lamp Bible") + swiftFiles(under: "Shared")
        for file in sources where compiled.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for name in try readerDeclarations(in: source) {
                XCTFail("\(file.lastPathComponent) declares \(name). Use core's reader types instead.")
            }
        }
    }

    func testReaderGuardIgnoresExamplesAndUnrelatedProperties() throws {
        let source = ##"""
        // struct TranslationVerseRun
        // enum ReaderMarkerLayout
        // struct ReaderChapterApparatus
        /* func readerWordKeys() */
        /* func note(for id: ReaderNoteID) */
        let example = "quoted \"var readerWord: AnnotatedWord?\""
        let raw = #"a "word" and func drawnIndent()"#
        let lines = """
        enum TranslationVerseText
        struct ReaderMarker
        struct ReaderNote
        struct ReaderNoteID
        """
        func lookUp(_ key: String) {}
        func note(for verse: Int) {}
        struct Drawn: Identifiable, Equatable { let slot: Slot }
        func drawn(rows: [LampBookTableRow]) {}
        var readerWord: String
        var readerWord: AnnotatedWord?
        func/* keep the declaration */readerWordKeys() {}
        """##
        XCTAssertEqual(try readerDeclarations(in: source), ["var readerWord: AnnotatedWord", "func readerWordKeys"])
    }

    func testReaderGuardCatchesMarkerLayoutCopies() throws {
        let source = """
        struct ReaderMarker {}
        enum ReaderMarkerLayout {
            static let dagger = "†"
            struct Drawn: Equatable { let kind: ReaderMarker.Kind }
            static func drawn(_ markers: [ReaderMarker], in text: String, showsCrossReferences: Bool) {}
        }
        """
        XCTAssertEqual(try readerDeclarations(in: source), [
            "struct ReaderMarker", "enum ReaderMarkerLayout", "let dagger", "struct Drawn", "func drawn",
        ])
    }

    func testReaderGuardCatchesNoteCopies() throws {
        let source = """
        struct ReaderNoteID {}
        struct ReaderChapterApparatus {
            static func decoding(_ verses: [TranslationVerse], translationID: String) {}
            static func decoding(_ verse: TranslationVerse, translationID: String) {}
            func note(for id: ReaderNoteID) {}
        }
        struct ReaderNote {
            static func lookUp(_ id: LampReaderNoteLink, in apparatus: [Int: LampVerseApparatus]) {}
            static func footnote(at index: Int, in verse: LampVerseApparatus) {}
        }
        """
        XCTAssertEqual(try readerDeclarations(in: source), [
            "struct ReaderNoteID", "struct ReaderChapterApparatus", "func decoding", "func decoding",
            "func note", "struct ReaderNote", "func lookUp", "func footnote",
        ])
    }

    private func strippingTrivia(_ source: String, keepingStrings: Bool = false) throws -> String {
        // Match comments and strings together so a URL in a string can't
        // swallow code, or a quote in a comment start a literal.
        let ignored = [
            #"//[^\r\n]*|/\*[\s\S]*?\*/"#,
            ##"(#+)("""|")[\s\S]*?\2\1"##,
            #""""(?:\\[\s\S]|(?!""")[^\\])*""""#,
            #""(?:\\.|[^"\\\r\n])*""#,
        ]
        let trivia = try NSRegularExpression(pattern: ignored.joined(separator: "|"))
        let range = NSRange(source.startIndex..., in: source)
        if !keepingStrings {
            return trivia.stringByReplacingMatches(in: source, range: range, withTemplate: " ")
        }
        let code = NSMutableString(string: source)
        for match in trivia.matches(in: source, range: range).reversed() {
            if let start = Range(match.range, in: source)?.lowerBound, source[start] == "/" {
                code.replaceCharacters(in: match.range, with: " ")
            }
        }
        return code as String
    }

    private func readerDeclarations(in source: String) throws -> [String] {
        let code = try strippingTrivia(source)
        let types = [
            "TranslationVerseRun", "TranslationVerseText", "TranslationVerseLineLayout",
            "ReaderMarker", "ReaderMarkerLayout",
            "ReaderChapterApparatus", "ReaderNote", "ReaderNoteID",
        ]
        let functions = [
            "readerWordKeys", "scalarsCoveringCharacters", "utf16RangeCoveringCharacters",
            "utf16InsertionPoint", "inCodePoints", "drawnIndent",
        ]
        // Qualify common names by signature. The app has other string and
        // clamped functions, including a CGFloat clamp for presentations.
        let patterns = [
            #"\b(?:struct|enum|class|actor|protocol|typealias)\s+(?:\#(types.joined(separator: "|")))\b"#,
            #"\bfunc\s+(?:\#(functions.joined(separator: "|")))\b"#,
            #"\bfunc\s+(?:runs|pieces)\s*\(\s*of\b"#,
            #"\bstruct\s+Drawn\b(?=[^{]*\{[^}]*\bkind\s*:\s*(?:ReaderMarker|LampVerseLayout\.Mark)\.Kind\b)"#,
            #"\bfunc\s+drawn\b(?=\s*\(\s*_\s+\w+\s*:\s*\[\s*ReaderMarker\s*\])"#,
            #"\bfunc\s+decoding\b(?=\s*\(\s*_\s+\w+\s*:\s*\[?\s*TranslationVerse\b)"#,
            #"\bfunc\s+(?:note|lookUp)\b(?=\s*\(\s*(?:for|_)\s+\w+\s*:\s*(?:ReaderNoteID|LampReaderNoteLink)\b)"#,
            #"\bfunc\s+footnote\b(?=\s*\(\s*at\s+\w+\s*:\s*Int\s*,\s*in\s+\w+\s*:\s*LampVerseApparatus\b)"#,
            #"\bfunc\s+string\s*\(\s*_\s+\w+\s*:\s*Range\s*<\s*Int\s*>"#,
            #"\bfunc\s+clamped\s*\(\s*_\s+\w+\s*:\s*Int\b"#,
            #"\b(?:let|var)\s+(?:deepestIndent|dagger)\b"#,
            #"\b(?:let|var)\s+readerWord\s*:\s*AnnotatedWord\b"#,
        ]
        return try capture(patterns.joined(separator: "|"), in: code).map { $0[0] }
    }

    func testNoTargetCompilesTheSameFileTwice() throws {
        let project = try projectFile()
        for (target, files) in try compiledFiles(in: project) {
            var seen: Set<String> = []
            let twice = files.filter { !seen.insert($0).inserted }.sorted()
            XCTAssertEqual(
                twice, [],
                """
                \(target) lists these files in Compile Sources more than once. \
                Delete the spare PBXBuildFile and PBXFileReference.
                """
            )
        }
    }

    func testEveryTargetCompilesEveryFileInItsOwnDirectories() throws {
        let compiled = try compiledFiles(in: try projectFile())
        for target in Self.handMaintained {
            let listed = Set(try XCTUnwrap(compiled[target.name], "\(target.name) has no Compile Sources phase"))
            var onDisk = target.shared
            for directory in target.directories {
                onDisk.formUnion(try swiftFileNames(under: directory))
            }
            XCTAssertEqual(
                onDisk.subtracting(listed).sorted(), [],
                "add these to the \(target.name) target in Xcode — nothing is compiling them"
            )
            XCTAssertEqual(
                listed.subtracting(onDisk).sorted(), [],
                "\(target.name) lists these but they are not on disk"
            )
        }
    }

    /// The widget is left out of the reconciliation above because Xcode keeps
    /// its group in sync with the folder itself, so there is no hand-written
    /// list to drift. If another target is ever converted the same way, it
    /// belongs here and not in `handMaintained`.
    func testOnlyTheWidgetIsKeptInSyncByXcode() throws {
        XCTAssertEqual(try synchronizedTargets(in: try projectFile()), ["LampBibleWidgetExtension"])
    }

    /// The guards above pass trivially against a project they failed to read,
    /// so this is the one test that fails when the parsing breaks rather than
    /// when the project does.
    func testTheProjectAndTheWorkingTreeBothParse() throws {
        let compiled = try compiledFiles(in: try projectFile())
        XCTAssertGreaterThan(try XCTUnwrap(compiled["Lamp Bible"]).count, 50)
        XCTAssertTrue(try XCTUnwrap(compiled["Lamp Bible"]).contains("NotesStore.swift"))
        XCTAssertTrue(try XCTUnwrap(compiled["Lamp Bible"]).contains("WritingStore.swift"))
        XCTAssertTrue(try XCTUnwrap(compiled["Lamp BibleTests"]).contains("NotesStoreTests.swift"))
        XCTAssertTrue(try XCTUnwrap(compiled["Lamp BibleTests"]).contains("WritingStoreTests.swift"))
        XCTAssertGreaterThan(try swiftFileNames(under: "Lamp Bible").count, 50)
        XCTAssertEqual(Set(compiled.keys), [
            "Lamp Bible", "Lamp BibleTests", "Lamp BibleUITests", "LampBibleWidgetExtension",
        ])
    }

    // MARK: - Reading the project

    private func projectFile() throws -> String {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent("Lamp Bible.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
    }

    /// Target name to the names of the files its Compile Sources phase names,
    /// in the order they are listed and with repeats kept.
    private func compiledFiles(in project: String) throws -> [String: [String]] {
        let fileName = try fileNameOfBuildFile(in: project)
        var phases: [String: [String]] = [:]
        for phase in try capture(
            #"([0-9A-Fa-f]{24}) /\* Sources \*/ = \{\s*isa = PBXSourcesBuildPhase;(.*?)\n\t\t\};"#,
            in: project, acrossLines: true
        ) {
            phases[phase[1]] = try capture(#"([0-9A-Fa-f]{24}) /\* [^*]*? in Sources \*/"#, in: phase[2])
                .compactMap { fileName[$0[1]] }
        }

        var compiled: [String: [String]] = [:]
        for target in try nativeTargets(in: project) {
            guard let phase = try capture(#"([0-9A-Fa-f]{24}) /\* Sources \*/"#, in: target.body).first else { continue }
            compiled[target.name] = phases[phase[1]]
        }
        return compiled
    }

    /// Resolved through the file reference rather than read out of the
    /// `/* … */` comment beside it: that comment is Xcode's, and a project
    /// edited by hand is exactly where it goes stale.
    private func fileNameOfBuildFile(in project: String) throws -> [String: String] {
        var pathOfReference: [String: String] = [:]
        for reference in try capture(
            #"([0-9A-Fa-f]{24}) /\* [^*]* \*/ = \{isa = PBXFileReference;[^\n]*? path = "?([^";\n]+)"?;"#,
            in: project
        ) {
            pathOfReference[reference[1]] = (reference[2] as NSString).lastPathComponent
        }
        var names: [String: String] = [:]
        for buildFile in try capture(
            #"([0-9A-Fa-f]{24}) /\* [^*]* \*/ = \{isa = PBXBuildFile; fileRef = ([0-9A-Fa-f]{24})"#,
            in: project
        ) {
            names[buildFile[1]] = pathOfReference[buildFile[2]]
        }
        return names
    }

    private func nativeTargets(in project: String) throws -> [(name: String, body: String)] {
        try capture(
            #"[0-9A-Fa-f]{24} /\* [^*]* \*/ = \{\s*isa = PBXNativeTarget;(.*?)\n\t\t\};"#,
            in: project, acrossLines: true
        ).compactMap { target in
            guard let name = try? capture(#"\n\t\t\tname = "?([^";\n]+)"?;"#, in: target[1]).first?[1] else { return nil }
            return (name, target[1])
        }
    }

    private func synchronizedTargets(in project: String) throws -> Set<String> {
        Set(try nativeTargets(in: project)
            .filter { $0.body.contains("fileSystemSynchronizedGroups") }
            .map(\.name))
    }

    private func swiftFileNames(under directory: String) throws -> Set<String> {
        Set(try swiftFiles(under: directory).map(\.lastPathComponent))
    }

    private func swiftFiles(under directory: String) throws -> [URL] {
        let root = repositoryRoot.appendingPathComponent(directory, isDirectory: true)
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        var files: [URL] = []
        while let file = walker?.nextObject() as? URL {
            if file.pathExtension == "swift" { files.append(file) }
        }
        XCTAssertFalse(files.isEmpty, "found no Swift files under \(directory) — is the path still right?")
        return files
    }

    private func capture(_ pattern: String, in text: String, acrossLines: Bool = false) throws -> [[String]] {
        let expression = try NSRegularExpression(
            pattern: pattern, options: acrossLines ? [.dotMatchesLineSeparators] : []
        )
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { group in
                Range(match.range(at: group), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
}

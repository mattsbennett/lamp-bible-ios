//
//  Lamp_BibleTests.swift
//  Lamp BibleTests
//
//  Created by Matthew Bennett on 2023-10-14.
//

import XCTest
import SwiftUI
import WebKit
import Security
import CryptoKit
import GRDB
import LampCore
import LampModuleKit
import LampIntelligence
@testable import Lamp_Bible

/// A bundled translation's ID as the bundle in this build spells it:
/// "KJVs" before the rename, "KJV" after. Tests that read the bundle hold
/// either.
func bundledID(_ id: String) -> String {
    TranslationDatabase.shared.held(id)
}

final class Lamp_BibleTests: XCTestCase {
    private var temporaryDirectory: URL!

    func testSharedReferenceLinksOpenInIOS() throws {
        let passage = try XCTUnwrap(URL(
            string: "lampbible://reference/john3:16-18?translation=KJV"
        ))
        guard case .verse(let start, let end, let translation) = LampbibleURL.parse(passage) else {
            return XCTFail("The shared passage format should open in the iOS reader")
        }
        XCTAssertEqual(start, 43_003_016)
        XCTAssertEqual(end, 43_003_018)
        // The link's translation, as installed: "KJV" reaches KJVs while
        // the bundle says KJVs, across the rename of the IDs ending in "s".
        XCTAssertEqual(translation, TranslationDatabase.shared.held("KJV"))

        let reading = try XCTUnwrap(URL(
            string: "lampbible://reading/43003016/43003018?external=1"
        ))
        guard case .reading(let readingStart, let readingEnd, let external) =
            LampbibleURL.parse(reading) else {
            return XCTFail("The shared reading format should remain available")
        }
        XCTAssertEqual(readingStart, start)
        XCTAssertEqual(readingEnd, end)
        XCTAssertTrue(external)
    }

    /// A commentary's place is no verse link: its note opens through the
    /// link opener (`DeepLinkManager.commentaryLink(in:)`), so the verse
    /// parser gives nothing for it, nor for its front matter or a
    /// malformed link.
    func testCommentaryLinksAreNotVerseLinks() throws {
        let note = try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&sv=45005020&ev=45005021&unit=a&anchor=n1"))
        XCTAssertNil(LampbibleURL.parse(note))
        XCTAssertNotNil(DeepLinkManager.commentaryLink(in: note))
        let psalmTitle = try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&sv=19003000"))
        XCTAssertNil(LampbibleURL.parse(psalmTitle))

        let frontMatter = try XCTUnwrap(URL(string: "lampbible://commentary?module=esvsb&book=45&section=intro"))
        XCTAssertNil(LampbibleURL.parse(frontMatter))
        XCTAssertNotNil(DeepLinkManager.commentaryLink(in: frontMatter))
        let malformed = try XCTUnwrap(URL(string: "lampbible://commentary?sv=45005020"))
        XCTAssertNil(LampbibleURL.parse(malformed))
        XCTAssertNil(DeepLinkManager.commentaryLink(in: malformed))
        let anchored = try XCTUnwrap(URL(string: "lampbible://book?module=library&section=s1&anchor=fig2"))
        XCTAssertNil(LampbibleURL.parse(anchored))
        let verse = try XCTUnwrap(URL(string: "lampbible://verse/19003000"))
        XCTAssertNil(DeepLinkManager.commentaryLink(in: verse))
    }

    func testDevotionalMarkdownRetainsNestedFrontmatter() throws {
        let markdown = """
        ---
        id: "hope"
        title: "Living Hope"
        tags: ["hope", "grace"]
        series:
          id: "series-1"
          name: "Daily Hope"
          order: 2
        keyScriptures:
          - ref: "John 1:1"
            sv: 43001001
            ev: 43001002
        ---

        Hope begins here.
        """
        let parsed = try XCTUnwrap(MarkdownDevotionalConverter.parseMarkdown(markdown))
        XCTAssertEqual(parsed.meta.tags, ["hope", "grace"])
        XCTAssertEqual(parsed.meta.series?.name, "Daily Hope")
        XCTAssertEqual(parsed.meta.series?.order, 2)
        XCTAssertEqual(parsed.meta.keyScriptures?.first?.sv, 43_001_001)
        XCTAssertEqual(parsed.meta.keyScriptures?.first?.ev, 43_001_002)
    }

    func testNotesMarkdownRetainsFootnoteDefinitions() throws {
        let markdown = """
        ---
        book: John
        bookNumber: 43
        ---

        ## Chapter 1

        ### 1:1

        The Word[^one].

        ---

        [^one]: An explanatory footnote.
        """
        let notes = try NotesImportExportManager.shared.parseMarkdownToNotes(
            content: markdown, filename: "John.md"
        )
        XCTAssertEqual(notes.chapter(1)?.verses?.first?.footnotes?.first?.plainText,
            "An explanatory footnote.")
    }

    func testNotesMarkdownRoundTripKeepsIntroductionsRangesAndRepeatedFootnotes() throws {
        let source = """
        ---
        bookNumber: 43
        ---
        ## Chapter 1
        ### Introduction
        Opening[^intro].
        ### 1:1-2:3
        🌿 First[^7], repeated[^7].
        > [!footnote] 7
        > A verse footnote.
        ---
        [^intro]: A chapter footnote.
        """
        let manager = NotesImportExportManager.shared
        let book = try manager.parseMarkdownToNotes(content: source, filename: "untitled.md")
        let chapter = try XCTUnwrap(book.chapter(1))
        XCTAssertEqual(book.bookNumber, 43)
        XCTAssertEqual(chapter.introduction?.plainText, "Opening[^1].")
        XCTAssertEqual(chapter.footnotes?.first?.plainText, "A chapter footnote.")
        let note = try XCTUnwrap(chapter.verses?.first)
        XCTAssertEqual(note.ev, 43_002_003)
        XCTAssertEqual(note.commentary.plainText, "🌿 First[^1], repeated[^1].")
        XCTAssertEqual(note.footnotes?.count, 1)
        let restored = try manager.parseMarkdownToNotes(
            content: manager.generateMarkdown(from: book), filename: "John.md"
        )
        XCTAssertEqual(restored.chapter(1)?.introduction?.plainText, chapter.introduction?.plainText)
        XCTAssertEqual(restored.chapter(1)?.verses?.first?.commentary.plainText, note.commentary.plainText)
        XCTAssertEqual(restored.chapter(1)?.verses?.first?.footnotes?.first?.plainText, "A verse footnote.")
    }

    func testInvalidNotesMarkdownCannotOverwriteAnEarlierValidNote() async throws {
        let database = ModuleDatabase.shared
        let moduleID = "invalid-markdown-\(UUID().uuidString)"
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleID)
            try? database.deleteModule(id: moduleID)
        }
        try database.saveModule(Module(id: moduleID, type: .notes,
            name: "Notes fixture", filePath: "fixture.lamp", isEditable: true))
        let original = NoteEntry(moduleId: moduleID, verseId: 43_001_001, content: "Keep this note.")
        try database.saveImportedNoteEntry(original)
        do {
            _ = try await NotesImportExportManager.shared.importNotesFromMarkdownString("""
            ## John 1:1
            Replacement.
            ### 1:1000
            Invalid later note.
            """, moduleId: moduleID)
            XCTFail("An invalid reference must reject the whole import")
        } catch let error as LampLibraryError {
            guard case .invalidPersonalContent = error else {
                return XCTFail("Unexpected import error: \(error)")
            }
        } catch {
            return XCTFail("Unexpected import error: \(error)")
        }
        XCTAssertEqual(try database.getNoteEntry(id: original.id)?.content, "Keep this note.")
        XCTAssertEqual(try database.getNotesForVerse(moduleId: moduleID, verseId: 43_001_001).count, 1)
    }

    func testMultiBookNotesMarkdownAcceptsCrossChapterRanges() async throws {
        let moduleID = "markdown-ranges-\(UUID().uuidString)"
        defer {
            try? ModuleDatabase.shared.deleteAllEntriesForModule(moduleId: moduleID)
            try? ModuleDatabase.shared.deleteModule(id: moduleID)
        }
        let markdown = """
        # My Notes

        ## John

        ### Chapter 1

        #### 1:1-2:3

        The Word[^one].

        ---

        [^one]: An explanatory footnote.
        """
        let importedCount = try await NotesImportExportManager.shared
            .importNotesFromMarkdownString(markdown, moduleId: moduleID)
        XCTAssertEqual(importedCount, 1)
        let note = try XCTUnwrap(try ModuleDatabase.shared.getNotesForVerse(
            moduleId: moduleID, verseId: 43_001_001
        ).first)
        XCTAssertEqual(note.verseRefs, [43_002_003])
        XCTAssertEqual(note.footnotes?.first?.plainText, "An explanatory footnote.")
    }

    func testNotesMarkdownImportsReferenceHeadingsAcrossBooksWithoutATitle() async throws {
        let database = ModuleDatabase.shared
        let moduleID = "reference-headings-\(UUID().uuidString)"
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleID)
            try? database.deleteModule(id: moduleID)
        }
        let count = try await NotesImportExportManager.shared.importNotesFromMarkdownString("""
        ## John 1:1
        A note on John.
        ## Genesis 1:1
        A note on Genesis.
        """, moduleId: moduleID)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try database.getNotesForVerse(moduleId: moduleID, verseId: 43_001_001).first?.content,
            "A note on John.")
        XCTAssertEqual(try database.getNotesForVerse(moduleId: moduleID, verseId: 1_001_001).first?.content,
            "A note on Genesis.")
    }

    func testDevotionalMarkdownUsesSharedRichContentProjection() throws {
        let blocks: [DevotionalContentBlock] = [
            .heading("Hope", level: 2),
            .blockquote("First line\nSecond line"),
            .image(mediaId: "photo", caption: "Sunrise"),
            .audio(mediaId: "prayer", caption: "Prayer"),
            .table(headers: ["A", "B"], rows: [["1", "2"]]),
        ]
        let markdown = MarkdownDevotionalConverter.blocksToMarkdown(blocks)
        XCTAssertEqual(markdown, """
        ## Hope

        > First line\u{20}\u{20}
        > Second line

        ![Sunrise](media/photo)

        [Prayer](media/prayer)

        | A | B |
        | --- | --- |
        | 1 | 2 |
        """)

        let structured = DevotionalContent.structured(DevotionalStructuredContent(
            introduction: [.paragraph("Opening")],
            sections: [DevotionalSection(
                id: "section", level: 2, title: "Middle",
                blocks: [.paragraph("Body")],
                subsections: [DevotionalSection(
                    id: "subsection", level: 3, title: "Deeper",
                    blocks: [.paragraph("Inside")], subsections: nil
                )]
            )],
            conclusion: [.paragraph("Closing")]
        ))
        let devotional = Devotional(meta: DevotionalMeta(title: "Test"), content: structured)
        XCTAssertEqual(MarkdownDevotionalConverter.contentToMarkdown(devotional),
            "Opening\n\n## Middle\n\nBody\n\n### Deeper\n\nInside\n\nClosing")
        XCTAssertTrue(MarkdownDevotionalConverter.shouldRetainContentJSON(devotional))
        let revised = try MarkdownDevotionalConverter.revisingContent(
            structured,
            with: "Opening\n\n## Middle\n\nBody\n\n### Deeper\n\nChanged\n\nClosing"
        )
        guard case .structured(let retained) = revised else {
            return XCTFail("A body edit should keep the section tree")
        }
        XCTAssertEqual(retained.sections?.first?.id, "section")
        XCTAssertEqual(retained.sections?.first?.subsections?.first?.id, "subsection")
        XCTAssertEqual(retained.sections?.first?.subsections?.first?.blocks?.first?.content?.text,
            "Changed")
        let plain = Devotional(meta: DevotionalMeta(title: "Plain"),
            content: .blocks([.paragraph("Draft")]))
        XCTAssertFalse(MarkdownDevotionalConverter.shouldRetainContentJSON(plain))
    }

    func testDevotionalMarkdownUsesSharedRichBlockParser() {
        let markdown = """
        ##Heading without a space

        A __bold__ and _italic_ [link](https://example.com)[^note].

        1. First

          1. Child
            continuation
        2. Second

        [^note]: Footnote body

        ![Sunrise](media/photo)

        [Prayer](media/prayer)

        | A | B |
        | --- | --- |
        | 1 | 2 |
        """
        let blocks = MarkdownDevotionalConverter.markdownToBlocks(markdown)
        XCTAssertEqual(blocks.map(\.type), [
            .heading, .paragraph, .list, .image, .audio, .table,
        ])
        XCTAssertEqual(blocks[0].content?.text, "Heading without a space")
        XCTAssertEqual(blocks[1].content?.text, "A bold and italic link.")
        XCTAssertEqual(blocks[1].content?.annotations?.count, 3)
        XCTAssertEqual(blocks[1].content?.footnoteRefs?.first?.id, "note")
        XCTAssertEqual(blocks[2].items?.count, 2)
        XCTAssertEqual(blocks[2].items?.first?.children?.first?.content.text,
            "Child continuation")
        XCTAssertEqual(blocks[3].alignment, .center)
        XCTAssertEqual(blocks[4].showWaveform, true)
        XCTAssertEqual(blocks[5].tableData?.rows, [["1", "2"]])
    }

    func testDevotionalOutlineEditKeepsSectionIdentityThroughIOSBridge() throws {
        let original = DevotionalContent.structured(DevotionalStructuredContent(
            introduction: [.paragraph("Opening")],
            sections: [
                DevotionalSection(id: "alpha", level: 2, title: "Alpha",
                    blocks: [.paragraph("First")], subsections: nil),
                DevotionalSection(id: "beta", level: 2, title: "Beta",
                    blocks: [.paragraph("Second")], subsections: nil),
            ],
            conclusion: [.paragraph("Closing")]
        ))
        let edited = "Opening\n\n## Beta\n\nSecond\n\n## New\n\nAdded\n\n## Alpha\n\nFirst\n\nClosing"
        let revised = try MarkdownDevotionalConverter.revisingContent(original, with: edited)
        guard case .structured(let retained) = revised else {
            return XCTFail("An outline edit should keep structured content")
        }
        XCTAssertEqual(retained.sections?.map(\.title), ["Beta", "New", "Alpha"])
        XCTAssertEqual(retained.sections?.map(\.id), ["beta", nil, "alpha"])
        XCTAssertEqual(retained.introduction?.first?.content?.text, "Opening")
        XCTAssertEqual(retained.conclusion?.first?.content?.text, "Closing")
        let devotional = Devotional(meta: DevotionalMeta(title: "Test"), content: revised)
        XCTAssertEqual(MarkdownDevotionalConverter.contentToMarkdown(devotional), edited)
    }

    func testLeadingMarkdownLinkLoadsAsMarkdown() {
        let authored = "[Prayer](media/audio-id)\n\nA reflection."
        let devotional = Devotional(
            meta: DevotionalMeta(title: "Prayer"),
            content: .blocks(MarkdownDevotionalConverter.markdownToBlocks(authored)),
            markdownContent: authored
        )
        let row = DevotionalEntry(from: devotional, moduleId: "personal-devotionals")
        let restored = row.toDevotional()
        XCTAssertEqual(restored?.markdownContent, authored)
        var example = row
        example.contentJson = "{\"example\": true}"
        XCTAssertEqual(example.toDevotional()?.markdownContent, example.contentJson)
    }

    func testMultiDevotionalMarkdownPreservesRichFieldsAcrossImport() throws {
        let sourceID = "markdown-source-\(UUID().uuidString)"
        let targetID = "markdown-target-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        defer {
            for id in [sourceID, targetID] {
                try? database.deleteAllEntriesForModule(moduleId: id)
                try? database.deleteModule(id: id)
            }
        }
        try database.saveModule(Module(
            id: sourceID, type: .devotional, name: "Writing", filePath: "writing.lamp"
        ))
        try database.saveModule(Module(
            id: targetID, type: .devotional, name: "Imported", filePath: "imported.lamp"
        ))
        let rich = Devotional(
            meta: DevotionalMeta(
                title: "Morning Hope", subtitle: "Beginning well", author: "A Reader",
                date: "2026-08-03", tags: ["hope"], category: "reflection",
                series: DevotionalSeriesInfo(id: nil, name: "Daily Hope", order: 1),
                keyScriptures: [DevotionalKeyScripture(
                    sv: 43_001_001, ev: nil, label: "John 1:1"
                )]
            ),
            summary: .plain("God gives hope."),
            content: .blocks([
                .paragraph("Opening."), .heading("A body heading", level: 2),
                .paragraph("More detail.")
            ]),
            footnotes: [DevotionalFootnote(id: "one", content: .plain("A footnote."))]
        )
        try database.saveDevotionalEntry(DevotionalEntry(from: rich, moduleId: sourceID))
        let markdown = try MarkdownConverter.exportDevotionalsToMarkdown(moduleId: sourceID)
        XCTAssertTrue(markdown.contains("## A body heading"))
        let individual = try XCTUnwrap(
            MarkdownConverter.exportDevotionalsToMarkdownByEntry(moduleId: sourceID)["Morning Hope"]
        )
        XCTAssertTrue(individual.contains("series:"))
        XCTAssertTrue(individual.contains("## A body heading"))
        XCTAssertEqual(try LampPersonalMarkdownParser.devotionals(
            from: individual, filename: "Morning Hope"
        ).first?.footnotes, "[^one]: A footnote.")
        XCTAssertEqual(try MarkdownConverter.importDevotionalsFromMarkdown(
            markdown, moduleId: targetID
        ), 1)
        let imported = try database.read { db in
            try DevotionalEntry.filter(Column("module_id") == targetID).fetchOne(db)
        }
        let restored = try XCTUnwrap(imported?.toDevotional())
        XCTAssertEqual(restored.meta.subtitle, "Beginning well")
        XCTAssertEqual(restored.meta.author, "A Reader")
        XCTAssertEqual(restored.meta.tags, ["hope"])
        XCTAssertEqual(restored.meta.category, "reflection")
        XCTAssertEqual(restored.meta.series?.name, "Daily Hope")
        XCTAssertEqual(restored.meta.series?.order, 1)
        XCTAssertEqual(restored.meta.keyScriptures?.first?.sv, 43_001_001)
        XCTAssertEqual(restored.summary?.plainText, "God gives hope.")
        XCTAssertTrue(restored.markdownContent?.contains("## A body heading") == true)
        XCTAssertEqual(restored.footnotes?.first?.plainText, "A footnote.")
    }

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
        temporaryDirectory = nil
    }

    func testExplicitBackendAlwaysWinsLegacyResolution() {
        for backend in SyncBackend.allCases {
            let stored = SyncSettings(
                backend: backend,
                webdavURL: "https://example.com/dav",
                webdavUsername: "reader",
                backendSelectionWasExplicit: true
            )

            let resolved = LegacySyncBackendResolver.resolve(
                storedSettings: stored,
                iCloudContentState: .hasContent,
                isExistingInstallation: true
            )

            XCTAssertEqual(resolved.backend, backend)
            XCTAssertEqual(resolved.webdavURL, stored.webdavURL)
            XCTAssertEqual(resolved.webdavUsername, stored.webdavUsername)
            XCTAssertEqual(resolved.backendSelectionWasExplicit, true)
            XCTAssertNil(resolved.legacyICloudReconciliationPending)
        }
    }

    func testLegacyLocalSettingWithICloudContentStaysOnICloud() {
        let resolved = LegacySyncBackendResolver.resolve(
            storedSettings: SyncSettings(backend: .none),
            iCloudContentState: .hasContent,
            isExistingInstallation: true
        )

        XCTAssertEqual(resolved.backend, .icloudDrive)
        XCTAssertEqual(resolved.backendSelectionWasExplicit, true)
        XCTAssertEqual(resolved.legacyICloudReconciliationPending, true)
    }

    func testLegacyLocalSettingWithUnavailableICloudStaysOnICloudConservatively() {
        let resolved = LegacySyncBackendResolver.resolve(
            storedSettings: SyncSettings(backend: .none),
            iCloudContentState: .unavailable,
            isExistingInstallation: true
        )

        XCTAssertEqual(resolved.backend, .icloudDrive)
        XCTAssertEqual(resolved.backendSelectionWasExplicit, true)
        XCTAssertEqual(resolved.legacyICloudReconciliationPending, true)
    }

    func testLegacyLocalSettingWithoutICloudContentStaysLocal() {
        let resolved = LegacySyncBackendResolver.resolve(
            storedSettings: SyncSettings(backend: .none),
            iCloudContentState: .empty,
            isExistingInstallation: true
        )

        XCTAssertEqual(resolved.backend, .none)
        XCTAssertEqual(resolved.backendSelectionWasExplicit, true)
        XCTAssertNil(resolved.legacyICloudReconciliationPending)
    }

    func testOnlyExistingAmbiguousLocalSettingsInspectICloud() {
        XCTAssertTrue(
            LegacySyncBackendResolver.requiresICloudInspection(
                storedSettings: nil,
                isExistingInstallation: true
            )
        )
        XCTAssertTrue(
            LegacySyncBackendResolver.requiresICloudInspection(
                storedSettings: SyncSettings(backend: .none),
                isExistingInstallation: true
            )
        )
        XCTAssertFalse(
            LegacySyncBackendResolver.requiresICloudInspection(
                storedSettings: nil,
                isExistingInstallation: false
            )
        )
        XCTAssertFalse(
            LegacySyncBackendResolver.requiresICloudInspection(
                storedSettings: SyncSettings(backend: .webdav),
                isExistingInstallation: true
            )
        )
        XCTAssertFalse(
            LegacySyncBackendResolver.requiresICloudInspection(
                storedSettings: SyncSettings(
                    backend: .none,
                    backendSelectionWasExplicit: true
                ),
                isExistingInstallation: true
            )
        )
    }

    func testLegacyInstallWithICloudContentStaysOnICloud() {
        let resolved = LegacySyncBackendResolver.resolve(
            storedSettings: nil,
            iCloudContentState: .hasContent,
            isExistingInstallation: true
        )

        XCTAssertEqual(resolved.backend, .icloudDrive)
        XCTAssertEqual(resolved.legacyICloudReconciliationPending, true)
    }

    func testLegacyInstallWithUnavailableICloudStaysOnICloudConservatively() {
        let resolved = LegacySyncBackendResolver.resolve(
            storedSettings: nil,
            iCloudContentState: .unavailable,
            isExistingInstallation: true
        )

        XCTAssertEqual(resolved.backend, .icloudDrive)
        XCTAssertEqual(resolved.legacyICloudReconciliationPending, true)
    }

    func testFreshOrEmptyInstallDefaultsToLocal() {
        let fresh = LegacySyncBackendResolver.resolve(
            storedSettings: nil,
            iCloudContentState: .unavailable,
            isExistingInstallation: false
        )
        let empty = LegacySyncBackendResolver.resolve(
            storedSettings: nil,
            iCloudContentState: .empty,
            isExistingInstallation: true
        )

        XCTAssertEqual(fresh.backend, .none)
        XCTAssertEqual(fresh.backendSelectionWasExplicit, true)
        XCTAssertNil(fresh.legacyICloudReconciliationPending)
        XCTAssertEqual(empty.backend, .none)
        XCTAssertEqual(empty.backendSelectionWasExplicit, true)
        XCTAssertNil(empty.legacyICloudReconciliationPending)
    }

    func testBackendCapabilitiesKeepLocalAndWebDAVOutOfICloudDocuments() {
        XCTAssertFalse(SyncBackend.none.usesRemoteStorage)
        XCTAssertFalse(SyncBackend.none.usesICloudDocuments)
        XCTAssertTrue(SyncBackend.icloudDrive.usesRemoteStorage)
        XCTAssertTrue(SyncBackend.icloudDrive.usesICloudDocuments)
        XCTAssertTrue(SyncBackend.webdav.usesRemoteStorage)
        XCTAssertFalse(SyncBackend.webdav.usesICloudDocuments)
    }

    @MainActor
    func testFailedSwitchOnlyKeepsLocalNotesAndOldBackend() async throws {
        let coordinator = SyncCoordinator.shared
        let previousSettings = coordinator.settings
        var localSettings = previousSettings
        localSettings.backend = .none
        localSettings.webdavURL = nil
        let module = Module(
            id: "switch-only-\(UUID().uuidString)",
            type: .notes,
            name: "Switch test",
            filePath: "switch-test.lamp"
        )
        let note = NoteEntry(
            moduleId: module.id,
            verseId: 1_001_001,
            content: "Keep this note if target setup fails"
        )

        var workError: Error?
        do {
            try UserDatabase.shared.saveSyncSettings(localSettings)
            await coordinator.reloadSettings()
            try ModuleDatabase.shared.saveModule(module)
            try ModuleDatabase.shared.saveImportedNoteEntry(note)

            do {
                try await coordinator.switchBackend(to: .webdav, migrateData: false)
                XCTFail("An unconfigured WebDAV backend must stop the switch")
            } catch SyncError.notConfigured {
                // Publishing the target could not begin.
            }
            XCTAssertNotNil(try ModuleDatabase.shared.getNoteEntry(id: note.id))
            XCTAssertEqual(coordinator.settings.backend, .none)
        } catch {
            workError = error
        }

        try? ModuleDatabase.shared.deleteModule(id: module.id)
        try UserDatabase.shared.saveSyncSettings(previousSettings)
        await coordinator.reloadSettings()
        if let workError { throw workError }
    }

    @MainActor
    func testPendingBackendSwitchRestoresOldProviderAndKeepsNotes() async throws {
        let coordinator = SyncCoordinator.shared
        let originalSettings = coordinator.settings
        var previous = originalSettings
        previous.backend = .none
        previous.backendSelectionWasExplicit = true
        var attempted = previous
        attempted.backend = .webdav

        let module = Module(
            id: "pending-switch-\(UUID().uuidString)",
            type: .notes,
            name: "Pending switch test",
            filePath: "pending-switch-test.lamp"
        )
        let note = NoteEntry(
            moduleId: module.id,
            verseId: 1_001_001,
            content: "Keep this note while restoring the provider"
        )

        var workError: Error?
        do {
            try UserDatabase.shared.saveSyncSettings(previous)
            await coordinator.reloadSettings()
            try ModuleDatabase.shared.saveModule(module)
            try ModuleDatabase.shared.saveImportedNoteEntry(note)

            // Recreate the durable state after provider persistence but before
            // the module wipe, as if the app stopped at that point.
            try ModuleDatabase.shared.prepareBackendTransition(previousSettings: previous)
            try UserDatabase.shared.saveSyncSettings(attempted)
            await coordinator.reloadSettings()

            XCTAssertEqual(coordinator.settings.backend, .none)
            XCTAssertEqual(UserDatabase.shared.getSyncSettings()?.backend, SyncBackend.none)
            XCTAssertNil(try ModuleDatabase.shared.pendingBackendTransition())
            XCTAssertNotNil(try ModuleDatabase.shared.getNoteEntry(id: note.id))
        } catch {
            workError = error
        }

        try? ModuleDatabase.shared.clearPendingBackendTransition()
        try? ModuleDatabase.shared.deleteModule(id: module.id)
        try UserDatabase.shared.saveSyncSettings(originalSettings)
        await coordinator.reloadSettings()
        if let workError { throw workError }
    }

    func testICloudInspectionTreatsMissingOrEmptyDirectoriesAsEmpty() throws {
        let missing = temporaryDirectory.appendingPathComponent("Missing")
        XCTAssertEqual(
            ICloudModuleStorage.inspectExistingContent(documentsURL: missing),
            .empty
        )

        let notes = temporaryDirectory.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data("ignore me".utf8).write(
            to: notes.appendingPathComponent("readme.txt")
        )
        try FileManager.default.createDirectory(
            at: notes.appendingPathComponent("directory.lamp"),
            withIntermediateDirectories: true
        )

        XCTAssertEqual(
            ICloudModuleStorage.inspectExistingContent(documentsURL: temporaryDirectory),
            .empty
        )
    }

    func testICloudInspectionDetectsModuleAndPlaceholderFiles() throws {
        let notes = temporaryDirectory.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data([0x01]).write(to: notes.appendingPathComponent("notes.lamp"))

        XCTAssertEqual(
            ICloudModuleStorage.inspectExistingContent(documentsURL: temporaryDirectory),
            .hasContent
        )

        try FileManager.default.removeItem(at: notes.appendingPathComponent("notes.lamp"))
        try Data([0x01]).write(to: notes.appendingPathComponent(".notes.lamp.icloud"))

        XCTAssertEqual(
            ICloudModuleStorage.inspectExistingContent(documentsURL: temporaryDirectory),
            .hasContent
        )
    }

    func testICloudInspectionDetectsUserSettingsDatabase() throws {
        let userData = temporaryDirectory.appendingPathComponent("UserData")
        try FileManager.default.createDirectory(at: userData, withIntermediateDirectories: true)
        try Data([0x01]).write(
            to: userData.appendingPathComponent(".user-settings.db.icloud")
        )

        XCTAssertEqual(
            ICloudModuleStorage.inspectExistingContent(documentsURL: temporaryDirectory),
            .hasContent
        )
    }

    func testLegacySyncSettingsJSONDecodesWithoutReconciliationField() throws {
        let data = Data(#"{"backend":"none"}"#.utf8)
        let settings = try JSONDecoder().decode(SyncSettings.self, from: data)

        XCTAssertEqual(settings.backend, .none)
        XCTAssertNil(settings.backendSelectionWasExplicit)
        XCTAssertNil(settings.legacyICloudReconciliationPending)
    }

    func testBundledKJVsIsAvailableWithoutStorefrontResolution() throws {
        let database = BundledModuleDatabase.shared
        XCTAssertTrue(try database.isTranslationBundled(id: bundledID("KJVs")))
        XCTAssertNotNil(try database.getTranslation(id: bundledID("KJVs")))
        XCTAssertGreaterThan(try database.getTotalVerseCount(translationId: bundledID("KJVs")), 0)
    }

    func testBookModuleTypeDetectionRequiresBothBookTables() {
        XCTAssertEqual(
            ModuleType.detected(fromTableNames: ["book_modules", "book_sections"]),
            .book
        )
        XCTAssertNil(ModuleType.detected(fromTableNames: ["book_modules"]))
    }

    func testBookJSONDescriptorCountsNestedSectionsAndMedia() throws {
        let data = Data(#"""
        {
          "meta": {"id":"sample-book","type":"book","title":"Sample Book","author":"A. Reader"},
          "sections": [
            {"id":"part-1","type":"part","title":"Part One","sections":[
              {"id":"chapter-1","type":"chapter","title":"Chapter One","content":[]},
              {"id":"chapter-2","type":"chapter","title":"Chapter Two","content":[]}
            ]}
          ],
          "media": [
            {"id":"cover","type":"image","filename":"chapters/one/cover.jpg","mimeType":"image/jpeg"}
          ]
        }
        """#.utf8)

        let descriptor = try BookJSONImportDescriptor.decode(from: data)

        XCTAssertEqual(descriptor.id, "sample-book")
        XCTAssertEqual(descriptor.title, "Sample Book")
        XCTAssertEqual(descriptor.author, "A. Reader")
        XCTAssertEqual(descriptor.sectionCount, 3)
        XCTAssertEqual(descriptor.mediaReferences.map(\.id), ["cover"])
        XCTAssertEqual(descriptor.mediaReferences.first?.filename, "chapters/one/cover.jpg")
    }

    func testBookJSONDescriptorRejectsMediaPathTraversal() {
        let data = Data(#"""
        {
          "meta": {"id":"unsafe-book","type":"book","title":"Unsafe","language":"en"},
          "sections": [{"id":"one","type":"chapter","title":"One","content":[]}],
          "media": [{"id":"cover","type":"image","filename":"../cover.jpg","mimeType":"image/jpeg"}]
        }
        """#.utf8)

        XCTAssertThrowsError(try BookJSONImportDescriptor.decode(from: data)) { error in
            XCTAssertEqual(error as? BookJSONImportError, .unsafeMediaFilename)
        }
    }

    /// A picture named so that it decodes to one sync can't carry, a hidden
    /// file, is refused before the book is saved; one on the web is not.
    func testBookJSONDescriptorRefusesAPictureNameSyncCantCarry() throws {
        func book(naming filename: String) -> Data {
            Data("""
            {
              "meta": {"id":"named-book","type":"book","title":"Named","language":"en"},
              "sections": [{"id":"one","type":"chapter","title":"One","content":[]}],
              "media": [{"id":"cover","type":"image","filename":"\(filename)","mimeType":"image/png"}]
            }
            """.utf8)
        }
        XCTAssertThrowsError(try BookJSONImportDescriptor.decode(from: book(naming: "%2Ecover.png"))) { error in
            XCTAssertEqual(error as? BookJSONImportError, .unsafeMediaFilename)
        }
        XCTAssertNoThrow(try BookJSONImportDescriptor.decode(from: book(naming: "https://example.org/cover.png")))
        XCTAssertNoThrow(try BookJSONImportDescriptor.decode(from: book(naming: "plates/Figure%201.png")))
    }

    func testBookSectionKeepsValidBlocksAroundMalformedEntry() {
        let section = BookSection(
            id: "book:chapter", moduleId: "book", sectionId: "chapter",
            parentId: nil, sectionType: "chapter", number: nil,
            title: "Chapter", subtitle: nil, depth: 0, orderIndex: 0,
            keyScripturesJson: nil,
            contentJson: #"[{"type":"paragraph","content":{"text":"First"}},{"type":42},{"type":"heading","content":{"text":"Last"}}]"#,
            searchText: "First Last"
        )
        XCTAssertEqual(section.contentBlocks.map(\.type), ["paragraph", "heading"])
    }

    func testBookSectionDecodesRichTableCells() {
        let section = BookSection(
            id: "book:table", moduleId: "book", sectionId: "table",
            parentId: nil, sectionType: "chapter", number: nil,
            title: "Table", subtitle: nil, depth: 0, orderIndex: 0,
            keyScripturesJson: nil,
            contentJson: #"[{"type":"table","columnCount":2,"rows":[{"cells":[{"column":0,"colSpan":2,"header":true,"content":{"text":"John 1:1","annotations":[{"type":"scripture","start":0,"end":8,"data":{"sv":43001001,"source":"KJV"}}]}}]}]}]"#,
            searchText: "John 1:1"
        )
        let cell = section.contentBlocks.first?.rows.first?.cells.first
        XCTAssertEqual(cell?.columnSpan, 2)
        XCTAssertEqual(cell?.content.annotations.first?.data?.source, "KJV")
    }

    func testBookAnnotatedTextDecodesScriptureAndFootnoteLinks() throws {
        let data = Data(#"""
        {
          "text": "See note",
          "annotations": [
            {"type":"scripture","start":0,"end":3,"data":{"refs":[{"sv":43003016,"ev":43003017}]}},
            {"type":"footnote","start":4,"end":8,"data":{"footnoteId":"note-1"}}
          ],
          "footnote_refs": [{"id":"note-2","offset":8}]
        }
        """#.utf8)

        let text = try JSONDecoder().decode(BookAnnotatedText.self, from: data)

        XCTAssertEqual(text.annotations.first?.data?.references.first?.startReference, 43_003_016)
        XCTAssertEqual(text.annotations.last?.data?.footnoteID, "note-1")
        XCTAssertEqual(text.footnoteReferences.first?.id, "note-2")
    }

    func testBookSectionHierarchyPreservesNestedAndOrphanedSections() {
        func section(_ id: String, parent: String? = nil, depth: Int = 0) -> BookSection {
            BookSection(
                id: id,
                moduleId: "sample",
                sectionId: id,
                parentId: parent,
                sectionType: depth == 0 ? "part" : "chapter",
                number: nil,
                title: id.capitalized,
                subtitle: nil,
                depth: depth,
                orderIndex: 0,
                keyScripturesJson: nil,
                contentJson: "[]",
                searchText: id
            )
        }
        let sections = [
            section("sample:part"),
            section("sample:chapter", parent: "sample:part", depth: 1),
            section("sample:orphan", parent: "sample:missing", depth: 1),
        ]

        let roots = BookSectionHierarchy.roots(from: sections)

        XCTAssertEqual(roots.map(\.id), ["sample:part", "sample:orphan"])
        XCTAssertEqual(roots.first?.children?.map(\.id), ["sample:chapter"])
    }

    func testEarlierBookPositionsMoveIntoTheSharedStoreOnce() throws {
        let suiteName = "BookReadingStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // As the previous version kept them: a position with its time, and,
        // older still, a section alone.
        let readAt = Date(timeIntervalSince1970: 1_793_000_000)
        defaults.set(
            Data(#"{"sectionID":"book-a:chapter-4","sectionTitle":"Four","blockIndex":212,"updatedAt":\#(readAt.timeIntervalSinceReferenceDate)}"#.utf8),
            forKey: "books.readingPosition.book-a"
        )
        defaults.set("book-a:chapter-1", forKey: "books.readingProgress.book-a")
        defaults.set("book-b:chapter-7", forKey: "books.readingProgress.book-b")

        let store = BookReadingState.store(defaults: defaults)

        XCTAssertEqual(store.position(for: "book-a")?.sectionID, "book-a:chapter-4")
        XCTAssertEqual(store.position(for: "book-a")?.blockIndex, 212)
        XCTAssertEqual(store.position(for: "book-a")?.updatedAt, readAt)
        // A section kept without a time, at 0, so another device's outranks it.
        XCTAssertEqual(store.position(for: "book-b")?.sectionID, "book-b:chapter-7")
        XCTAssertEqual(store.position(for: "book-b")?.blockIndex, -1)
        XCTAssertEqual(store.position(for: "book-b")?.updatedAt, Date(timeIntervalSince1970: 0))
        XCTAssertNil(defaults.object(forKey: "books.readingPosition.book-a"))
        XCTAssertNil(defaults.object(forKey: "books.readingProgress.book-b"))

        // Once: a key an older install writes later isn't read again.
        defaults.set("book-c:chapter-1", forKey: "books.readingProgress.book-c")
        XCTAssertNil(BookReadingState.store(defaults: defaults).position(for: "book-c"))
    }

    func testBookJSONImportsThroughSharedCompilerWithSiblingMedia() async throws {
        let moduleID = "book-import-test-\(UUID().uuidString.lowercased())"
        let sourceDirectory = temporaryDirectory.appendingPathComponent(moduleID, isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let jsonURL = sourceDirectory.appendingPathComponent("source.json")
        let coverURL = sourceDirectory.appendingPathComponent("chapters/one/cover.jpg")
        try FileManager.default.createDirectory(
            at: coverURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: coverURL)
        let json = """
        {
          "meta": {
            "schemaVersion": "1.0",
            "id": "\(moduleID)",
            "type": "book",
            "title": "Imported Book",
            "language": "en",
            "coverMediaId": "cover",
            "genre": "first-principles"
          },
          "sections": [
            {
              "id": "chapter-1",
              "type": "chapter",
              "title": "Chapter One",
              "content": [
                {"type": "paragraph", "content": {"text": "A tested paragraph."}}
              ]
            }
          ],
          "media": [
            {"id":"cover","type":"image","filename":"chapters/one/cover.jpg","mimeType":"image/jpeg"}
          ]
        }
        """
        try Data(json.utf8).write(to: jsonURL)
        defer {
            try? ModuleDatabase.shared.deleteAllEntriesForModule(moduleId: moduleID)
            try? ModuleDatabase.shared.deleteModule(id: moduleID)
            try? ModuleMediaStorage.shared.deleteAllMedia(for: moduleID)
        }

        try await ModuleSyncManager.shared.importDocument(
            ModuleSyncManager.readDocument(at: jsonURL)
        )

        XCTAssertEqual(try ModuleDatabase.shared.books.getBookModule(id: moduleID)?.title, "Imported Book")
        XCTAssertEqual(try ModuleDatabase.shared.books.getBookModule(id: moduleID)?.genre, "first-principles")
        XCTAssertEqual(try ModuleDatabase.shared.books.getBookSections(moduleId: moduleID).count, 1)
        let mediaRef = try XCTUnwrap(try ModuleDatabase.shared.books.getBookModule(id: moduleID)?.coverMediaReference)
        XCTAssertNotNil(ModuleMediaStorage.shared.getMediaURL(for: mediaRef, moduleId: moduleID))
    }

    @MainActor
    func testSavingDeviceSyncConfigurationKeepsSharedRevision() throws {
        let previous = UserDatabase.shared.getSyncSettings()
        defer { try? UserDatabase.shared.restoreLocalSyncSettings(previous) }
        let before = try UserDatabase.shared.syncSnapshot().settings.updatedAt

        try UserDatabase.shared.saveSyncSettings(SyncSettings(
            backend: .webdav,
            webdavURL: "https://local.example/library"
        ))

        XCTAssertEqual(try UserDatabase.shared.syncSnapshot().settings.updatedAt, before)
    }

    // MARK: - Guarded first settings upload

    /// An older install: unsynced local changes and no saved baseline, so its
    /// first pass is a guarded upload. This device has finished one reading
    /// the server may lack; the server has finished one this device lacks.
    private struct GuardedFirstUpload {
        let state: SettingsArchiveState
        let storage: SettingsArchiveStorage
        let localReading: String
        let serverReading: String
        let restore: () -> Void
    }

    @MainActor
    private func guardedFirstUpload(
        storedToken: String?,
        serverRevision: String,
        archived: Bool = false,
        serverHasLocalReading: Bool = false
    ) async throws -> GuardedFirstUpload {
        let keys = [
            "UserSettingsSync.remoteChangeToken",
            "UserSettingsSync.readingsBase.v1",
            "UserDatabase.lastExportedAt"
        ]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        let localReading = "guarded-local-\(UUID().uuidString)"
        let serverReading = "guarded-server-\(UUID().uuidString)"
        let restore = {
            try? UserDatabase.shared.removeCompletedReading(localReading)
            try? UserDatabase.shared.removeCompletedReading(serverReading)
            for (key, value) in zip(keys, previous) {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        if let storedToken {
            UserDefaults.standard.set(storedToken, forKey: keys[0])
        }

        // Finishing a reading is the unsynced change.
        try UserDatabase.shared.addCompletedReading(localReading)
        XCTAssertTrue(UserDatabase.shared.hasUnsyncedChanges)

        // The server holds the same settings, with the other reading, as the
        // pre-archive legacy file or inside the archive.
        try UserDatabase.shared.checkpointForSync()
        let remoteURL = temporaryDirectory
            .appendingPathComponent("guarded-\(UUID().uuidString).db")
        try FileManager.default.copyItem(
            at: UserDatabase.shared.databaseURL, to: remoteURL
        )
        let queue = try DatabaseQueue(path: remoteURL.path)
        _ = try await queue.writeWithoutTransaction { db in
            if !serverHasLocalReading {
                _ = try CompletedReading.deleteOne(db, key: localReading)
            }
            try CompletedReading(id: serverReading).insert(db)
            try db.checkpoint(.truncate)
        }
        let remoteData = try Data(contentsOf: remoteURL)
        let state = SettingsArchiveState()
        if archived {
            let archive = try LampSyncSettingsArchive.replacingData(
                remoteData, in: nil, observedLegacy: nil
            )
            await state.seed(
                path: LampSyncLayout.archivePath,
                file: LampSyncRemoteFile(
                    data: try archive.compressedData(), revision: serverRevision
                )
            )
        } else {
            await state.seed(
                path: LampSyncLayout.userSettingsPath,
                file: LampSyncRemoteFile(data: remoteData, revision: serverRevision)
            )
        }
        return GuardedFirstUpload(
            state: state,
            storage: SettingsArchiveStorage(state: state),
            localReading: localReading,
            serverReading: serverReading,
            restore: restore
        )
    }

    /// The finished readings in a settings database as stored on the server.
    private func readingIDs(inSettingsDatabase data: Data) throws -> Set<String> {
        let url = temporaryDirectory
            .appendingPathComponent("remote-\(UUID().uuidString).db")
        try data.write(to: url)
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        return Set(try queue.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM completed_readings")
        })
    }

    private func publishedReadingIDs(in state: SettingsArchiveState) async throws -> Set<String> {
        let file = await state.file(LampSyncLayout.archivePath)
        let archive = try LampSyncArchive.decode(compressedData: XCTUnwrap(file?.data))
        return try readingIDs(
            inSettingsDatabase: XCTUnwrap(LampSyncSettingsArchive.data(in: archive))
        )
    }

    @MainActor
    func testSettingsPlanMergesIndependentReadingEditsBeforePublish() throws {
        var baseSettings = UserSettings()
        baseSettings.updatedAt = Date(timeIntervalSince1970: 100)
        let localSettings = baseSettings
        var remoteSettings = baseSettings
        remoteSettings.planWpm = 220
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 200)
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: "old",
            readingIDs: ["kept", "deleted-locally", "deleted-remotely"],
            settings: baseSettings
        )
        let plan = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: localSettings,
            localReadings: ["kept", "deleted-remotely", "added-locally"].map { CompletedReading(id: $0) },
            remoteSettings: remoteSettings,
            remoteReadings: ["kept", "deleted-locally", "added-remotely"].map { CompletedReading(id: $0) },
            base: base
        )
        XCTAssertEqual(plan.settings, remoteSettings)
        XCTAssertEqual(Set(plan.readingIDs), Set(["kept", "added-locally", "added-remotely"]))
        XCTAssertEqual(Set(plan.readings.map(\.id)), Set(plan.readingIDs))
        XCTAssertTrue(plan.needsPublish)
    }

    @MainActor
    func testSettingsPlanKeepsBothDevicesEditsToDifferentSettings() throws {
        var baseSettings = UserSettings()
        baseSettings.updatedAt = Date(timeIntervalSince1970: 100)
        var localSettings = baseSettings
        localSettings.readerFontSize = 22
        localSettings.updatedAt = Date(timeIntervalSince1970: 300)
        var remoteSettings = baseSettings
        remoteSettings.selectedPlanIds = "the_bible_companion"
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 200)
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: "old", readingIDs: [], settings: baseSettings
        )

        // Refused, this failed every library pass from then on.
        let plan = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: localSettings,
            localReadings: [],
            remoteSettings: remoteSettings,
            remoteReadings: [],
            base: base
        )
        let merged = try XCTUnwrap(plan.settings)
        XCTAssertEqual(merged.readerFontSize, 22)
        XCTAssertEqual(merged.selectedPlanIds, "the_bible_companion")
        XCTAssertEqual(merged.updatedAt, localSettings.updatedAt)
        XCTAssertTrue(plan.needsPublish)

        // The merge names every setting; one added since must join it, or a
        // change to it made on two devices at once keeps only the remote's.
        XCTAssertEqual(
            Mirror(reflecting: UserSettings()).children.count, 28,
            "A new setting needs a line in UserSettingsSyncManager.mergingFields"
        )
    }

    /// The default commentary is a choice that travels, and a row written
    /// by a build that doesn't know it leaves this device's alone.
    @MainActor
    func testADefaultCommentaryOutlivesARowWrittenWithoutIt() {
        var baseSettings = UserSettings()
        baseSettings.defaultCommentarySeries = "Treasury of Scripture Knowledge, Enhanced v1.2"
        baseSettings.updatedAt = Date(timeIntervalSince1970: 100)
        var remoteSettings = baseSettings
        remoteSettings.defaultCommentarySeries = nil
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(UserSettingsSyncManager.mergingFields(
            base: baseSettings, local: baseSettings, remote: remoteSettings
        ).defaultCommentarySeries, "Treasury of Scripture Knowledge, Enhanced v1.2")

        remoteSettings.defaultCommentarySeries = "Matthew Henry"
        XCTAssertEqual(UserSettingsSyncManager.mergingFields(
            base: baseSettings, local: baseSettings, remote: remoteSettings
        ).defaultCommentarySeries, "Matthew Henry")

        // "None" chosen there is a choice, and arrives.
        remoteSettings.defaultCommentarySeries = ""
        XCTAssertEqual(UserSettingsSyncManager.mergingFields(
            base: baseSettings, local: baseSettings, remote: remoteSettings
        ).defaultCommentarySeries, "")
    }

    @MainActor
    func testAnAIChoiceOutlivesARowWrittenWithoutIt() {
        var baseSettings = UserSettings()
        baseSettings.aiEnabled = true
        baseSettings.updatedAt = Date(timeIntervalSince1970: 100)
        let localSettings = baseSettings
        // An older build writes the row back without the setting, and with
        // an edit of its own.
        var remoteSettings = baseSettings
        remoteSettings.aiEnabled = nil
        remoteSettings.readerFontSize = 20
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 200)

        let merged = UserSettingsSyncManager.mergingFields(
            base: baseSettings, local: localSettings, remote: remoteSettings
        )
        XCTAssertEqual(merged.aiEnabled, true)
        XCTAssertEqual(merged.readerFontSize, 20)

        // A choice made there still arrives.
        remoteSettings.aiEnabled = false
        XCTAssertEqual(UserSettingsSyncManager.mergingFields(
            base: baseSettings, local: localSettings, remote: remoteSettings
        ).aiEnabled, false)

        // And nothing chosen anywhere is not a choice.
        XCTAssertNil(UserSettingsSyncManager.mergingFields(
            base: UserSettings(), local: UserSettings(), remote: UserSettings()
        ).aiEnabled)
        XCTAssertFalse(AIFeatures.isEnabled(in: UserSettings()))
    }

    @MainActor
    func testSettingsPlanGivesASettingBothChangedToTheLaterEdit() throws {
        var baseSettings = UserSettings()
        baseSettings.updatedAt = Date(timeIntervalSince1970: 100)
        var localSettings = baseSettings
        localSettings.planWpm = 200
        var remoteSettings = baseSettings
        remoteSettings.planWpm = 220
        remoteSettings.readerFontSize = 20
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: "old", readingIDs: [], settings: baseSettings
        )
        func merge() throws -> UserSettings? {
            try UserSettingsSyncManager.shared.planSettingsMerge(
                localSettings: localSettings,
                localReadings: [],
                remoteSettings: remoteSettings,
                remoteReadings: [],
                base: base
            ).settings
        }

        localSettings.updatedAt = Date(timeIntervalSince1970: 300)
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(try merge()?.planWpm, 200)
        XCTAssertEqual(try merge()?.readerFontSize, 20)

        localSettings.updatedAt = Date(timeIntervalSince1970: 200)
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 300)
        XCTAssertEqual(try merge()?.planWpm, 220)

        // A tie goes to the copy already there.
        remoteSettings.updatedAt = localSettings.updatedAt
        XCTAssertEqual(try merge()?.planWpm, 220)
    }

    @MainActor
    func testSettingsPlanConvergesReadingCompletionDates() throws {
        let settings = UserSettings()
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: "old", readingIDs: ["reading"], settings: settings
        )
        let older = CompletedReading(
            id: "reading", completedAt: Date(timeIntervalSince1970: 100)
        )
        let newer = CompletedReading(
            id: "reading", completedAt: Date(timeIntervalSince1970: 200)
        )
        let localWins = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: settings, localReadings: [newer],
            remoteSettings: settings, remoteReadings: [older], base: base
        )
        XCTAssertEqual(localWins.readings, [newer])
        XCTAssertTrue(localWins.needsPublish)

        let remoteWins = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: settings, localReadings: [older],
            remoteSettings: settings, remoteReadings: [newer], base: base
        )
        XCTAssertEqual(remoteWins.readings, [newer])
        XCTAssertFalse(remoteWins.needsPublish)
    }

    @MainActor
    func testSettingsPlanRejectsEqualTimeWithDifferentReadingData() throws {
        let settings = UserSettings()
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: "old", readingIDs: ["reading"], settings: settings
        )
        let local = CompletedReading(
            id: "reading", completedAt: Date(timeIntervalSince1970: 100)
        )
        var remote = local
        remote.planId = "other"

        do {
            _ = try UserSettingsSyncManager.shared.planSettingsMerge(
                localSettings: settings, localReadings: [local],
                remoteSettings: settings, remoteReadings: [remote], base: base
            )
            XCTFail("Equal completion times with different rows must conflict")
        } catch SyncError.conflictDetected {
            // A deterministic winner cannot be inferred from the timestamp.
        }
    }

    @MainActor
    func testSettingsPlanWithoutBaseKeepsRowsFromBothSides() throws {
        var localSettings = UserSettings()
        localSettings.updatedAt = Date(timeIntervalSince1970: 200)
        localSettings.planWpm = 240
        var remoteSettings = UserSettings()
        remoteSettings.updatedAt = Date(timeIntervalSince1970: 100)
        let remoteReading = CompletedReading(id: "remote-reading")

        // Without a baseline a row only one side holds is either an addition
        // here or a deletion there. Refusing the merge settled neither, and
        // left the device unable to record the baseline that would tell them
        // apart, so both rows are kept and the deletion is the thing given up.
        let bootstrapped = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: localSettings,
            localReadings: [CompletedReading(id: "local-reading")],
            remoteSettings: remoteSettings,
            remoteReadings: [remoteReading],
            base: nil
        )
        XCTAssertEqual(
            Set(bootstrapped.readings.map(\.id)), ["local-reading", "remote-reading"]
        )
        XCTAssertTrue(bootstrapped.needsPublish)

        let plan = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: localSettings,
            localReadings: [remoteReading],
            remoteSettings: remoteSettings,
            remoteReadings: [remoteReading],
            base: nil
        )
        XCTAssertNil(plan.settings)
        XCTAssertEqual(plan.readings, [remoteReading])
        XCTAssertTrue(plan.needsPublish)
    }

    @MainActor
    func testSettingsPlanWithoutBaseKeepsTheLibrarysSettingsOverAFreshInstall() throws {
        // A fresh install's row is stamped at install, so it is newer than
        // the library's. Its untouched settings must not reset the library's.
        var fresh = try UserDatabase.shared.factorySettings()
        fresh.updatedAt = Date(timeIntervalSince1970: 300)
        var library = fresh
        library.updatedAt = Date(timeIntervalSince1970: 100)
        library.planReaderCount = 3
        library.planExternalBible = "Logos"
        library.planWpm = 220

        let joined = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: fresh, localReadings: [],
            remoteSettings: library, remoteReadings: [], base: nil
        )
        XCTAssertEqual(joined.settings?.planReaderCount, 3)
        XCTAssertEqual(joined.settings?.planExternalBible, "Logos")
        XCTAssertEqual(joined.settings?.planWpm, 220)
        XCTAssertFalse(joined.needsPublish, "Nothing of the fresh install's to send")

        // A setting chosen here before joining is kept and sent; one both
        // chose goes to the later edit.
        var chosen = fresh
        chosen.readerCrossReferenceSort = "c"
        chosen.planWpm = 260
        let mixed = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: chosen, localReadings: [],
            remoteSettings: library, remoteReadings: [], base: nil
        )
        XCTAssertEqual(mixed.settings?.readerCrossReferenceSort, "c")
        XCTAssertEqual(mixed.settings?.planReaderCount, 3)
        XCTAssertEqual(mixed.settings?.planWpm, 260)
        XCTAssertTrue(mixed.needsPublish)
    }

    @MainActor
    func testLocalOnlyDefaultModulesDoNotRequireRemoteStorage() async throws {
        let coordinator = SyncCoordinator.shared
        let previous = coordinator.settings
        var localOnly = previous
        localOnly.backend = .none
        localOnly.backendSelectionWasExplicit = true
        let database = ModuleDatabase.shared
        let hadNotes = try database.registry.getModule(id: "notes") != nil
        let hadDevotionals = try database.registry.getModule(id: WritingCollection.id) != nil

        var workError: Error?
        do {
            try UserDatabase.shared.saveSyncSettings(localOnly)
            await coordinator.reloadSettings()
            try await ModuleSyncManager.shared.ensureDefaultNotesModule()
            async let firstDevotionalSetup: Void =
                ModuleSyncManager.shared.ensureDefaultDevotionalsModule()
            async let secondDevotionalSetup: Void =
                ModuleSyncManager.shared.ensureDefaultDevotionalsModule()
            try await firstDevotionalSetup
            try await secondDevotionalSetup
            XCTAssertFalse(try database.registry.getAllModules(type: .notes).isEmpty)
            XCTAssertTrue(try database.registry.getAllModules(type: .devotional)
                .contains(where: { $0.isEditable }))
        } catch {
            workError = error
        }

        try UserDatabase.shared.saveSyncSettings(previous)
        await coordinator.reloadSettings()
        if !hadNotes { try? database.deleteModule(id: "notes") }
        if !hadDevotionals { try? database.deleteModule(id: WritingCollection.id) }
        if let workError { throw workError }
    }

    // MARK: - Taking modules in

    func testHighlightExportKeepsModuleIDSeparateFromSetID() async throws {
        let moduleID = "roundtrip-highlights-\(UUID().uuidString.lowercased())"
        let setID = UUID().uuidString
        let database = ModuleDatabase.shared
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleID)
            try? database.deleteModule(id: moduleID)
        }
        try database.saveModule(Module(
            id: moduleID, type: .highlights, name: "Highlights",
            filePath: "\(moduleID).lamp", fileHash: nil,
            isEditable: true
        ))
        try database.saveHighlightSet(HighlightSet(
            id: setID, moduleId: moduleID, name: "Highlights",
            translationId: "ESV", created: 1700000000,
            lastModified: 1700000100
        ))
        try database.saveHighlight(HighlightEntry(
            setId: setID, ref: 43003016, sc: 0, ec: 3
        ))

        let module = try XCTUnwrap(database.registry.getModule(id: moduleID))
        let body = try ModuleSyncManager.shared.exportHighlightModuleToSQLite(module)
        XCTAssertEqual(try LampPortableModuleInspector.inspect(
            compressedData: body, requireImportSchema: true
        ).id, moduleID)
        XCTAssertEqual(try LampWebDAVPersonalArchiveAdapter.highlightSetID(in: body), setID)

        try database.deleteAllEntriesForModule(moduleId: moduleID)
        try database.deleteModule(id: moduleID)
        let revision = LampSyncContentRevision.digest(for: body)
        try await ModuleSyncManager.shared.takeIn(.highlights, from: ModuleJSONStorage(
                moduleID: moduleID, moduleType: .highlights,
                hash: revision, data: body, fileName: "\(moduleID).lamp"
            )
        )
        XCTAssertEqual(try database.getHighlightSet(id: setID)?.moduleId, moduleID)
        XCTAssertEqual(try database.getHighlightCount(setId: setID), 1)

        // Old iOS exports had only the set ID in highlight_meta. The file's
        // canonical path supplies the module ID when that header is absent.
        try database.deleteAllEntriesForModule(moduleId: moduleID)
        try database.deleteModule(id: moduleID)
        let legacyURL = temporaryDirectory.appendingPathComponent("legacy-highlights.sqlite")
        let decompressed = try (body as NSData).decompressed(using: .zlib) as Data
        try decompressed.write(to: legacyURL)
        do {
            let source = try DatabaseQueue(path: legacyURL.path)
            try await source.write { db in
                try db.execute(sql: "DROP TABLE module_format")
            }
        }
        let legacyBody = try (Data(contentsOf: legacyURL) as NSData)
            .compressed(using: .zlib) as Data
        try await ModuleSyncManager.shared.takeIn(.highlights, from: ModuleJSONStorage(
                moduleID: moduleID, moduleType: .highlights,
                hash: "legacy-revision", data: legacyBody,
                fileName: "\(moduleID).lamp"
            )
        )
        XCTAssertEqual(try database.getHighlightSet(id: setID)?.moduleId, moduleID)
        XCTAssertEqual(try database.getHighlightCount(setId: setID), 1)
    }

    func testPendingNoteConflictsPersistAndBlockExportUntilResolved() async throws {
        let moduleId = "sync-conflict-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        let module = Module(
            id: moduleId,
            type: .notes,
            name: "Conflict test",
            filePath: "\(moduleId).lamp",
            fileHash: "remote-revision",
            isEditable: true
        )
        try database.saveModule(module)
        defer {
            try? database.replacePendingModuleConflicts(
                moduleId: moduleId,
                type: .notes,
                conflicts: [NoteConflict](),
                key: { $0.id }
            )
            try? database.deleteModule(id: moduleId)
        }

        let local = NoteEntry(
            id: "local",
            moduleId: moduleId,
            verseId: 1_001_001,
            content: "local",
            lastModified: 42
        )
        let remote = NoteEntry(
            id: "remote",
            moduleId: moduleId,
            verseId: 1_001_001,
            content: "remote",
            lastModified: 42
        )
        let conflict = NoteConflict(
            id: String(local.verseId),
            verseId: local.verseId,
            localEntry: local,
            cloudEntry: remote
        )
        try database.replacePendingModuleConflicts(
            moduleId: moduleId,
            type: .notes,
            conflicts: [conflict],
            key: { $0.id }
        )

        let restored = try XCTUnwrap(
            database.firstPendingModuleConflicts(type: .notes, as: NoteConflict.self)
        )
        XCTAssertEqual(restored.moduleId, moduleId)
        XCTAssertEqual(restored.conflicts.map(\.cloudEntry.content), ["remote"])
        XCTAssertTrue(try database.hasPendingModuleConflicts(moduleId: moduleId))

        XCTAssertFalse(try database.removePendingModuleConflict(
            moduleId: moduleId,
            type: .notes,
            key: conflict.id
        ))
        XCTAssertFalse(try database.hasPendingModuleConflicts(moduleId: moduleId))
        XCTAssertTrue(try database.pendingModulePublications(type: .notes).contains(moduleId))
    }

    func testMismatchedPortableModuleIdentityKeepsInstalledRows() async throws {
        let moduleId = "portable-preflight-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        try database.saveModule(Module(
            id: moduleId, type: .dictionary, name: "Installed dictionary",
            filePath: "\(moduleId).lamp", fileHash: "installed-revision",
            isEditable: false
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleId)
            try? database.deleteModule(id: moduleId)
        }
        try database.write { db in
            try DictionaryEntry(
                moduleId: moduleId, key: "G1", lemma: "installed entry"
            ).insert(db)
        }
        let sourceURL = temporaryDirectory.appendingPathComponent("different.db")
        let source = try DatabaseQueue(path: sourceURL.path)
        try await source.write { db in
            try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
            try db.execute(
                sql: "INSERT INTO module_format VALUES (?, ?)",
                arguments: ["different-module", "dictionary"]
            )
        }
        let archive = try (Data(contentsOf: sourceURL) as NSData).compressed(using: .zlib) as Data
        let storage = ModuleJSONStorage(
            moduleID: moduleId, moduleType: .dictionary,
            hash: "changed-revision", data: archive,
            fileName: "\(moduleId).lamp"
        )

        do {
            try await ModuleSyncManager.shared.takeIn(.dictionary, from: storage)
            XCTFail("A portable body with a different ID must stop before replacing rows")
        } catch ModuleSyncError.importFailed {
            // Verify the installed rows below.
        }

        let entries = try database.read { db in
            try DictionaryEntry.filter(Column("module_id") == moduleId).fetchAll(db)
        }
        XCTAssertEqual(entries.map(\.lemma), ["installed entry"])
        XCTAssertEqual(try database.registry.getModule(id: moduleId)?.fileHash, "installed-revision")

    }

    func testFailedSQLiteCopyRollsBackInstalledModule() async throws {
        let moduleId = "sqlite-rollback-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        try database.saveModule(Module(
            id: moduleId, type: .dictionary, name: "Installed dictionary",
            filePath: "\(moduleId).lamp", fileHash: "installed-revision",
            isEditable: false
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleId)
            try? database.deleteModule(id: moduleId)
        }
        try database.write { db in
            try DictionaryEntry(
                moduleId: moduleId, key: "G1", lemma: "installed entry"
            ).insert(db)
        }
        let sourceURL = temporaryDirectory.appendingPathComponent("missing-entries.db")
        let source = try DatabaseQueue(path: sourceURL.path)
        try await source.write { db in
            try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
            try db.execute(
                sql: "INSERT INTO module_format VALUES (?, ?)",
                arguments: [moduleId, "dictionary"]
            )
        }
        let archive = try (Data(contentsOf: sourceURL) as NSData).compressed(using: .zlib) as Data
        let storage = ModuleJSONStorage(
            moduleID: moduleId, moduleType: .dictionary,
            hash: "broken-revision", data: archive,
            fileName: "\(moduleId).lamp"
        )

        do {
            try await ModuleSyncManager.shared.takeIn(.dictionary, from: storage)
            XCTFail("A source without dictionary entries must fail during the copy")
        } catch {
            // Verify the old rows and revision survived the failed copy.
        }

        let entries = try database.read { db in
            try DictionaryEntry.filter(Column("module_id") == moduleId).fetchAll(db)
        }
        XCTAssertEqual(entries.map(\.lemma), ["installed entry"])
        XCTAssertEqual(try database.registry.getModule(id: moduleId)?.fileHash, "installed-revision")

        try await source.write { db in
            try db.execute(sql: """
                CREATE TABLE dictionary_entries (
                    id TEXT, module_id TEXT, key TEXT, lemma TEXT,
                    transliteration TEXT, pronunciation TEXT,
                    senses_json TEXT, metadata_json TEXT
                )
                """)
            try db.execute(
                sql: "INSERT INTO dictionary_entries (id, module_id, key, lemma) VALUES (?, ?, ?, ?)",
                arguments: ["\(moduleId):G2", moduleId, "G2", "replacement entry"]
            )
        }
        let repairedArchive = try (Data(contentsOf: sourceURL) as NSData)
            .compressed(using: .zlib) as Data
        try await ModuleSyncManager.shared.takeIn(.dictionary, from: ModuleJSONStorage(
                moduleID: moduleId, moduleType: .dictionary,
                hash: "repaired-revision", data: repairedArchive,
                fileName: "\(moduleId).lamp"
            )
        )
        let replaced = try database.read { db in
            try DictionaryEntry.filter(Column("module_id") == moduleId).fetchAll(db)
        }
        XCTAssertEqual(replaced.map(\.lemma), ["replacement entry"])
        XCTAssertEqual(try database.registry.getModule(id: moduleId)?.fileHash, "repaired-revision")
    }

    func testFailedSQLiteMetadataSaveRollsBackCopiedRows() async throws {
        let moduleId = "sqlite-metadata-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        try database.saveModule(Module(
            id: moduleId, type: .dictionary, name: "Installed dictionary",
            filePath: "\(moduleId).lamp", fileHash: "installed-revision",
            isEditable: false
        ))
        defer {
            try? database.writeWithoutTransaction { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS temp.reject_archive_metadata")
            }
            try? database.deleteAllEntriesForModule(moduleId: moduleId)
            try? database.deleteModule(id: moduleId)
        }
        try database.write { db in
            try DictionaryEntry(
                moduleId: moduleId, key: "G1", lemma: "installed entry"
            ).insert(db)
        }
        let sourceURL = temporaryDirectory.appendingPathComponent("metadata-source.sqlite")
        do {
            let source = try DatabaseQueue(path: sourceURL.path)
            try await source.write { db in
                try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
                try db.execute(
                    sql: "INSERT INTO module_format VALUES (?, 'dictionary')",
                    arguments: [moduleId]
                )
                try db.execute(sql: """
                    CREATE TABLE dictionary_entries (
                        id TEXT, module_id TEXT, key TEXT, lemma TEXT,
                        transliteration TEXT, pronunciation TEXT,
                        senses_json TEXT, metadata_json TEXT
                    )
                    """)
                try db.execute(
                    sql: "INSERT INTO dictionary_entries (id, module_id, key, lemma) VALUES (?, ?, 'G2', 'replacement entry')",
                    arguments: ["\(moduleId):G2", moduleId]
                )
            }
        }
        let body = try (Data(contentsOf: sourceURL) as NSData)
            .compressed(using: .zlib) as Data
        let storage = ModuleJSONStorage(
            moduleID: moduleId, moduleType: .dictionary,
            hash: "replacement-revision", data: body,
            fileName: "\(moduleId).lamp"
        )
        try database.writeWithoutTransaction { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER reject_archive_metadata
                BEFORE UPDATE ON modules
                WHEN NEW.id = '\(moduleId)'
                BEGIN SELECT RAISE(ABORT, 'metadata rejected'); END
                """)
        }

        do {
            try await ModuleSyncManager.shared.takeIn(.dictionary, from: storage)
            XCTFail("A failed metadata save must roll back the copied dictionary rows")
        } catch {
            let entries = try database.read { db in
                try DictionaryEntry.filter(Column("module_id") == moduleId).fetchAll(db)
            }
            XCTAssertEqual(entries.map(\.lemma), ["installed entry"])
            XCTAssertEqual(try database.registry.getModule(id: moduleId)?.fileHash, "installed-revision")
        }

        try database.writeWithoutTransaction { db in
            try db.execute(sql: "DROP TRIGGER temp.reject_archive_metadata")
        }
        try await ModuleSyncManager.shared.takeIn(.dictionary, from: storage)
        let replacement = try database.read { db in
            try DictionaryEntry.filter(Column("module_id") == moduleId).fetchAll(db)
        }
        XCTAssertEqual(replacement.map(\.lemma), ["replacement entry"])
        XCTAssertEqual(try database.registry.getModule(id: moduleId)?.fileHash, "replacement-revision")
    }

    func testFailedCommentarySQLiteCopyRestoresModuleAndBook() async throws {
        let moduleId = "commentary-rollback-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        try database.saveModule(Module(
            id: moduleId, type: .commentary, name: "Installed commentary",
            filePath: "\(moduleId).lamp", fileHash: "installed-revision",
            isEditable: false
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleId)
            try? database.deleteModule(id: moduleId)
        }
        try database.write { db in
            try CommentaryBook(
                moduleId: moduleId, bookNumber: 40, title: "Installed book"
            ).insert(db)
        }
        let sourceURL = temporaryDirectory.appendingPathComponent("broken-commentary.db")
        let source = try DatabaseQueue(path: sourceURL.path)
        try await source.write { db in
            try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
            try db.execute(
                sql: "INSERT INTO module_format VALUES (?, ?)",
                arguments: [moduleId, "commentary"]
            )
        }
        let archive = try (Data(contentsOf: sourceURL) as NSData).compressed(using: .zlib) as Data
        let storage = ModuleJSONStorage(
            moduleID: moduleId, moduleType: .commentary,
            hash: "broken-revision", data: archive,
            fileName: "\(moduleId).lamp"
        )

        do {
            try await ModuleSyncManager.shared.takeIn(.commentary, from: storage)
            XCTFail("Missing commentary tables must stop the import")
        } catch {
            // Verify rollback below.
        }
        XCTAssertEqual(try database.registry.getModule(id: moduleId)?.fileHash, "installed-revision")
        let books = try database.read { db in
            try CommentaryBook.filter(Column("module_id") == moduleId).fetchAll(db)
        }
        XCTAssertEqual(books.map(\.title), ["Installed book"])
    }

    func testSQLiteHeaderCannotImportAnotherModulesRows() async throws {
        let selectedID = "sqlite-owner-\(UUID().uuidString)"
        let foreignID = "sqlite-foreign-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        for id in [selectedID, foreignID] {
            try database.saveModule(Module(
                id: id, type: .dictionary, name: id,
                filePath: "\(id).lamp", fileHash: "installed-revision",
                isEditable: false
            ))
        }
        defer {
            for id in [selectedID, foreignID] {
                try? database.deleteAllEntriesForModule(moduleId: id)
                try? database.deleteModule(id: id)
            }
        }
        try database.write { db in
            try DictionaryEntry(
                moduleId: selectedID, key: "G1", lemma: "selected installed"
            ).insert(db)
            try DictionaryEntry(
                moduleId: foreignID, key: "G2", lemma: "foreign installed"
            ).insert(db)
        }

        let sourceURL = temporaryDirectory.appendingPathComponent("mixed-ownership.db")
        let source = try DatabaseQueue(path: sourceURL.path)
        try await source.write { db in
            try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
            try db.execute(
                sql: "INSERT INTO module_format VALUES (?, 'dictionary')",
                arguments: [selectedID]
            )
            try db.execute(sql: """
                CREATE TABLE dictionary_entries (
                    id TEXT, module_id TEXT, key TEXT, lemma TEXT,
                    transliteration TEXT, pronunciation TEXT,
                    senses_json TEXT, metadata_json TEXT
                )
                """)
            try db.execute(
                sql: "INSERT INTO dictionary_entries (id, module_id, key, lemma) VALUES (?, ?, 'G3', 'foreign incoming')",
                arguments: ["\(foreignID):G3", foreignID]
            )
        }
        let archive = try (Data(contentsOf: sourceURL) as NSData).compressed(using: .zlib) as Data
        do {
            try await ModuleSyncManager.shared.takeIn(.dictionary, from: ModuleJSONStorage(
                    moduleID: selectedID, moduleType: .dictionary,
                    hash: "incoming-revision", data: archive,
                    fileName: "\(selectedID).lamp"
                )
            )
            XCTFail("Mixed module ownership must stop the import")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("another module"))
        }

        for (id, expectedLemma) in [(selectedID, "selected installed"),
                                    (foreignID, "foreign installed")] {
            let entries = try database.read { db in
                try DictionaryEntry.filter(Column("module_id") == id).fetchAll(db)
            }
            XCTAssertEqual(entries.map(\.lemma), [expectedLemma])
            XCTAssertEqual(try database.registry.getModule(id: id)?.fileHash, "installed-revision")
        }

        // The owner now matches, but the source reuses a primary key owned by
        // the installed foreign module. The bulk copy must fail atomically.
        try await source.write { db in
            try db.execute(
                sql: "UPDATE dictionary_entries SET id = ?, module_id = ?",
                arguments: ["\(foreignID):G2", selectedID]
            )
        }
        let collidingArchive = try (Data(contentsOf: sourceURL) as NSData)
            .compressed(using: .zlib) as Data
        do {
            try await ModuleSyncManager.shared.takeIn(.dictionary, from: ModuleJSONStorage(
                    moduleID: selectedID, moduleType: .dictionary,
                    hash: "colliding-revision", data: collidingArchive,
                    fileName: "\(selectedID).lamp"
                )
            )
            XCTFail("A foreign primary-key collision must stop the import")
        } catch {
            // Verify both installed modules below.
        }
        for (id, expectedLemma) in [(selectedID, "selected installed"),
                                    (foreignID, "foreign installed")] {
            let entries = try database.read { db in
                try DictionaryEntry.filter(Column("module_id") == id).fetchAll(db)
            }
            XCTAssertEqual(entries.map(\.lemma), [expectedLemma])
            XCTAssertEqual(try database.registry.getModule(id: id)?.fileHash, "installed-revision")
        }
    }

    func testFailedSQLiteNoteMergePreservesRowsAndRevision() async throws {
        let selectedID = "note-rollback-\(UUID().uuidString)"
        let foreignID = "note-foreign-\(UUID().uuidString)"
        let foreignEntryID = "foreign-note-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        for id in [selectedID, foreignID] {
            try database.saveModule(Module(
                id: id, type: .notes, name: id,
                filePath: "\(id).lamp", fileHash: "installed-revision",
                isEditable: true
            ))
        }
        defer {
            for id in [selectedID, foreignID] {
                try? database.deleteAllEntriesForModule(moduleId: id)
                try? database.deleteModule(id: id)
            }
        }
        try database.saveImportedNoteEntry(NoteEntry(
            id: "\(selectedID)-old", moduleId: selectedID,
            verseId: 1_001_001, content: "selected installed", lastModified: 41
        ))
        try database.saveImportedNoteEntry(NoteEntry(
            id: foreignEntryID, moduleId: foreignID,
            verseId: 1_001_002, content: "foreign installed", lastModified: 42
        ))

        let sourceURL = temporaryDirectory.appendingPathComponent("colliding-note.db")
        let source = try DatabaseQueue(path: sourceURL.path)
        try await source.write { db in
            try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
            try db.execute(
                sql: "INSERT INTO module_format VALUES (?, 'notes')", arguments: [selectedID]
            )
            try db.execute(sql: """
                CREATE TABLE module_meta (
                    id TEXT PRIMARY KEY, name TEXT, description TEXT,
                    author TEXT, version TEXT, is_editable INTEGER
                )
                """)
            try db.execute(
                sql: "INSERT INTO module_meta (id, name, is_editable) VALUES (?, 'Incoming notes', 1)",
                arguments: [selectedID]
            )
            try db.execute(sql: """
                CREATE TABLE note_entries (
                    id TEXT PRIMARY KEY, module_id TEXT, verse_id INTEGER,
                    book INTEGER, chapter INTEGER, verse INTEGER, title TEXT,
                    content TEXT, verse_refs_json TEXT, last_modified INTEGER,
                    footnotes_json TEXT, search_text TEXT, record_change_tag TEXT
                )
                """)
            try db.execute(sql: """
                INSERT INTO note_entries
                (id, module_id, verse_id, book, chapter, verse, content, last_modified)
                VALUES (?, ?, 1001003, 1, 1, 3, 'incoming note', 43)
                """, arguments: [foreignEntryID, selectedID])
        }
        let archive = try (Data(contentsOf: sourceURL) as NSData).compressed(using: .zlib) as Data
        do {
            try await ModuleSyncManager.shared.takeIn(.notes, from: ModuleJSONStorage(
                    moduleID: selectedID, moduleType: .notes,
                    hash: "incoming-revision", data: archive,
                    fileName: "\(selectedID).lamp"
                )
            )
            XCTFail("A foreign note key collision must stop the import")
        } catch {
            // Check that metadata, rows, and publication marker stayed intact.
        }
        for (id, expected) in [(selectedID, "selected installed"),
                               (foreignID, "foreign installed")] {
            let entries = try database.read { db in
                try NoteEntry.filter(Column("module_id") == id).fetchAll(db)
            }
            XCTAssertEqual(entries.map(\.content), [expected])
            XCTAssertEqual(try database.registry.getModule(id: id)?.fileHash, "installed-revision")
        }
        XCTAssertFalse(try database.pendingModulePublications(type: .notes).contains(selectedID))
    }
}

private actor SettingsWriteState {
    private var data: Data?

    func save(_ value: Data) { data = value }
    func uploadedData() -> Data? { data }
}

private actor SettingsTokenSequence {
    private var reads = 0

    func next() -> String {
        reads += 1
        return reads == 1 ? "before" : "after"
    }
}

private actor SettingsArchiveState {
    private var files: [String: LampSyncRemoteFile] = [:]
    private var nextRevision = 0
    private var failLegacyWrite = false
    private var written: [String] = []

    func file(_ path: String) -> LampSyncRemoteFile? { files[path] }
    func writeCount() -> Int { nextRevision }
    /// The paths written, in order. Seeds and `replaceLegacy` stand for
    /// another client and are left out.
    func writtenPaths() -> [String] { written }

    func seed(path: String, file: LampSyncRemoteFile) { files[path] = file }

    func failNextLegacyWrite() { failLegacyWrite = true }

    func write(
        _ data: Data,
        to path: String,
        condition: LampSyncWriteCondition
    ) throws -> String? {
        if path == LampSyncLayout.userSettingsPath && failLegacyWrite {
            failLegacyWrite = false
            throw LampWebDAVStorage.StorageError.preconditionFailed
        }
        let current = files[path]
        switch condition {
        case .ifAbsent where current != nil:
            throw LampWebDAVStorage.StorageError.preconditionFailed
        case .ifRevision(let expected) where current?.revision != expected:
            throw LampWebDAVStorage.StorageError.preconditionFailed
        default:
            break
        }
        nextRevision += 1
        written.append(path)
        files[path] = LampSyncRemoteFile(
            data: data,
            revision: "\"settings-\(nextRevision)\""
        )
        return nil // Exercise the shared GET confirmation path.
    }

    func replaceLegacy(_ data: Data) {
        nextRevision += 1
        files[LampSyncLayout.userSettingsPath] = LampSyncRemoteFile(
            data: data,
            revision: "\"settings-\(nextRevision)\""
        )
    }
}

private struct SettingsArchiveStorage: ModuleStorage, LampSyncRemoteStore {
    let state: SettingsArchiveState
    var failListingType: ModuleType? = nil

    func isAvailable() async -> Bool { true }
    func getChangeToken(path: String) async -> String? {
        await state.file(path)?.revision
    }
    func readFile(path: String) async throws -> Data {
        guard let file = await state.file(path) else {
            throw ModuleStorageError.fileNotFound(path)
        }
        return file.data
    }
    func writeFile(path: String, data: Data) async throws {
        fatalError("WebDAV settings should use a conditional remote write")
    }
    func list(directory: String) async throws -> [LampSyncRemoteEntry]? { [] }
    func read(path: String) async throws -> LampSyncRemoteFile? { await state.file(path) }
    func revision(path: String) async throws -> String? {
        await state.file(path)?.revision
    }
    func write(
        _ data: Data,
        to path: String,
        condition: LampSyncWriteCondition
    ) async throws -> String? {
        try await state.write(data, to: path, condition: condition)
    }
    func listModuleFiles(type: ModuleType) async throws -> [ModuleFileInfo] {
        if type == failListingType { throw ModuleStorageError.notAvailable }
        return []
    }
    func readModuleFile(type: ModuleType, fileName: String) async throws -> Data {
        fatalError("Unexpected module read")
    }
    func readModuleSnapshot(type: ModuleType, fileName: String) async throws -> LampSyncRemoteFile {
        fatalError("Unexpected module read")
    }
    func writeModuleFile(type: ModuleType, fileName: String, data: Data) async throws {
        fatalError("Unexpected module write")
    }
    func deleteModuleFile(type: ModuleType, fileName: String) async throws {
        fatalError("Unexpected module delete")
    }
    func getFileHash(type: ModuleType, fileName: String) async throws -> String? { nil }
    func getModificationDate(type: ModuleType, fileName: String) async throws -> Date? { nil }
    func ensureDirectoryExists(type: ModuleType) async throws {}
    func directoryURL(for type: ModuleType) -> URL? { nil }
    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus {
        .notAvailable
    }
}

private actor ArchiveReadState {
    private var reads = 0

    func recordRead() { reads += 1 }
    func count() -> Int { reads }
}

private actor MergePublicationState {
    let jsonData: Data
    private var lampData: Data?
    private var writes = 0

    init(jsonData: Data) { self.jsonData = jsonData }

    func listedFiles(moduleID: String) -> [ModuleFileInfo] {
        var files = [ModuleFileInfo(
            id: moduleID, type: .notes, filePath: "\(moduleID).json",
            fileHash: "remote-json", modificationDate: nil
        )]
        if lampData != nil {
            files.append(ModuleFileInfo(
                id: moduleID, type: .notes, filePath: "\(moduleID).lamp",
                fileHash: "published-lamp", modificationDate: nil
            ))
        }
        return files
    }

    func hash(fileName: String) -> String? {
        if fileName.hasSuffix(".json") { return "remote-json" }
        return lampData == nil ? nil : "published-lamp"
    }

    func publish(_ data: Data) {
        lampData = data
        writes += 1
    }
    func writeCount() -> Int { writes }
}

private actor RetryPublicationState {
    private var hash = "base"
    private var attempts = 0

    func currentHash() -> String { hash }
    func attemptCount() -> Int { attempts }

    func publish(_ data: Data) throws {
        attempts += 1
        if attempts == 1 { throw ModuleStorageError.notAvailable }
        hash = "published"
    }
}

private actor SelectedStorageState {
    private var reads: [String] = []
    private var types: [ModuleType] = []
    func recordRead(_ path: String) { reads.append(path) }
    func recordList(_ type: ModuleType) { types.append(type) }
    func settingsReads() -> [String] { reads }
    func listedTypes() -> [ModuleType] { types }
}

private actor CapturedModuleBody {
    private var stored: Data?
    private var mediaFiles: [String: Data] = [:]
    func save(_ data: Data) { stored = data }
    func body() -> Data? { stored }
    func saveMedia(_ data: Data, at path: String) { mediaFiles[path] = data }
    func media(at path: String) -> Data? { mediaFiles[path] }
}

private struct ModuleJSONStorage: ListedModuleStorage {
    let moduleID: String
    let moduleType: ModuleType
    let hash: String?
    let data: Data
    var snapshotHash: String? = nil
    var fileName: String? = nil
    var mediaReadFailure = false

    func isAvailable() async -> Bool { true }
    func listModuleFiles(type: ModuleType) async throws -> [ModuleFileInfo] {
        guard type == moduleType else { return [] }
        return [ModuleFileInfo(
            id: moduleID,
            type: moduleType,
            filePath: fileName ?? "\(moduleID).json",
            fileHash: hash,
            modificationDate: nil
        )]
    }
    func readModuleFile(type: ModuleType, fileName: String) async throws -> Data { data }
    func readModuleSnapshot(type: ModuleType, fileName: String) async throws -> LampSyncRemoteFile {
        LampSyncRemoteFile(data: data, revision: snapshotHash ?? hash)
    }
    func writeModuleFile(type: ModuleType, fileName: String, data: Data) async throws {
        XCTFail("Import must not publish an unresolved conflict")
    }
    func deleteModuleFile(type: ModuleType, fileName: String) async throws {
        XCTFail("Import must not delete a remote module")
    }
    func getFileHash(type: ModuleType, fileName: String) async throws -> String? { hash }
    func getModificationDate(type: ModuleType, fileName: String) async throws -> Date? { nil }
    func ensureDirectoryExists(type: ModuleType) async throws {}
    func directoryURL(for type: ModuleType) -> URL? { nil }
    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus { .notAvailable }
    func readFile(path: String) async throws -> Data {
        if mediaReadFailure { throw ModuleStorageError.fileNotFound(path) }
        return data
    }
    func writeFile(path: String, data: Data) async throws {
        XCTFail("Import must not publish a remote file")
    }
}

// MARK: - Toolbar collapse

/// A scroll view the reader is moving by hand. A real one only reports
/// dragging during a touch, and the tracker deliberately ignores everything
/// else as programmatic scrolling.
private final class HandScrolledView: UIScrollView {
    var isUnderHand = true
    override var isDragging: Bool { isUnderHand }
    override var isTracking: Bool { isUnderHand }
}

final class ToolbarCollapseTrackerTests: XCTestCase {
    private var scrollView: HandScrolledView!
    private var tracker: ToolbarCollapseTracker!

    override func setUp() {
        super.setUp()
        scrollView = HandScrolledView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scrollView.contentSize = CGSize(width: 400, height: 5_000)
        tracker = ToolbarCollapseTracker()
        // Arrive part way down a chapter the way a jump does — programmatically
        // — so the tests start with the toolbars showing and no travel counted.
        scrollView.isUnderHand = false
        scroll(to: 500)
        scrollView.isUnderHand = true
    }

    @discardableResult
    private func scroll(to offset: CGFloat) -> Bool? {
        scrollView.contentOffset = CGPoint(x: 0, y: offset)
        return tracker.update(scrollView: scrollView)
    }

    func testScrollingDownCollapses() {
        XCTAssertNil(scroll(to: 600))
        XCTAssertEqual(scroll(to: 700), true)
    }

    func testScrollingWellBackUpRevealsTheToolbars() {
        scroll(to: 700)
        XCTAssertNil(scroll(to: 650), "a small correction keeps them hidden")
        XCTAssertEqual(scroll(to: 580), false, "a few lines up brings them back")
        XCTAssertNil(scroll(to: 300), "already showing")
    }

    func testANudgeDownWhileHiddenKeepsTheDistanceScrolledUp() {
        scroll(to: 700)
        XCTAssertNil(scroll(to: 640))  // 60 up
        XCTAssertNil(scroll(to: 660))  // 20 back down, net 40
        XCTAssertEqual(scroll(to: 590), false)  // 70 more up, net 110
    }

    func testReachingTheTopRevealsTheToolbars() {
        scroll(to: 700)
        XCTAssertEqual(scroll(to: 0), false)
    }

    func testProgrammaticScrollingUpNeverReveals() {
        scroll(to: 700)
        scrollView.isUnderHand = false
        XCTAssertNil(scroll(to: 100))
    }

    func testARevealFromOutsideIsAdopted() {
        scroll(to: 700)
        // A tap on the collapsed header reports back through sync.
        tracker.sync(false)
        XCTAssertNil(scroll(to: 600), "scrolling up after a reveal must not report anything")
        XCTAssertNil(scroll(to: 700))
        XCTAssertEqual(scroll(to: 800), true, "scrolling down collapses again")
    }

    func testANudgeBackWhileReadingKeepsTheDistanceScrolled() {
        XCTAssertNil(scroll(to: 600))  // 100 down
        XCTAssertNil(scroll(to: 580))  // 20 back up, net 80
        XCTAssertEqual(scroll(to: 650), true)  // 70 more, net 150
    }

    func testProgrammaticScrollingNeverCollapses() {
        scrollView.isUnderHand = false
        XCTAssertNil(scroll(to: 3_000))
    }

    func testContentThatFitsNeverCollapses() {
        scrollView.contentSize = CGSize(width: 400, height: 900)
        XCTAssertNil(scroll(to: 50))
        XCTAssertNil(scroll(to: 100))
    }
}

/// Linked scrolling reads the current verse from just under the reader's header,
/// and brings a verse there when the panel leads. Verse positions count from
/// the top of the reader's text, which sits below the previous-chapter button,
/// while the header covers the top of the scroll view; missing either made the
/// panel move on to a verse still well down the screen.
final class ReaderReadingLineTests: XCTestCase {
    private let coordinator = ScrollSyncCoordinator.shared
    private var scrollView: UIScrollView!
    private var textView: UIView!

    private let headerHeight: CGFloat = 116
    private let textTop: CGFloat = 71
    // Genesis 1:1–5, a line apart.
    private let positions: [Int: CGFloat] = [
        1001001: 0, 1001002: 40, 1001003: 80, 1001004: 120, 1001005: 160,
    ]

    override func setUp() {
        super.setUp()
        scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentInset.top = headerHeight
        scrollView.contentSize = CGSize(width: 400, height: 3_000)
        textView = UIView(frame: CGRect(x: 0, y: textTop, width: 400, height: 2_000))
        scrollView.addSubview(textView)
        coordinator.readerScrollView = scrollView
        coordinator.readerTextView = textView
        coordinator.updateReaderVersePositions(positions)
    }

    override func tearDown() {
        coordinator.readerScrollView = nil
        coordinator.readerTextView = nil
        coordinator.updateReaderVersePositions([:])
        super.tearDown()
    }

    /// How far below the top of the scroll view a verse is drawn.
    private func onScreenY(of verseId: Int) -> CGFloat {
        textTop + positions[verseId]! - scrollView.contentOffset.y
    }

    func testAVerseBroughtToTheTopSitsJustUnderTheHeader() {
        XCTAssertTrue(coordinator.scrollReaderToVerseId(1001003))
        XCTAssertEqual(onScreenY(of: 1001003), headerHeight, accuracy: 0.5)
    }

    func testTheVerseBroughtToTheTopIsTheVerseReadBack() {
        for verseId in positions.keys.sorted() {
            coordinator.scrollReaderToVerseId(verseId)
            XCTAssertEqual(coordinator.readerVerseAtReadingLine(in: scrollView), verseId)
        }
    }

    func testTheNextVerseIsReadOnlyOnceItReachesTheTop() {
        let inset = ScrollSyncCoordinator.readingLineInset
        coordinator.scrollReaderToVerseId(1001002)

        // Verse 3 coming up, but still short of the top.
        scrollView.contentOffset.y += 40 - inset - 4
        XCTAssertEqual(onScreenY(of: 1001003), headerHeight + inset + 4, accuracy: 0.5)
        XCTAssertEqual(coordinator.readerVerseAtReadingLine(in: scrollView), 1001002)

        // Now it has arrived.
        scrollView.contentOffset.y += 8
        XCTAssertEqual(coordinator.readerVerseAtReadingLine(in: scrollView), 1001003)
    }

    /// At the top of a chapter the reading line is among the titles above the
    /// first verse. Reading nothing there left a scroll that ended in them to
    /// commit its placeholder, and the reader showed chapter 0.
    func testTheTopOfAChapterReadsAsItsFirstVerse() {
        scrollView.contentOffset.y = -headerHeight
        XCTAssertGreaterThan(onScreenY(of: 1001001), headerHeight + ScrollSyncCoordinator.readingLineInset)
        XCTAssertEqual(coordinator.readerVerseAtReadingLine(in: scrollView), 1001001)
    }
}

// MARK: - Comparing editable entries

/// Notes and devotionals cross between this device and the Mac, which stores
/// the same values in a different spelling. Only a difference in what an entry
/// says may make two copies a conflict.
final class EditableEntryComparisonTests: XCTestCase {
    private func note(footnotesJson: String?, verseRefsJson: String?) -> NoteEntry {
        var entry = NoteEntry(
            id: "personal-notes:1001000", moduleId: "notes", verseId: 1001000,
            title: "General Notes", content: "General note test with asdfkey[^1]",
            lastModified: 1768701506
        )
        entry.footnotesJson = footnotesJson
        entry.verseRefsJson = verseRefsJson
        return entry
    }

    /// As the device's log found them: identical notes, identical timestamps,
    /// keys in a different order and an empty list written out on one side.
    func testTheMacsSpellingOfANoteIsTheSameNote() {
        let phone = note(footnotesJson: #"[{"id":"1","content":"Jer 4:30"}]"#, verseRefsJson: nil)
        let mac = note(footnotesJson: #"[{"content":"Jer 4:30","id":"1"}]"#, verseRefsJson: "[]")
        XCTAssertTrue(ModuleSyncManager.sameNoteContent(phone, mac))
    }

    func testADifferentFootnoteIsStillADifference() {
        let phone = note(footnotesJson: #"[{"id":"1","content":"Jer 4:30"}]"#, verseRefsJson: nil)
        let mac = note(footnotesJson: #"[{"content":"Jer 4:31","id":"1"}]"#, verseRefsJson: "[]")
        XCTAssertFalse(ModuleSyncManager.sameNoteContent(phone, mac))
    }

    /// A copy that only spells the same note differently changes nothing: no
    /// conflict, and nothing left to publish. Counted as a local change, each
    /// device would re-upload its own spelling on every pass, and the other
    /// would fetch it back.
    func testAMatchingCopyLeavesNothingToPublish() {
        let phone = note(footnotesJson: #"[{"id":"1","content":"Jer 4:30"}]"#, verseRefsJson: nil)
        let mac = note(footnotesJson: #"[{"content":"Jer 4:30","id":"1"}]"#, verseRefsJson: "[]")
        let merged = LampSyncMerge.records(
            local: [phone], incoming: [mac],
            key: { $0.verseId }, modified: { $0.lastModified },
            sameContent: ModuleSyncManager.sameNoteContent
        )
        XCTAssertTrue(merged.conflicts.isEmpty)
        XCTAssertEqual(merged.localCount, 0, "a matching copy must not make the module pending")
        XCTAssertEqual(merged.incomingCount, 0)
    }

    private func writing(mediaJson: String?, footnotesJson: String?, body: String) throws -> DevotionalEntry {
        var row: [String: Any] = [
            "id": "beta-writing", "module_id": WritingCollection.id, "title": "Beta Writing",
            "content_json": body, "created": 1756000000, "last_modified": 1756000000
        ]
        if let mediaJson { row["media_json"] = mediaJson }
        if let footnotesJson { row["footnotes_json"] = footnotesJson }
        return try JSONDecoder().decode(
            DevotionalEntry.self, from: JSONSerialization.data(withJSONObject: row)
        )
    }

    /// Writings merge separately from notes, so the same must hold for them:
    /// the Mac's spelling of an unchanged writing is no conflict and no change.
    func testTheMacsSpellingOfAWritingIsTheSameWriting() throws {
        let phone = try writing(mediaJson: nil, footnotesJson: nil, body: "In the beginning")
        let mac = try writing(mediaJson: "[]", footnotesJson: "[]", body: "In the beginning")
        let merged = LampSyncMerge.records(
            local: [phone], incoming: [mac],
            key: { $0.id }, modified: { $0.lastModified },
            sameContent: ModuleSyncManager.sameDevotionalContent
        )
        XCTAssertTrue(merged.conflicts.isEmpty)
        XCTAssertEqual(merged.localCount, 0, "a matching copy must not make the module pending")
        XCTAssertEqual(merged.incomingCount, 0)
    }

    /// A plain-text body isn't JSON; a change in what it says is still a change.
    func testADifferentWritingBodyIsStillADifference() throws {
        let phone = try writing(mediaJson: nil, footnotesJson: nil, body: "In the beginning")
        let mac = try writing(mediaJson: "[]", footnotesJson: "[]", body: "In the end")
        XCTAssertFalse(ModuleSyncManager.sameDevotionalContent(phone, mac))
    }
}

final class TemporaryFileSweeperTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sweeper-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func make(_ name: String, folder: Bool = false, modified: Date) throws -> URL {
        let url = directory.appendingPathComponent(name)
        if folder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 4096).write(to: url.appendingPathComponent("staging.sqlite"))
        } else {
            try Data(repeating: 1, count: 4096).write(to: url)
        }
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private func remaining() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    func testRemovesWhatAKilledRunLeftAndKeepsEverythingElse() throws {
        let launch = Date()
        let earlier = launch.addingTimeInterval(-3600)
        let id = UUID().uuidString
        let leftovers = [
            "\(id).db", "\(id).db-wal", "\(id).db-shm", "\(id).db-journal",
            "lamp-archive-install-\(UUID().uuidString)",
            // A picked module's copy and its unpacked database, left by an
            // import the app was killed during (ModuleDocument).
            "lamp-module-import-\(UUID().uuidString)",
            "lamp-settings-\(UUID().uuidString)",
            UUID().uuidString,
            "NSIRD_Lamp Bible_Mn4EJg",
        ]
        for name in leftovers {
            try make(name, folder: name.hasPrefix("lamp-") || name.hasPrefix("NSIRD") || UUID(uuidString: name) != nil, modified: earlier)
        }
        let kept = [
            "WebKit", "com.apple.WebKit.Networking",
            "\(UUID().uuidString).m4a",  // an audio file a sheet is still holding
            "notes.db", "lamp-archive-install-unfinished",
        ]
        for name in kept {
            try make(name, folder: !name.contains("."), modified: earlier)
        }
        // Made by a pass that started after launch: not this sweep's to take.
        let current = "\(UUID().uuidString).db"
        try make(current, modified: launch.addingTimeInterval(1))

        // Everything here was put in the directory just now, so it is aged
        // by what each was dated, as if left by an earlier run.
        let result = TemporaryFileSweeper.removeLeftovers(in: directory, olderThan: launch) {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }

        XCTAssertEqual(try remaining(), Set(kept + [current]))
        XCTAssertEqual(result.removed, leftovers.count)
        XCTAssertGreaterThanOrEqual(result.bytes, Int64(leftovers.count * 4096))
    }

    /// As core's iCloud read and an upload's clone make them: a copy keeps
    /// its source's old modification date, but was made after launch.
    func testACopyMadeSinceLaunchIsKeptThoughItsDateIsOld() throws {
        let source = try make("source.bin", modified: Date(timeIntervalSince1970: 1_000_000))
        // A little before now, as file dates may be kept to the second.
        let launch = Date().addingTimeInterval(-2)
        let copy = directory.appendingPathComponent("lamp-sync-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: copy)
        XCTAssertLessThan(
            try XCTUnwrap(copy.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate),
            launch, "the copy keeps its source's date"
        )

        let result = TemporaryFileSweeper.removeLeftovers(in: directory, olderThan: launch)

        XCTAssertEqual(result.removed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
    }

    func testAnEmptyOrMissingDirectoryRemovesNothing() throws {
        XCTAssertEqual(TemporaryFileSweeper.removeLeftovers(in: directory, olderThan: Date()), .init())
        let missing = directory.appendingPathComponent("absent", isDirectory: true)
        XCTAssertEqual(TemporaryFileSweeper.removeLeftovers(in: missing, olderThan: Date()), .init())
    }
}

final class SearchIndexRepairTests: XCTestCase {
    private var url: URL!
    private var queue: DatabaseQueue!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-index-\(UUID().uuidString).sqlite")
        queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = WAL") }
    }

    override func tearDownWithError() throws {
        try queue.close()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    /// The tables and triggers as migrations v2 and v9 made them, the
    /// dictionary's in the columns v31 gave it, with v9's kind of trigger.
    private func makeLegacySchema(dictionary: Bool = true) throws {
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translation_verses (id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL);
                CREATE VIRTUAL TABLE translation_verses_fts USING fts5(
                    text, content='translation_verses', content_rowid='id',
                    tokenize='unicode61 remove_diacritics 2');
                CREATE TRIGGER translation_verses_fts_insert AFTER INSERT ON translation_verses BEGIN
                    INSERT INTO translation_verses_fts(rowid, text) VALUES (new.id, new.text);
                END;
                CREATE TRIGGER translation_verses_fts_update AFTER UPDATE ON translation_verses BEGIN
                    UPDATE translation_verses_fts SET text = new.text WHERE rowid = new.id;
                END;
                CREATE TRIGGER translation_verses_fts_delete AFTER DELETE ON translation_verses BEGIN
                    DELETE FROM translation_verses_fts WHERE rowid = old.id;
                END;
                """)
            guard dictionary else { return }
            try db.execute(sql: """
                CREATE TABLE dictionary_entries (
                    id TEXT PRIMARY KEY, lemma TEXT NOT NULL, senses_json TEXT, search_text TEXT);
                CREATE VIRTUAL TABLE dictionary_fts USING fts5(
                    lemma, search_text, content='dictionary_entries', content_rowid='rowid');
                CREATE TRIGGER dictionary_fts_insert AFTER INSERT ON dictionary_entries BEGIN
                    INSERT INTO dictionary_fts(rowid, lemma, search_text)
                    VALUES (new.rowid, new.lemma, new.search_text);
                END;
                CREATE TRIGGER dictionary_fts_update AFTER UPDATE ON dictionary_entries BEGIN
                    UPDATE dictionary_fts SET lemma = new.lemma, search_text = new.search_text
                    WHERE rowid = new.rowid;
                END;
                CREATE TRIGGER dictionary_fts_delete AFTER DELETE ON dictionary_entries BEGIN
                    DELETE FROM dictionary_fts WHERE rowid = old.rowid;
                END;
                """)
        }
    }

    /// What sync did to a phone: reinstall the same translation over and over.
    private func reinstallTranslation(times: Int, verses: Int = 120) throws {
        for round in 0..<times {
            try queue.write { db in
                try db.execute(sql: "DELETE FROM translation_verses")
                for verse in 0..<verses {
                    let word = round == times - 1 ? "light" : "darkness"
                    try db.execute(
                        sql: "INSERT INTO translation_verses (text) VALUES (?)",
                        arguments: ["verse \(verse) of round \(round) speaks of \(word)"]
                    )
                }
            }
        }
    }

    private func editDictionary() throws {
        try queue.write { db in
            for entry in 0..<40 {
                try db.execute(
                    sql: "INSERT INTO dictionary_entries (id, lemma, search_text) VALUES (?, ?, ?)",
                    arguments: ["e\(entry)", "lemma\(entry)", "first sense"]
                )
            }
            try db.execute(sql: "UPDATE dictionary_entries SET search_text = 'second sense'")
            try db.execute(sql: "DELETE FROM dictionary_entries WHERE CAST(substr(id, 2) AS INTEGER) % 2 = 0")
        }
    }

    private func counts(_ index: String, _ content: String) throws -> (entries: Int, rows: Int) {
        try queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM \(index)_docsize")!,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM \(content)")!)
        }
    }

    private func assertExact(_ index: String, _ content: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let (entries, rows) = try counts(index, content)
        XCTAssertEqual(entries, rows, "\(index) should index each row once", file: file, line: line)
        // With rank 1 the check compares the index with the content table.
        XCTAssertNoThrow(try queue.write { db in
            try db.execute(sql: "INSERT INTO \(index)(\(index), rank) VALUES ('integrity-check', 1)")
        }, "\(index) should agree with its content", file: file, line: line)
    }

    private func hits(_ index: String, _ query: String) throws -> Int {
        try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM \(index) WHERE \(index) MATCH ?", arguments: [query])!
        }
    }

    func testTheOldTriggersLeaveEntriesBehindAndTheRepairClearsThem() throws {
        try makeLegacySchema()
        try reinstallTranslation(times: 25)
        try editDictionary()
        XCTAssertGreaterThan(try counts("translation_verses_fts", "translation_verses").entries, 25 * 100)
        XCTAssertGreaterThan(try hits("translation_verses_fts", "darkness"), 0, "deleted verses should still match")
        XCTAssertGreaterThan(try hits("dictionary_fts", "first"), 0, "replaced senses should still match")

        try queue.write { try ExternalContentSearchIndex.installTriggers(in: $0) }
        var options = SearchIndexRepair.Options()
        options.batchRows = 37
        options.vacuumThreshold = 1
        let report = try SearchIndexRepair.repair(queue, options: options)

        XCTAssertEqual(report.swapped, ["translation_verses_fts"])
        XCTAssertEqual(report.rebuilt, ["translation_verses_fts", "dictionary_fts"])
        XCTAssertTrue(report.vacuumed)
        XCTAssertLessThan(report.bytesAfter, report.bytesBefore)
        try assertExact("translation_verses_fts", "translation_verses")
        try assertExact("dictionary_fts", "dictionary_entries")
        XCTAssertEqual(try hits("translation_verses_fts", "darkness"), 0)
        XCTAssertEqual(try hits("translation_verses_fts", "light"), 120)
        XCTAssertEqual(try hits("dictionary_fts", "first"), 0)
        XCTAssertEqual(try hits("dictionary_fts", "second"), 20)
        let leftovers = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE name LIKE '%_stale%' OR name LIKE '%_rebuild%'")
        }
        XCTAssertEqual(leftovers, [])

        // And the new triggers keep it that way.
        try reinstallTranslation(times: 3)
        try queue.write { db in
            try db.execute(sql: "UPDATE translation_verses SET text = 'morning' WHERE id % 3 = 0")
            try db.execute(sql: "UPDATE dictionary_entries SET lemma = 'renamed'")
            try db.execute(sql: "DELETE FROM dictionary_entries WHERE id = 'e1'")
        }
        try assertExact("translation_verses_fts", "translation_verses")
        try assertExact("dictionary_fts", "dictionary_entries")
        XCTAssertEqual(try hits("translation_verses_fts", "morning"), 40)
        XCTAssertEqual(try hits("dictionary_fts", "renamed"), 19)
    }

    func testARepairCutShortIsFinishedByTheNextRun() throws {
        try makeLegacySchema(dictionary: false)
        try reinstallTranslation(times: 20)
        try queue.write { db in
            try ExternalContentSearchIndex.installTriggers(in: db)
            // Killed after the swap, part way through emptying the old index...
            try db.execute(sql: """
                CREATE VIRTUAL TABLE translation_verses_fts_stale USING fts5(
                    text, content='translation_verses', content_rowid='id')
                """)
            try db.execute(sql: """
                INSERT INTO translation_verses_fts_stale(rowid, text)
                SELECT id, text FROM translation_verses
                """)
            // ...or before a copy went live.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE translation_verses_fts_rebuild USING fts5(
                    text, content='translation_verses', content_rowid='id')
                """)
        }

        _ = try SearchIndexRepair.repair(queue)

        try assertExact("translation_verses_fts", "translation_verses")
        let leftovers = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE name LIKE '%_stale%' OR name LIKE '%_rebuild%'")
        }
        XCTAssertEqual(leftovers, [])
    }

    func testTheMigrationLeavesAbsentIndexesAlone() throws {
        try makeLegacySchema(dictionary: false)
        try queue.write { try ExternalContentSearchIndex.installTriggers(in: $0) }
        let triggers = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'trigger' ORDER BY name")
        }
        XCTAssertEqual(triggers.count, 3)
        XCTAssertEqual(triggers.filter { $0.contains("'delete'") }.count, 2)
        XCTAssertEqual(try queue.read { try ExternalContentSearchIndex.all[1].exists(in: $0) }, false)
    }
}

final class QuizModulesMigrationTests: XCTestCase {
    /// A quiz installed before v34 keeps its questions through the rebuild,
    /// its count with them, and the rebuilt table still takes them away with
    /// the quiz.
    func testTheRebuildKeepsEachQuizsQuestions() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v21") { db in
            try db.execute(sql: """
                CREATE TABLE quiz_modules (
                    id TEXT PRIMARY KEY, plan_id TEXT NOT NULL, name TEXT NOT NULL, description TEXT,
                    questions_per_reading INTEGER NOT NULL DEFAULT 0, age_groups_json TEXT);
                CREATE TABLE quiz_questions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    quiz_module_id TEXT NOT NULL REFERENCES quiz_modules(id) ON DELETE CASCADE,
                    question_json TEXT NOT NULL);
                INSERT INTO quiz_modules (id, plan_id, name, questions_per_reading) VALUES ('q', 'p', 'Quiz', 3);
                INSERT INTO quiz_questions (quiz_module_id, question_json) VALUES ('q', '{}'), ('q', '{}');
                """)
        }
        migrator.registerMigration("v34") { try ModuleDatabase.allowUnknownQuestionsPerReading(in: $0) }
        try migrator.migrate(queue)

        try queue.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quiz_questions"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT questions_per_reading FROM quiz_modules"), 3)
            try db.execute(sql: """
                INSERT INTO quiz_modules (id, plan_id, name, questions_per_reading) VALUES ('r', 'p', 'Unsaid', NULL)
                """)
            try db.execute(sql: "DELETE FROM quiz_modules WHERE id = 'q'")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quiz_questions"), 0)
        }
    }
}

final class TranslationTrackMigrationTests: XCTestCase {
    /// A database as v46 left it, a heading and a verse in it, takes v47's
    /// two columns: empty on the rows already there, which it keeps, and
    /// open to NULL, as a section and a verse without cross-references are.
    /// Run again over columns already there, it leaves them be.
    func testV47GivesAV46DatabaseHeadingKindsAndCrossReferences() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v46") { db in
            try db.execute(sql: """
                CREATE TABLE translation_verses (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, translation_id TEXT NOT NULL, ref INTEGER NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, verse INTEGER NOT NULL, text TEXT NOT NULL,
                    annotations_json TEXT, footnotes_json TEXT, footnote_refs_json TEXT,
                    paragraph INTEGER DEFAULT 0, poetry_json TEXT);
                CREATE TABLE translation_headings (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, translation_id TEXT NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, before_verse INTEGER NOT NULL,
                    level INTEGER NOT NULL DEFAULT 1, text TEXT NOT NULL);
                INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text)
                    VALUES ('T', 19003001, 19, 3, 1, 'O LORD, how many are my foes!');
                INSERT INTO translation_headings (translation_id, book, chapter, before_verse, text)
                    VALUES ('T', 19, 3, 1, 'A Psalm of David');
                """)
        }
        try migrator.migrate(queue)
        migrator.registerMigration("v47") { try ModuleDatabase.addHeadingKindsAndCrossReferences(in: $0) }
        try migrator.migrate(queue)

        try queue.write { db in
            for (table, column) in [("translation_headings", "kind"), ("translation_verses", "cross_references_json")] {
                let added = try db.columns(in: table).first { $0.name == column }
                XCTAssertEqual(added?.type, "TEXT", "\(table).\(column)")
                XCTAssertEqual(added?.isNotNull, false, "\(table).\(column)")
            }
            let heading = try XCTUnwrap(TranslationHeading.fetchOne(db))
            XCTAssertEqual(heading.text, "A Psalm of David")
            XCTAssertNil(heading.rawKind)
            XCTAssertEqual(heading.kind, .section)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT coalesce(cross_references_json, 'none') FROM translation_verses"), "none")

            try db.execute(sql: "UPDATE translation_headings SET kind = 'superscription'")
            XCTAssertEqual(try TranslationHeading.fetchOne(db)?.kind, .superscription)
            try db.execute(sql: #"UPDATE translation_verses SET cross_references_json = '[{"offset":0,"refs":[{"sv":19003002}]}]'"#)

            try ModuleDatabase.addHeadingKindsAndCrossReferences(in: db)
            XCTAssertEqual(try TranslationHeading.fetchOne(db)?.kind, .superscription, "a second run keeps what's there")
        }
    }

    /// This device's own database has been through v47.
    func testTheLibrarysDatabaseHasBothColumns() throws {
        try ModuleDatabase.shared.read { db in
            XCTAssertTrue(try db.columns(in: "translation_headings").contains { $0.name == "kind" })
            XCTAssertTrue(try db.columns(in: "translation_verses").contains { $0.name == "cross_references_json" })
        }
    }
}

/// How a heading's kind reads, from the library's rows and from the bundled
/// database's, which have no kind until its bundler writes one.
final class TranslationHeadingKindReadTests: XCTestCase {
    /// Each kind core knows reads as itself. None, a kind this build doesn't
    /// know, and anything not stored as text, an integer or UTF-8 in a BLOB,
    /// read as a section, as core reads them.
    func testEachKindReadsAsStoredAndAnythingElseAsASection() throws {
        let queue = try DatabaseQueue()
        // An untyped `kind`, so an integer and a BLOB stay what they are.
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translation_headings (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, translation_id TEXT NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, before_verse INTEGER NOT NULL,
                    level INTEGER NOT NULL DEFAULT 1, text TEXT NOT NULL, kind)
                """)
            let stored: [(any DatabaseValueConvertible)?] = [
                "division", "superscription", "acrostic", "speaker", "note", "section",
                nil, "refrain", 3, Data("speaker".utf8),
            ]
            for (index, kind) in stored.enumerated() {
                try db.execute(
                    sql: "INSERT INTO translation_headings (translation_id, book, chapter, before_verse, text, kind) VALUES ('T', 19, 119, ?, ?, ?)",
                    arguments: [index + 1, "Heading \(index)", kind]
                )
            }
        }
        let headings = try queue.read { try TranslationHeading.order(Column("id")).fetchAll($0) }
        XCTAssertEqual(headings.map(\.kind), [
            .division, .superscription, .acrostic, .speaker, .note, .section,
            .section, .section, .section, .section,
        ])
        XCTAssertEqual(headings.map(\.rawKind), [
            "division", "superscription", "acrostic", "speaker", "note", "section",
            nil, "refrain", nil, nil,
        ])
    }

    /// A table without the column, as the bundled database's is: its
    /// headings read, each a section, and its verses with them.
    func testHeadingsWithoutAKindColumnReadAsSections() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translation_headings (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, translation_id TEXT NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, before_verse INTEGER NOT NULL,
                    level INTEGER NOT NULL DEFAULT 1, text TEXT NOT NULL);
                INSERT INTO translation_headings (translation_id, book, chapter, before_verse, text)
                    VALUES ('T', 1, 1, 1, 'The Creation');
                """)
        }
        let headings = try queue.read { try TranslationHeading.fetchAll($0) }
        XCTAssertEqual(headings.map(\.text), ["The Creation"])
        XCTAssertEqual(headings.map(\.rawKind), [nil])
        XCTAssertEqual(headings.map(\.kind), [.section])

        // And the bundled database's own, read as the reader reads them.
        let bundled = try BundledModuleDatabase.shared.getChapter(translationId: bundledID("BSB"), book: 1, chapter: 1)
        XCTAssertFalse(bundled.headings.isEmpty, "BSB's Genesis 1 has its headings")
        XCTAssertFalse(bundled.verses.isEmpty)
        XCTAssertEqual(Set(bundled.headings.map(\.kind)), [.section])
    }
}

/// How a verse's cross-references read: as stored text only, and none from a
/// table without the column, as the bundled database's is.
final class TranslationVerseCrossReferenceReadTests: XCTestCase {
    private static let verseColumns = """
        id INTEGER PRIMARY KEY AUTOINCREMENT, translation_id TEXT NOT NULL, ref INTEGER NOT NULL,
        book INTEGER NOT NULL, chapter INTEGER NOT NULL, verse INTEGER NOT NULL, text TEXT NOT NULL,
        annotations_json TEXT, footnotes_json TEXT, footnote_refs_json TEXT,
        paragraph INTEGER NOT NULL DEFAULT 0, poetry_json TEXT
        """

    /// Text reads as written; NULL, an integer and a BLOB read as none. An
    /// untyped column, so an integer and a BLOB stay what they are.
    func testCrossReferencesReadAsStoredTextOnly() throws {
        let queue = try DatabaseQueue()
        let json = #"[{"label":"a","offset":5,"refs":[{"sv":43001001}]}]"#
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE translation_verses (\(Self.verseColumns), cross_references_json)")
            let stored: [(any DatabaseValueConvertible)?] = [json, nil, 7, Data(json.utf8)]
            for (index, value) in stored.enumerated() {
                try db.execute(
                    sql: "INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text, cross_references_json) VALUES ('T', ?, 43, 1, ?, 'In the beginning', ?)",
                    arguments: [43_001_001 + index, index + 1, value]
                )
            }
        }
        let verses = try queue.read { try TranslationVerse.order(Column("ref")).fetchAll($0) }
        XCTAssertEqual(verses.map(\.crossReferencesJson), [json, nil, nil, nil])
    }

    /// A table without the column: its verses read, with none. One with it
    /// keeps a verse's, and a save without them clears them (found by Codex).
    func testAVerseReadsWithoutTheColumnAndASaveClearsThem() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE translation_verses (\(Self.verseColumns))")
            try db.execute(sql: "INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text) VALUES ('T', 1001001, 1, 1, 1, 'In the beginning')")
        }
        let verses = try queue.read { try TranslationVerse.fetchAll($0) }
        XCTAssertEqual(verses.map(\.text), ["In the beginning"])
        XCTAssertEqual(verses.map(\.crossReferencesJson), [nil])

        // One with them, into a table with the column, reads back
        let json = #"[{"offset":0,"refs":[],"text":"See Jn 1:1"}]"#
        try queue.write { db in
            try db.execute(sql: "ALTER TABLE translation_verses ADD COLUMN cross_references_json TEXT")
            try TranslationVerse(
                translationId: "T", ref: 1_001_002, book: 1, chapter: 1, verse: 2, text: "And the earth",
                crossReferencesJson: json
            ).insert(db)
        }
        var saved = try XCTUnwrap(try queue.read { try TranslationVerse.filter(Column("ref") == 1_001_002).fetchOne($0) })
        XCTAssertEqual(saved.crossReferencesJson, json)
        saved.crossReferencesJson = nil
        try queue.write { try saved.save($0) }
        let cleared = try queue.read { try TranslationVerse.filter(Column("ref") == 1_001_002).fetchOne($0) }
        XCTAssertNotNil(cleared)
        XCTAssertNil(cleared?.crossReferencesJson)

        // And the bundled database's own, as the reader reads them
        let bundled = try BundledModuleDatabase.shared.getChapter(translationId: bundledID("BSB"), book: 1, chapter: 1)
        XCTAssertFalse(bundled.verses.isEmpty)
        XCTAssertEqual(Set(bundled.verses.map(\.crossReferencesJson)), [nil])
    }
}

/// Whether this database keeps what a compiled module holds, held to core's
/// `LampModuleCompiledSchema` through `CompiledModuleLanding`. Core compiles
/// each kind to check its declaration; this checks the other half, that
/// each declared column has somewhere to go here, can be empty where a module
/// may leave it empty, and arrives.
final class CompiledModuleLandingTests: XCTestCase {
    private let database = ModuleDatabase.shared

    func testEveryColumnACompiledModuleHoldsHasSomewhereToGo() throws {
        for kind in ModuleType.allCases {
            for shape in LampModuleCompiledSchema.tables(for: kind) {
                let name = "\(kind.rawValue)/\(shape.table)"
                guard let landing = CompiledModuleLanding.table(shape.table, of: kind) else {
                    XCTFail("\(name) has no place here: add it to CompiledModuleLanding")
                    continue
                }
                let held = try database.read { try $0.columns(in: landing.destination) }
                let byName = Dictionary(uniqueKeysWithValues: held.map { ($0.name, $0) })
                for column in landing.notKept.keys {
                    XCTAssertTrue(shape.columns.contains(column), "\(name): notKept names \(column), which isn't written")
                }
                for column in shape.columns where landing.notKept[column] == nil {
                    guard let kept = byName[column] else {
                        XCTFail("""
                            \(name).\(column) has no column in \(landing.destination): add one in a \
                            migration, or leave it behind on purpose in CompiledModuleLanding
                            """)
                        continue
                    }
                    // Left empty by a module, or absent from an older one,
                    // it arrives as NULL, which SQLite won't swap for a DEFAULT.
                    let mayBeEmpty = shape.mayBeNull.contains(column) || shape.mayBeAbsent.contains(column)
                    if mayBeEmpty, !landing.filledWhenNull.contains(column) {
                        XCTAssertFalse(kept.isNotNull, "\(name).\(column) may arrive empty, but \(landing.destination) refuses NULL")
                    }
                }
            }
        }
    }

    func testDictionaryArticleMediaCopiesWhenPresentAndDefaultsToNull() throws {
        let store = try UserModulesFixture.empty(in: self)
        let media = #"[{"id":"map","type":"image","filename":"map.png","mimeType":"image/png"}]"#
        try store.writeWithoutTransaction { db in
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, file_path) VALUES ('d', 'dictionary', 'Sample', 'd.lamp');
                ATTACH DATABASE ':memory:' AS compiled;
                CREATE TABLE compiled.dictionary_articles (
                    id TEXT, module_id TEXT, key TEXT, title TEXT, order_index INTEGER, blocks_json TEXT
                );
                INSERT INTO compiled.dictionary_articles VALUES ('d:old', 'd', 'old', 'Old', 0, '[]');
                """)
            try ModuleSyncManager.copyDictionaryArticles(from: "compiled", in: db)
            try db.execute(sql: """
                DELETE FROM compiled.dictionary_articles;
                ALTER TABLE compiled.dictionary_articles ADD COLUMN media_json TEXT;
                INSERT INTO compiled.dictionary_articles VALUES ('d:new', 'd', 'new', 'New', 1, '[]', ?);
                """, arguments: [media])
            try ModuleSyncManager.copyDictionaryArticles(from: "compiled", in: db)
            let rows = try Row.fetchAll(db, sql: "SELECT media_json FROM dictionary_articles ORDER BY order_index")
            XCTAssertEqual(rows.map { $0["media_json"] as String? }, [nil, media])
        }
    }

    /// A lexicon 3.1's articles arrive beside its entries, named for its
    /// module, and are found by their own search index, not the entries'.
    /// A reinstall replaces them rather than adding, a removal takes them,
    /// and a dictionary compiled before 3.1, with no such table, installs.
    func testADictionarysArticlesArrive() async throws {
        // Found by Codex: imported with sync on, the fixtures would be
        // published to the library.
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let id = "landing-articles-\(suffix)", older = "landing-articles-older-\(suffix)"
        defer { for each in [id, older] { remove(.dictionary, id: each) } }
        let source = #"""
            {"meta": {"schemaVersion": "3.1", "id": "\#(id)", "type": "dictionary", "name": "Articles",
                      "keyType": "headword", "language": "english"},
             "entries": [
               {"key": "synagogue", "lemma": "Synagogue", "division": "S",
                "blocks": [{"type": "paragraph", "content": {"text": "A house of assembly and prayer."}}]},
               {"key": "temple", "lemma": "Temple",
                "blocks": [{"type": "paragraph", "content": {"text": "Rebuilt on a grander scale."}}]},
               {"key": "abba", "lemma": "Abba", "senses": [{"id": "1", "gloss": "father"}]}]}
            """#
        func articles(_ module: String) throws -> [Row] {
            try database.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, key, title, division, order_index, blocks_json FROM dictionary_articles
                    WHERE module_id = ? ORDER BY order_index
                    """, arguments: [module])
            }
        }
        func found(_ index: String, in table: String, _ query: String) throws -> [String] {
            try database.read { db in
                try String.fetchAll(db, sql: """
                    SELECT t.key FROM \(index) JOIN \(table) t ON t.rowid = \(index).rowid
                    WHERE \(index) MATCH ? AND t.module_id = ? ORDER BY t.key
                    """, arguments: [query, id])
            }
        }
        func assertIndexExact(file: StaticString = #filePath, line: UInt = #line) throws {
            // A check FTS5 takes as a write.
            try database.write { db in
                XCTAssertNoThrow(try db.execute(sql: """
                    INSERT INTO dictionary_articles_fts(dictionary_articles_fts, rank) VALUES ('integrity-check', 1)
                    """), "the index agrees with its articles", file: file, line: line)
            }
        }

        try await install(source, kind: .dictionary, id: id)
        // Twice: a reinstall replaces the articles rather than adding.
        try await install(source, kind: .dictionary, id: id)
        let rows = try articles(id)
        XCTAssertEqual(rows.map { $0["key"] as String }, ["synagogue", "temple"])
        XCTAssertEqual(rows.map { $0["id"] as String }, ["\(id):synagogue", "\(id):temple"])
        XCTAssertEqual(rows.map { $0["title"] as String }, ["Synagogue", "Temple"])
        XCTAssertEqual(rows.map { $0["division"] as String? }, ["S", nil])
        XCTAssertEqual(rows.map { $0["order_index"] as Int }, [0, 1])
        XCTAssertTrue((rows.first?["blocks_json"] as String?)?.contains("assembly") == true)
        let entries = try database.read { db in
            try String.fetchAll(db, sql: "SELECT key FROM dictionary_entries WHERE module_id = ? ORDER BY key", arguments: [id])
        }
        XCTAssertEqual(entries, ["abba", "synagogue", "temple"], "each article's entry arrives as before")
        // An article's words are its own index's, not the entries'.
        XCTAssertEqual(try found("dictionary_articles_fts", in: "dictionary_articles", "assembly"), ["synagogue"])
        XCTAssertEqual(try found("dictionary_articles_fts", in: "dictionary_articles", "temple"), ["temple"], "by its title")
        XCTAssertEqual(try found("dictionary_fts", in: "dictionary_entries", "assembly"), [])
        try assertIndexExact()

        try database.deleteAllEntriesForModule(moduleId: id)
        XCTAssertEqual(try articles(id).count, 0, "a removal takes the articles")
        XCTAssertEqual(try found("dictionary_articles_fts", in: "dictionary_articles", "assembly"), [])
        try assertIndexExact()

        // Compiled before 3.1: no articles table, nor its index.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = folder.appendingPathComponent("\(older).lamp"), sqlite = folder.appendingPathComponent("module.sqlite")
        _ = try LampModuleCompiler().compile(
            data: Data(try XCTUnwrap(Self.minimalSource(.dictionary, id: older)).utf8),
            sourceFilename: "\(older).json", destinationURL: compiled
        )
        try LampZlib.decompress(Data(contentsOf: compiled), to: sqlite)
        let queue = try DatabaseQueue(path: sqlite.path)
        try await queue.write { db in
            try db.execute(sql: "DROP TABLE dictionary_articles_fts; DROP TABLE dictionary_articles")
        }
        try queue.close()
        let url = folder.appendingPathComponent("given", isDirectory: true).appendingPathComponent("\(older).lamp")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LampZlib.compress(fileAt: sqlite, to: url)
        try await ModuleSyncManager.shared.importModuleFromFile(url: url, moduleType: .dictionary)
        let olderEntries = try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dictionary_entries WHERE module_id = ?", arguments: [older])
        }
        XCTAssertEqual(olderEntries, 1)
        XCTAssertEqual(try articles(older).count, 0)
    }

    /// The articles' search index, as the migration makes it on a database
    /// that has never had it, follows each row put in, changed and taken
    /// out: v27 installs every index's triggers before this table exists,
    /// so the migration's own are the only ones it has. Measured on a fresh
    /// database because the shared one keeps whatever a run before made.
    func testTheArticlesIndexFollowsItsRowsFromTheMigration() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("modules") { db in
            try db.execute(sql: "CREATE TABLE modules (id TEXT PRIMARY KEY); INSERT INTO modules (id) VALUES ('d')")
        }
        migrator.registerMigration("v48") { try ModuleDatabase.createDictionaryArticles(in: $0) }
        try migrator.migrate(queue)
        func found(_ query: String) throws -> [String] {
            try queue.read { db in
                try String.fetchAll(db, sql: """
                    SELECT a.key FROM dictionary_articles_fts JOIN dictionary_articles a ON a.rowid = dictionary_articles_fts.rowid
                    WHERE dictionary_articles_fts MATCH ? ORDER BY a.key
                    """, arguments: [query])
            }
        }
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO dictionary_articles (id, module_id, key, title, order_index, blocks_json, search_text) VALUES
                    ('d:temple', 'd', 'temple', 'Temple', 0, '[]', 'rebuilt by Herod'),
                    ('d:synagogue', 'd', 'synagogue', 'Synagogue', 1, '[]', 'a house of assembly');
                UPDATE dictionary_articles SET search_text = 'a house of prayer' WHERE key = 'synagogue';
                """)
        }
        XCTAssertEqual(try found("herod"), ["temple"])
        XCTAssertEqual(try found("prayer"), ["synagogue"])
        XCTAssertEqual(try found("assembly"), [], "a changed row's old words are gone")
        try queue.write { db in
            try db.execute(sql: "DELETE FROM modules WHERE id = 'd'")
        }
        XCTAssertEqual(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM dictionary_articles") }, 0,
                       "the module's removal takes its articles")
        try queue.write { db in
            XCTAssertNoThrow(try db.execute(sql: """
                INSERT INTO dictionary_articles_fts(dictionary_articles_fts, rank) VALUES ('integrity-check', 1)
                """))
        }
        XCTAssertEqual(try found("herod"), [])
    }

    /// The smallest module of each kind core's own schema test compiles.
    fileprivate static func minimalSource(_ kind: ModuleType, id: String) -> String? {
        switch kind {
        case .book: #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "book", "title": "B", "language": "en"},
             "sections": [{"id": "one", "type": "chapter", "title": "One",
               "content": [{"type": "paragraph", "content": {"text": "T."}}]}]}
            """#
        case .commentary: #"""
            {"meta": {"schemaVersion": "2.2", "seriesAbbrev": "TST", "seriesFull": "Test", "title": "Genesis"},
             "book": "Gen", "bookNumber": 1,
             "chapters": [{"chapter": 1, "sections": [{"title": "C", "sv": 1001001, "ev": 1001002,
               "pericopae": [{"title": "B", "sv": 1001001, "ev": 1001002,
                 "verses": [{"sv": 1001001, "commentary": [{"type": "paragraph", "text": "A note"}]}]}]}]}]}
            """#
        case .dictionary: #"""
            {"meta": {"schemaVersion": "2.1", "id": "\#(id)", "type": "dictionary", "name": "D", "keyType": "strongs"},
             "entries": [{"key": "G1", "lemma": "alpha", "senses": [{"definition": "first"}]}]}
            """#
        case .translation: #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "translation",
                      "name": "T", "abbreviation": "TST", "language": "en"},
             "books": [{"id": "Gen", "name": "Genesis", "number": 1, "testament": "OT",
               "chapters": [{"chapter": 1, "headings": [{"beforeVerse": 1, "level": 1, "text": "Creation"}],
                 "verses": [{"v": 1, "ref": 1001001, "content": {"text": "In the beginning"}}]}]}]}
            """#
        case .plan: #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "plan", "name": "P"},
             "days": [{"day": 1, "readings": [{"sv": 1001001, "ev": 1001999}]}]}
            """#
        case .quiz: #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "quiz", "planId": "shape_plan", "name": "Q",
                      "ageGroups": [{"id": "adult", "label": "Adult", "ageRange": "18+"}]},
             "days": [{"day": 1, "readings": [{"sv": 1001001, "ev": 1001999,
               "quizzes": {"adult": [{"question": {"text": "Who?"}, "answer": "God.",
                 "theme": "doctrine", "christFocused": false, "references": [1001001]}]}}]}]}
            """#
        case .highlights: #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "highlights", "translationId": "ESV",
                      "themes": [{"color": "#ffcc00", "style": 0, "name": "P"}]},
             "verses": [{"ref": 43003016, "highlights": [{"sc": 0, "ec": 3, "style": 0, "color": "#ffcc00"}]}]}
            """#
        case .notes, .devotional: nil
        }
    }

    /// Each table a module's rows land in here, and the column naming it.
    private static func landed(_ kind: ModuleType) -> [(table: String, key: String)] {
        switch kind {
        case .book: [("book_sections", "module_id"), ("book_modules", "id")]
        case .commentary: [("commentary_units", "module_id"), ("commentary_books", "module_id"), ("modules", "id")]
        case .dictionary: [("dictionary_entries", "module_id"), ("modules", "id")]
        case .translation: [
            ("translation_headings", "translation_id"), ("translation_verses", "translation_id"),
            ("translation_books", "translation_id"), ("translations", "id"),
        ]
        case .plan: [("plan_days", "plan_id"), ("plans", "id")]
        case .quiz: [("quiz_questions", "quiz_module_id"), ("quiz_modules", "id")]
        case .highlights: [
            ("highlights", "set_id"), ("highlight_themes", "set_id"), ("highlight_sets", "module_id"), ("modules", "id"),
        ]
        case .notes, .devotional: []
        }
    }

    private func install(_ json: String, kind: ModuleType, id: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: url)
        try await ModuleSyncManager.shared.importModuleFromFile(url: url, moduleType: kind)
    }

    private func remove(_ kind: ModuleType, id: String) {
        try? database.write { db in
            for (table, key) in Self.landed(kind) {
                try db.execute(sql: "DELETE FROM \(table) WHERE \(key) = ?", arguments: [id])
            }
            try db.execute(sql: "DELETE FROM modules WHERE id = ?", arguments: [id])
        }
    }

    /// Every declared kind installs from its smallest module, and fills each
    /// table it lands in: a copy naming a column the module leaves out, or
    /// refusing an empty one, fails here.
    func testTheSmallestModuleOfEachKindInstalls() async throws {
        for kind in ModuleType.allCases {
            let id = "landing-\(kind.rawValue)-\(UUID().uuidString.prefix(8).lowercased())"
            guard let source = Self.minimalSource(kind, id: id) else { continue }
            defer { remove(kind, id: id) }
            do {
                try await install(source, kind: kind, id: id)
            } catch {
                XCTFail("\(kind.rawValue) didn't install: \(error)")
                continue
            }
            for (table, key) in Self.landed(kind) {
                let rows = try database.read { db in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(key) = ?", arguments: [id]) ?? 0
                }
                XCTAssertGreaterThan(rows, 0, "\(kind.rawValue) left \(table) empty")
            }
        }
    }

    /// A shared file renamed on the way ("B 2.lamp", as AirDrop and Files
    /// name a second copy) imports under the ID it holds, and is then found
    /// as installed by that ID.
    func testARenamedModuleFileImportsUnderTheIDItHolds() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "landing-renamed-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { remove(.book, id: id) }
        let compiled = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: Data(try XCTUnwrap(Self.minimalSource(.book, id: id)).utf8),
            sourceFilename: "\(id).json", destinationURL: compiled
        )
        let renamed = folder.appendingPathComponent("\(id) 2.lamp")
        try FileManager.default.moveItem(at: compiled, to: renamed)

        let document = try await ModuleSyncManager.readDocument(at: renamed)
        XCTAssertEqual(document.id, id)
        XCTAssertEqual(document.type, .book)
        let before = await ModuleSyncManager.shared.existingModuleName(of: document)
        XCTAssertNil(before)

        try await ModuleSyncManager.shared.importModuleFromFile(url: renamed, moduleType: .book)
        XCTAssertEqual(try database.books.getBookModule(id: id)?.title, "B")
        XCTAssertNil(try database.books.getBookModule(id: "\(id) 2"))
        let again = try await ModuleSyncManager.readDocument(at: renamed)
        let after = await ModuleSyncManager.shared.existingModuleName(of: again)
        XCTAssertEqual(after, "B")
    }

    /// An installed plan is found by the ID a picked file holds, so the
    /// overwrite question is asked rather than the plan replaced unasked.
    func testAnInstalledPlanIsFoundAsInstalled() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "landing-plan-\(UUID().uuidString.prefix(8).lowercased())"
        defer { remove(.plan, id: id) }
        try await install(try XCTUnwrap(Self.minimalSource(.plan, id: id)), kind: .plan, id: id)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: Data(try XCTUnwrap(Self.minimalSource(.plan, id: id)).utf8),
            sourceFilename: "\(id).json", destinationURL: compiled
        )
        let document = try await ModuleSyncManager.readDocument(at: compiled)
        let name = await ModuleSyncManager.shared.existingModuleName(of: document)
        XCTAssertEqual(name, "P")
    }

    /// A file whose declared kind its tables don't hold is refused before
    /// anything is replaced: a commentary header over no commentary.
    func testAFileDeclaringAKindItDoesntHoldIsRefused() async throws {
        let url = try Self.lamp(named: "landing-hollow") { db in
            try db.execute(sql: "CREATE TABLE module_format (module_id TEXT, module_type TEXT)")
            try db.execute(sql: "INSERT INTO module_format VALUES ('landing-hollow', 'commentary')")
            try db.execute(sql: "CREATE TABLE series_meta (id TEXT)")
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            _ = try await ModuleSyncManager.readDocument(at: url)
            XCTFail("a hollow commentary was read as one")
        } catch let error as ModuleSyncError {
            guard case .importFailed = error else { return XCTFail("\(error)") }
        }
    }

    /// An older phone's highlight export names no module, only its set: it
    /// goes by its file's name, as it always has.
    func testAnOlderHighlightExportGoesByItsFileName() async throws {
        let url = try Self.lamp(named: "landing-old-highlights") { db in
            try db.execute(sql: "CREATE TABLE highlight_meta (id TEXT, name TEXT)")
            try db.execute(sql: "INSERT INTO highlight_meta VALUES ('set-1', 'Mine')")
            try db.execute(sql: "CREATE TABLE highlights (ref INTEGER, sc INTEGER, ec INTEGER)")
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let document = try await ModuleSyncManager.readDocument(at: url)
        XCTAssertEqual(document.id, "landing-old-highlights")
        XCTAssertEqual(document.type, .highlights)
    }

    /// What is installed and published is a copy taken when the file was
    /// read: the file changed after that changes neither.
    func testADocumentKeepsTheFileAsItWasRead() async throws {
        let id = "landing-snapshot-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let compiled = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: Data(try XCTUnwrap(Self.minimalSource(.book, id: id)).utf8),
            sourceFilename: "\(id).json", destinationURL: compiled
        )
        let picked = try Data(contentsOf: compiled)
        let document = try await ModuleSyncManager.readDocument(at: compiled)
        try Data("changed".utf8).write(to: compiled)
        guard case .lamp(let snapshot, _, let digest, _) = document.body else { return XCTFail("not a .lamp") }
        XCTAssertNotEqual(snapshot, compiled)
        XCTAssertEqual(try Data(contentsOf: snapshot), picked)
        XCTAssertEqual(digest, LampSyncContentRevision.digest(for: picked))
    }

    /// A book's JSON replaced in Files after it was read, while the
    /// overwrite question is open, doesn't change which book goes in.
    func testABookJSONKeepsTheFileAsItWasRead() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let first = "landing-json-a-\(suffix)", second = "landing-json-b-\(suffix)"
        defer { remove(.book, id: first); remove(.book, id: second) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let json = folder.appendingPathComponent("book.json")
        try Data(try XCTUnwrap(Self.minimalSource(.book, id: first)).utf8).write(to: json)
        let document = try await ModuleSyncManager.readDocument(at: json)
        try Data(try XCTUnwrap(Self.minimalSource(.book, id: second)).utf8).write(to: json)

        try await ModuleSyncManager.shared.importDocument(document)
        XCTAssertNotNil(try database.books.getBookModule(id: first))
        XCTAssertNil(try database.books.getBookModule(id: second))
    }

    // MARK: Media a module carries (P2 of the media-carrying lamp plan)

    /// A book naming two pictures, one in a folder.
    fileprivate static func bookNamingPictures(id: String) -> String {
        #"""
        {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "book", "title": "B", "language": "en"},
         "sections": [{"id": "one", "type": "chapter", "title": "One",
           "content": [{"type": "paragraph", "content": {"text": "T."}}]}],
         "media": [
           {"id": "one", "type": "image", "filename": "figures/one.png", "mimeType": "image/png"},
           {"id": "two", "type": "image", "filename": "two.png", "mimeType": "image/png"}]}
        """#
    }

    private static let firstPicture = Data("the first picture".utf8)
    private static let secondPicture = Data("the second picture".utf8)

    /// `json` compiled as `<id>.lamp` in `folder`, carrying `files` in a
    /// `module_media` table, with `alter` run on its database last.
    private static func carrying(
        _ json: String, id: String, files: [(String, Data)], in folder: URL,
        alter: ((Database) throws -> Void)? = nil
    ) throws -> URL {
        let plain = folder.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let compiled = plain.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: compiled)
        let database = folder.appendingPathComponent("carrying.sqlite")
        try LampZlib.decompress(fileAt: compiled, to: database)
        // Foreign keys off, so `alter` can rebuild a table without a drop
        // taking every row that references it.
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let queue = try DatabaseQueue(path: database.path, configuration: configuration)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE module_media (path TEXT NOT NULL PRIMARY KEY, size INTEGER NOT NULL,
                    sha256 TEXT NOT NULL, bytes BLOB NOT NULL)
                """)
            for (path, bytes) in files {
                let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                try db.execute(sql: "INSERT INTO module_media VALUES (?, ?, ?, ?)", arguments: [path, bytes.count, sha, bytes])
            }
            try alter?(db)
        }
        try queue.close()
        let url = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        try LampZlib.compress(fileAt: database, to: url)
        return url
    }

    /// Where the reader finds a book's picture, as it looks.
    private static func bookPicture(_ filename: String, of id: String) -> URL? {
        LampBookMediaFiles.url(for: filename, in: ModuleMediaStorage.shared.bookFolders(for: id))
    }

    /// A book carrying its pictures has them placed where the reader looks
    /// and the next sync pass gathers them, as the book's own, and the
    /// confirmation says so.
    func testABookCarryingItsPicturesPlacesThemWhereTheReaderAndThePassLook() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "landing-pictures-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { remove(.book, id: id) }
        defer { try? FileManager.default.removeItem(at: ModuleMediaStorage.shared.mediaDirectory(for: id)) }
        let source = try Self.carrying(
            Self.bookNamingPictures(id: id), id: id,
            files: [("figures/one.png", Self.firstPicture), ("two.png", Self.secondPicture)], in: folder
        )

        let report = try await ModuleSyncManager.shared.importDocument(ModuleSyncManager.readDocument(at: source))

        XCTAssertEqual(report.files.map(\.path), ["figures/one.png", "two.png"])
        XCTAssertEqual(report.files.map(\.outcome), [.placed, .placed])
        XCTAssertEqual(try Self.bookPicture("figures/one.png", of: id).map { try Data(contentsOf: $0) }, Self.firstPicture)
        XCTAssertEqual(try Self.bookPicture("two.png", of: id).map { try Data(contentsOf: $0) }, Self.secondPicture)
        XCTAssertEqual(try database.books.getBookModule(id: id)?.title, "B")
        let gathered = LampBookMediaFiles.outgoing(
            books: [id], otherModules: try database.moduleIDs(otherThan: .book), remotePaths: [],
            folders: ModuleMediaStorage.shared.bookFolders(for:)
        )
        XCTAssertEqual(Set(gathered.files.map(\.remotePath)), [
            try LampSyncFolderLayout.bookMediaPath(moduleID: id, path: "figures/one.png"),
            try LampSyncFolderLayout.bookMediaPath(moduleID: id, path: "two.png"),
        ])
        XCTAssertEqual(LampToast.imported(title: "T", message: "Book", media: report).message, "Book\n2 media files added.")
    }

    /// A picture of that name already here, with other bytes, is kept, the
    /// book still goes in, and the confirmation says what wasn't added.
    func testAPictureAlreadyHereIsKeptAndTheBookStillGoesIn() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "landing-kept-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { remove(.book, id: id) }
        defer { try? FileManager.default.removeItem(at: ModuleMediaStorage.shared.mediaDirectory(for: id)) }
        let theirs = Data("a picture of their own".utf8)
        let place = try XCTUnwrap(LampBookMediaFiles.installURL(
            forFilename: "two.png", in: ModuleMediaStorage.shared.bookFolders(for: id)
        ))
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try theirs.write(to: place)
        let source = try Self.carrying(
            Self.bookNamingPictures(id: id), id: id,
            files: [("figures/one.png", Self.firstPicture), ("two.png", Self.secondPicture)], in: folder
        )

        let report = try await ModuleSyncManager.shared.importDocument(ModuleSyncManager.readDocument(at: source))

        XCTAssertEqual(report.files.map(\.outcome), [.placed, .leftAlone(.otherBytes)])
        XCTAssertEqual(try Data(contentsOf: place), theirs)
        XCTAssertEqual(try database.books.getBookModule(id: id)?.title, "B")
        let toast = LampToast.imported(title: "T", message: "Book", media: report)
        XCTAssertEqual(toast.message, """
            Book
            1 media file added.
            1 media file kept as it was (a different file with the same name was already here).
            """)
        XCTAssertTrue(toast.isError)
    }

    /// A book whose rows fail to go in leaves none of the pictures it
    /// placed: they are nobody's.
    func testABookThatFailsToGoInTakesItsPicturesWithIt() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "landing-failed-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { remove(.book, id: id) }
        defer { try? FileManager.default.removeItem(at: ModuleMediaStorage.shared.mediaDirectory(for: id)) }
        let source = try Self.carrying(
            Self.bookNamingPictures(id: id), id: id,
            files: [("figures/one.png", Self.firstPicture), ("two.png", Self.secondPicture)], in: folder,
            // A title the compiler never leaves out, which this device's
            // book table refuses to be without: the table rebuilt loose.
            alter: { db in
                try db.execute(sql: """
                    CREATE TABLE loose AS SELECT * FROM book_modules;
                    DROP TABLE book_modules;
                    ALTER TABLE loose RENAME TO book_modules;
                    UPDATE book_modules SET title = NULL;
                    """)
            }
        )
        let document = try await ModuleSyncManager.readDocument(at: source)

        do {
            try await ModuleSyncManager.shared.importDocument(document)
            XCTFail("a book with no title went in")
        } catch {}

        XCTAssertNil(Self.bookPicture("figures/one.png", of: id))
        XCTAssertNil(Self.bookPicture("two.png", of: id))
        XCTAssertNil(try database.books.getBookModule(id: id))
    }

    /// The rich commentary example, under an ID of this test's own.
    private static func richCommentary(id: String) throws -> String {
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../lamp-bible-core/Schemas/commentary_rich_example.json").standardizedFileURL
        try XCTSkipUnless(FileManager.default.fileExists(atPath: example.path), "core's rich commentary example isn't here")
        return try String(contentsOf: example, encoding: .utf8)
            .replacingOccurrences(of: #""id": "EXR_John""#, with: #""id": "\#(id)""#)
    }

    /// A commentary's own media folder here, to remove after: never the
    /// folder all commentaries share, which an ID with none would give.
    private func commentaryFolder(_ id: String) throws -> (folder: URL, commentaries: [String]) {
        let commentaries = try database.registry.getAllModules().filter { $0.type == .commentary }.map(\.id) + [id]
        let folder = ModuleMediaStorage.shared.commentaryFolders(for: id, among: commentaries).install
        try XCTSkipUnless(folder.lastPathComponent == id, "\(id) has no folder of its own here")
        return (folder, commentaries)
    }

    /// A commentary's picture and recording go in its own folder, where
    /// its reader looks.
    func testACommentaryCarryingItsMediaPlacesItInItsOwnFolder() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "EXR_landing\(UUID().uuidString.prefix(8).lowercased())"
        let json = try Self.richCommentary(id: id)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { remove(.commentary, id: id) }
        let (mediaFolder, commentaries) = try commentaryFolder(id)
        defer { try? FileManager.default.removeItem(at: mediaFolder) }
        let talk = Data("a recording".utf8)
        let source = try Self.carrying(
            json, id: id, files: [("prologue-map.png", Self.firstPicture), ("talk.m4a", talk)], in: folder
        )

        let report = try await ModuleSyncManager.shared.importDocument(ModuleSyncManager.readDocument(at: source))

        XCTAssertEqual(report.files.map(\.outcome), [.placed, .placed])
        let map = try XCTUnwrap(ModuleMediaStorage.shared.commentaryMediaURL(
            filename: "prologue-map.png", moduleId: id, among: commentaries
        ))
        XCTAssertEqual(try Data(contentsOf: map), Self.firstPicture)
        XCTAssertEqual(LampToast.imported(title: "T", message: "C", media: report).message, "C\n2 media files added.")
    }

    /// A commentary's picture whose name its folder already holds in
    /// another case is not added, even with the same bytes: its pass
    /// refuses the same, and its reader shows neither as the other.
    func testACommentaryPictureNamedInAnotherCaseHereIsNotAdded() async throws {
        let syncing = await MainActor.run { ModuleSyncManager.shared.getStorage() != nil }
        try XCTSkipIf(syncing, "Sync is on: an import would publish to the library")
        let id = "EXR_landing\(UUID().uuidString.prefix(8).lowercased())"
        let json = try Self.richCommentary(id: id)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { remove(.commentary, id: id) }
        let (mediaFolder, _) = try commentaryFolder(id)
        defer { try? FileManager.default.removeItem(at: mediaFolder) }
        try FileManager.default.createDirectory(at: mediaFolder, withIntermediateDirectories: true)
        try Self.firstPicture.write(to: mediaFolder.appendingPathComponent("Prologue-Map.png"))
        let source = try Self.carrying(json, id: id, files: [("prologue-map.png", Self.firstPicture)], in: folder)

        let report = try await ModuleSyncManager.shared.importDocument(ModuleSyncManager.readDocument(at: source))

        XCTAssertEqual(report.files.map(\.outcome), [.leftAlone(.otherBytes)])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mediaFolder.path), ["Prologue-Map.png"])
    }

    /// What goes into the library is the module without its table, packed
    /// again; a module that carried none goes as the very file.
    func testTheLibraryTakesAModuleWithoutTheMediaItCarried() async throws {
        let id = "landing-copy-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try Self.carrying(Self.bookNamingPictures(id: id), id: id, files: [("two.png", Self.secondPicture)], in: folder)
        let database = folder.appendingPathComponent("unpacked.sqlite")
        try LampZlib.decompress(fileAt: source, to: database)
        let prepared = try LampModuleMedia.prepare(
            databaseAt: database, moduleID: id, kind: .book, stagingFolder: folder.appendingPathComponent("staging")
        )

        let copy = try ModuleSyncManager.libraryCopy(
            of: source, carried: .init(strippedDatabaseURL: prepared.strippedDatabaseURL), in: folder
        )

        XCTAssertNotEqual(copy, source)
        let unpacked = folder.appendingPathComponent("copy.sqlite")
        try LampZlib.decompress(fileAt: copy, to: unpacked)
        let queue = try DatabaseQueue(path: unpacked.path)
        let tables = try await queue.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        try queue.close()
        XCTAssertFalse(tables.contains("module_media"))
        XCTAssertTrue(tables.contains("book_modules"))
        XCTAssertEqual(try ModuleSyncManager.libraryCopy(of: source, carried: .init(), in: folder), source)
    }

    /// A `.lamp` of a database `build` makes, named `name`, in a folder of
    /// its own.
    private static func lamp(named name: String, _ build: (Database) throws -> Void) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = folder.appendingPathComponent("db.sqlite")
        let queue = try DatabaseQueue(path: database.path)
        try queue.inDatabase(build)
        try queue.close()
        let url = folder.appendingPathComponent(name).appendingPathExtension("lamp")
        try LampZlib.compress(fileAt: database, to: url)
        return url
    }

    /// A picked module is streamed to disk, never held whole: reading one
    /// whose 64 MiB don't compress grows the footprint by under 16 MiB.
    func testReadingAModuleFileKeepsItsBytesOutOfMemory() async throws {
        let id = "landing-large-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let small = folder.appendingPathComponent("small", isDirectory: true)
        try FileManager.default.createDirectory(at: small, withIntermediateDirectories: true)
        let compiled = small.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: Data(try XCTUnwrap(Self.minimalSource(.book, id: id)).utf8),
            sourceFilename: "\(id).json", destinationURL: compiled
        )
        // The module, padded with bytes no codec can shrink.
        let expanded = folder.appendingPathComponent("large.sqlite")
        try LampZlib.decompress(fileAt: compiled, to: expanded)
        let queue = try DatabaseQueue(path: expanded.path)
        try await queue.write { db in
            try db.execute(sql: "CREATE TABLE padding (bytes BLOB NOT NULL)")
            for _ in 0..<64 {
                var chunk = Data(count: 1 << 20)
                let status = chunk.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 1 << 20, $0.baseAddress!) }
                XCTAssertEqual(status, errSecSuccess)
                try db.execute(sql: "INSERT INTO padding (bytes) VALUES (?)", arguments: [chunk])
            }
        }
        try queue.close()
        let large = folder.appendingPathComponent("\(id).lamp")
        try LampZlib.compress(fileAt: expanded, to: large)
        try FileManager.default.removeItem(at: expanded)
        let size = try XCTUnwrap(try large.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertGreaterThan(size, 64 << 20, "the padding compressed")

        let sampler = FootprintSampler()
        let document: ModuleDocument
        do {
            document = try await ModuleSyncManager.readDocument(at: large)
        } catch {
            _ = sampler.stop()
            throw error
        }
        let growth = sampler.stop()
        XCTAssertEqual(document.id, id)
        XCTAssertLessThan(growth, 16 << 20, "grew \(growth >> 20) MiB reading a \(size >> 20) MiB file")
    }

    /// What an author writes beside the text arrives: a translation's
    /// departures from its numbering, a plan's source and licence, a
    /// dictionary's bibliography.
    func testWhatAnAuthorWritesBesideTheTextIsKept() async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let translation = "landing-departures-\(suffix)"
        let plan = "landing-source-\(suffix)"
        let dictionary = "landing-bibliography-\(suffix)"
        defer {
            remove(.translation, id: translation)
            remove(.plan, id: plan)
            remove(.dictionary, id: dictionary)
        }

        try await install(#"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(translation)", "type": "translation",
                      "name": "T", "abbreviation": "TDP", "language": "en",
                      "versificationMappings": ["ROM 14:24-26 = ROM 16:25-27"]},
             "books": [{"id": "Rom", "name": "Romans", "number": 45, "testament": "NT",
               "chapters": [{"chapter": 14, "verses": [{"v": 24, "ref": 45014024, "content": {"text": "Now to him"}}]}]}]}
            """#, kind: .translation, id: translation)
        try await install(#"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(plan)", "type": "plan", "name": "P",
                      "source": "The Bible in a Year", "license": "CC BY 4.0"},
             "days": [{"day": 1, "readings": [{"sv": 1001001, "ev": 1001999}]}]}
            """#, kind: .plan, id: plan)
        try await install(#"""
            {"meta": {"schemaVersion": "2.1", "id": "\#(dictionary)", "type": "dictionary", "name": "D",
                      "keyType": "strongs", "editor": "E. Ditor", "publisher": "P. Ublisher",
                      "year": 1889, "isbn": "978-0-00-000000-0", "language": "en"},
             "entries": [{"key": "G1", "lemma": "alpha", "senses": [{"definition": "first"}]}]}
            """#, kind: .dictionary, id: dictionary)

        try database.read { db in
            let departures = try String.fetchOne(
                db, sql: "SELECT versification_mappings FROM translations WHERE id = ?", arguments: [translation]
            )
            XCTAssertEqual(departures.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) },
                           ["ROM 14:24-26 = ROM 16:25-27"])
            let planRow = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT source, license FROM plans WHERE id = ?", arguments: [plan]))
            XCTAssertEqual(planRow["source"] as String?, "The Bible in a Year")
            XCTAssertEqual(planRow["license"] as String?, "CC BY 4.0")
            let dictionaryRow = try XCTUnwrap(Row.fetchOne(
                db, sql: "SELECT editor, publisher, year, isbn, language FROM modules WHERE id = ?", arguments: [dictionary]
            ))
            XCTAssertEqual(dictionaryRow["editor"] as String?, "E. Ditor")
            XCTAssertEqual(dictionaryRow["publisher"] as String?, "P. Ublisher")
            XCTAssertEqual(dictionaryRow["year"] as Int?, 1889)
            XCTAssertEqual(dictionaryRow["isbn"] as String?, "978-0-00-000000-0")
            XCTAssertEqual(dictionaryRow["language"] as String?, "en")
        }
    }

    /// A commentary compiled by core, given what a 2.3 volume adds, as no
    /// compiler writes yet: media, a unit's blocks and declared id, and two
    /// front-matter sections, one inside the other. `id` names a single
    /// volume, or with `series` a series file holding one volume of
    /// Genesis. With `preStep4`, the file is as one built before those were
    /// stored.
    private func installRichCommentary(id: String, series: Bool, preStep4: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let volumes = folder.appendingPathComponent("volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let body = #"""
             "book": "Gen", "bookNumber": 1,
             "chapters": [{"chapter": 1, "sections": [{"title": "C", "sv": 1001001, "ev": 1001002,
               "pericopae": [{"title": "B", "sv": 1001001, "ev": 1001002,
                 "verses": [{"sv": 1001001, "commentary": [{"type": "paragraph", "text": "A note"}]}]}]}]}]}
            """#
        let compiled = folder.appendingPathComponent("\(id).lamp")
        if series {
            let manifest = #"""
                {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "commentary-series", "name": "Rich", "abbreviation": "\#(id)"},
                 "volumes": [{"id": "\#(id)_Gen", "book": "Gen", "bookNumber": 1, "title": "Genesis"}]}
                """#
            let volume = #"{"meta": {"schemaVersion": "2.2", "id": "\#(id)_Gen", "type": "commentary", "seriesAbbrev": "\#(id)", "seriesFull": "Rich", "title": "Genesis"},"# + body
            try Data(manifest.utf8).write(to: folder.appendingPathComponent("series.json"))
            try Data(volume.utf8).write(to: volumes.appendingPathComponent("\(id)_Gen.json"))
            _ = try LampModuleCompiler().compileSeries(
                seriesURL: folder.appendingPathComponent("series.json"), volumesDirectory: volumes, destinationURL: compiled
            )
        } else {
            let volume = #"{"meta": {"schemaVersion": "2.2", "id": "\#(id)", "type": "commentary", "seriesAbbrev": "RV", "seriesFull": "Rich", "title": "Genesis"},"# + body
            _ = try LampModuleCompiler().compile(data: Data(volume.utf8), sourceFilename: "\(id).json", destinationURL: compiled)
        }
        let sqlite = folder.appendingPathComponent("module.sqlite")
        try LampZlib.decompress(Data(contentsOf: compiled), to: sqlite)
        let queue = try DatabaseQueue(path: sqlite.path)
        try await queue.write { db in
            XCTAssertEqual(try db.tableExists("series_meta"), series, "compiled as the format meant")
            if preStep4 {
                try db.execute(sql: """
                    DROP TABLE commentary_front_matter_fts;
                    DROP TABLE commentary_front_matter;
                    ALTER TABLE commentary_books DROP COLUMN media_json;
                    ALTER TABLE commentary_units DROP COLUMN blocks_json;
                    ALTER TABLE commentary_units DROP COLUMN declared_id;
                    """)
                return
            }
            try db.execute(sql: """
                UPDATE commentary_books SET media_json = '[{"id":"m1","type":"image","filename":"one.png"}]';
                UPDATE commentary_units SET blocks_json = '[{"type":"image","mediaId":"m1"}]', declared_id = 'prologue'
                    WHERE rowid = (SELECT min(rowid) FROM commentary_units);
                """)
            // The owner is the module in a volume, the series in a series file.
            let intro = "\(id):1:front:intro", date = "\(id):1:front:date"
            let rows: [(String, String, String?, String, Int, String)] = [
                (intro, "intro", nil, "Introduction", 0, "An introduction."),
                (date, "date", intro, "Date", 1, "Written late."),
            ]
            for (order, row) in rows.enumerated() {
                let columns = (series ? [] : ["module_id"]) + [
                    "id", "book_number", "section_id", "parent_id", "title", "depth", "order_index", "blocks_json", "search_text",
                ]
                let values: [(any DatabaseValueConvertible)?] = (series ? [] : [id]) + [
                    row.0, 1, row.1, row.2, row.3, row.4, order,
                    #"[{"type":"paragraph","content":{"text":"x"}}]"#, row.5,
                ]
                try db.execute(
                    sql: "INSERT INTO commentary_front_matter (\(columns.joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))",
                    arguments: StatementArguments(values)
                )
            }
        }
        try queue.close()
        let url = folder.appendingPathComponent("given", isDirectory: true).appendingPathComponent("\(id).lamp")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LampZlib.compress(fileAt: sqlite, to: url)
        try await ModuleSyncManager.shared.importModuleFromFile(url: url, moduleType: .commentary)
    }

    /// What a 2.3 commentary adds arrives, in a series file and in a volume
    /// naming its module: a series file's front matter is named for the
    /// module it's installed as, parent and all. Its search index finds a
    /// section, and keeps exact through a reinstall and a removal. A file
    /// from before any of it installs without.
    func testACommentarysBlocksMediaAndFrontMatterArrive() async throws {
        let suffix = UUID().uuidString.prefix(6).uppercased()
        let series = "LRS\(suffix)", volume = "landing-rich-volume-\(suffix.lowercased())"
        let older = "LRO\(suffix)"
        defer {
            for id in [series, volume, older] { remove(.commentary, id: id) }
            try? database.write { db in
                try db.execute(sql: "DELETE FROM commentary_series WHERE id IN (?, ?)", arguments: [series, older])
            }
        }

        func frontMatter(_ id: String) throws -> [Row] {
            try database.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, parent_id, section_id, depth, order_index FROM commentary_front_matter
                    WHERE module_id = ? ORDER BY order_index
                    """, arguments: [id])
            }
        }
        func found(_ id: String, _ query: String) throws -> [String] {
            try database.read { db in
                try String.fetchAll(db, sql: """
                    SELECT f.section_id FROM commentary_front_matter_fts
                    JOIN commentary_front_matter f ON f.rowid = commentary_front_matter_fts.rowid
                    WHERE commentary_front_matter_fts MATCH ? AND f.module_id = ?
                    """, arguments: [query, id])
            }
        }
        func assertIndexExact(file: StaticString = #filePath, line: UInt = #line) throws {
            // A check FTS5 takes as a write.
            try database.write { db in
                XCTAssertNoThrow(try db.execute(sql: """
                    INSERT INTO commentary_front_matter_fts(commentary_front_matter_fts, rank) VALUES ('integrity-check', 1)
                    """), "the index agrees with its sections", file: file, line: line)
            }
        }

        for (id, isSeries) in [(series, true), (volume, false)] {
            try await installRichCommentary(id: id, series: isSeries)
            // Twice: a reinstall replaces the sections rather than adding.
            try await installRichCommentary(id: id, series: isSeries)

            let rows = try frontMatter(id)
            XCTAssertEqual(rows.map { $0["section_id"] as String }, ["intro", "date"], id)
            XCTAssertEqual(rows.map { $0["depth"] as Int }, [0, 1], id)
            let ids = rows.map { $0["id"] as String }
            XCTAssertEqual(rows.map { $0["parent_id"] as String? }, [nil, ids.first], "\(id): the parent is named as its section is")
            // A series file's, written by the series, are named here for
            // the module as well, as its units are.
            let owner = isSeries ? "\(series):\(series)" : volume
            XCTAssertEqual(ids, ["\(owner):1:front:intro", "\(owner):1:front:date"])
            XCTAssertEqual(try found(id, "late"), ["date"], id)

            try database.read { db in
                let media = try String.fetchOne(db, sql: "SELECT media_json FROM commentary_books WHERE module_id = ?", arguments: [id])
                XCTAssertEqual(media?.contains("one.png"), true, id)
                let unit = try Row.fetchOne(db, sql: """
                    SELECT blocks_json, declared_id FROM commentary_units WHERE module_id = ? AND declared_id IS NOT NULL
                    """, arguments: [id])
                XCTAssertEqual(unit?["declared_id"] as String?, "prologue", id)
                XCTAssertEqual((unit?["blocks_json"] as String?)?.contains("m1"), true, id)
            }
        }
        try assertIndexExact()

        // Removed, its sections go, from the index too.
        try database.deleteAllEntriesForModule(moduleId: series)
        try database.deleteModule(id: series)
        XCTAssertEqual(try frontMatter(series).count, 0)
        XCTAssertEqual(try found(series, "late"), [])
        try database.deleteModule(id: volume)
        XCTAssertEqual(try frontMatter(volume).count, 0, "a module's sections go with it")
        try assertIndexExact()

        try await installRichCommentary(id: older, series: true, preStep4: true)
        XCTAssertEqual(try frontMatter(older).count, 0)
        let units = try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM commentary_units WHERE module_id = ?", arguments: [older]) ?? 0
        }
        XCTAssertGreaterThan(units, 0, "a module from before step 4 still installs")
    }

    /// A translation compiled by core whose headings name their kinds, every
    /// one core knows, a section named and unnamed, and one a later Lamp
    /// might add; and whose first verse carries cross-references.
    private func installKindedTranslation(id: String) async throws {
        try await install(#"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "translation",
                      "name": "K", "abbreviation": "TKD", "language": "en"},
             "books": [{"id": "Psa", "name": "Psalms", "number": 19, "testament": "OT",
               "chapters": [{"chapter": 119, "headings": [
                   {"beforeVerse": 1, "level": 1, "text": "Book Five", "kind": "division"},
                   {"beforeVerse": 1, "level": 2, "text": "Aleph", "kind": "acrostic"},
                   {"beforeVerse": 2, "level": 1, "text": "Named section", "kind": "section"},
                   {"beforeVerse": 2, "level": 2, "text": "Unnamed section"},
                   {"beforeVerse": 3, "level": 1, "text": "A Psalm of David", "kind": "superscription"},
                   {"beforeVerse": 3, "level": 2, "text": "She", "kind": "speaker"},
                   {"beforeVerse": 4, "level": 1, "text": "Some manuscripts", "kind": "note"},
                   {"beforeVerse": 4, "level": 2, "text": "Later", "kind": "refrain"}],
                 "verses": [{"v": 1, "ref": 19119001, "content": {"text": "Blessed are the blameless"},
                             "crossReferences": [{"label": "a", "offset": 8, "refs": [{"sv": 19001001, "ev": 19001002}]}]},
                            {"v": 2, "ref": 19119002, "content": {"text": "Blessed are they"}},
                            {"v": 3, "ref": 19119003, "content": {"text": "They do no wrong"}},
                            {"v": 4, "ref": 19119004, "content": {"text": "You have commanded"}}]}]}]}
            """#, kind: .translation, id: id)
    }

    /// A heading's kind arrives as core stores it, NULL for a section, a
    /// later Lamp's kept by name, and reads back as each kind, the later one
    /// and none as sections. A verse's cross-references arrive as given.
    func testAHeadingsKindAndAVersesCrossReferencesArrive() async throws {
        let id = "landing-kinds-\(UUID().uuidString.prefix(8).lowercased())"
        defer { remove(.translation, id: id) }
        try await installKindedTranslation(id: id)

        let stored = try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT text, kind FROM translation_headings WHERE translation_id = ? ORDER BY before_verse, level
                """, arguments: [id]).map { ($0["text"] as String, $0["kind"] as String?) }
        }
        XCTAssertEqual(stored.map(\.0), [
            "Book Five", "Aleph", "Named section", "Unnamed section", "A Psalm of David", "She", "Some manuscripts", "Later",
        ])
        XCTAssertEqual(stored.map(\.1), ["division", "acrostic", nil, nil, "superscription", "speaker", "note", "refrain"])

        let read = try TranslationDatabase.shared.getHeadingsForChapter(translationId: id, book: 19, chapter: 119)
        let kinds = Dictionary(uniqueKeysWithValues: read.map { ($0.text, $0.kind) })
        XCTAssertEqual(kinds, [
            "Book Five": .division, "Aleph": .acrostic, "Named section": .section, "Unnamed section": .section,
            "A Psalm of David": .superscription, "She": .speaker, "Some manuscripts": .note, "Later": .section,
        ])
        XCTAssertEqual(read.first { $0.text == "Later" }?.rawKind, "refrain", "a later Lamp's kind is kept by name")

        // As core's compiler wrote them, NULL for a verse without.
        let crossReferences = try database.read { db in
            try String?.fetchAll(db, sql: """
                SELECT cross_references_json FROM translation_verses WHERE translation_id = ? ORDER BY ref
                """, arguments: [id])
        }
        XCTAssertEqual(crossReferences.count, 4)
        XCTAssertEqual(crossReferences.dropFirst().map { $0 == nil }, [true, true, true])
        let first = try XCTUnwrap(crossReferences.first ?? nil, "the first verse's cross-references arrive")
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.utf8)) as? [[String: Any]])
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?["label"] as? String, "a")
        XCTAssertEqual(decoded.first?["offset"] as? Int, 8)
        let refs = decoded.first?["refs"] as? [[String: Int]]
        XCTAssertEqual(refs, [["sv": 19001001, "ev": 19001002]])
    }
}

final class ModuleDatabaseSetAsideTests: XCTestCase {
    private func temporaryDatabase() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("usermodules.db")
    }

    private func setAsideFolder(for database: ModuleDatabase, parentName: String = "Set Aside") throws -> URL {
        let parent = database.fileURL.deletingLastPathComponent().appendingPathComponent(parentName)
        let folders = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 1)
        let folder = try XCTUnwrap(database.setAsideFolder)
        XCTAssertEqual(folder.standardizedFileURL.path, folders.first?.standardizedFileURL.path)
        return folder
    }

    // This file has no SQLite header. Even trying to open it can rewrite
    // the shared memory file and remove the log.
    func testFileWithoutSQLiteHeaderAndItsSidecarsAreKeptByteForByte() throws {
        let url = try temporaryDatabase()
        let files = [
            url: Data("not a database".utf8),
            URL(fileURLWithPath: url.path + "-wal"): Data("old log".utf8),
            URL(fileURLWithPath: url.path + "-shm"): Data("old shared memory".utf8),
            URL(fileURLWithPath: url.path + "-journal"): Data("old rollback journal".utf8),
        ]
        for (file, bytes) in files { try bytes.write(to: file) }

        let database = try ModuleDatabase(at: url)
        let folder = try setAsideFolder(for: database)
        for (file, bytes) in files {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(file.lastPathComponent)), bytes)
        }

        try database.write { db in
            try db.execute(sql: "INSERT INTO modules (id, type, name, file_path) VALUES ('new', 'notes', 'New', 'new.lamp')")
        }
        let reopened = try DatabaseQueue(path: url.path)
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.read { try String.fetchOne($0, sql: "SELECT name FROM modules WHERE id = 'new'") }, "New")
    }

    func testCorruptionAtOpenSetsAsideTheDatabaseAndMakesAFreshOne() throws {
        let url = try temporaryDatabase()
        let original = try DatabaseQueue(path: url.path)
        try original.write { try $0.execute(sql: "CREATE TABLE fixture (body TEXT)") }
        try original.close()

        // GRDB reads sqlite_master at open. Damage its root page type
        // immediately after the 100-byte database header.
        var damaged = try Data(contentsOf: url)
        damaged[100] = 0xff
        try damaged.write(to: url)
        XCTAssertThrowsError(try DatabaseQueue(path: url.path)) { error in
            XCTAssertEqual((error as? GRDB.DatabaseError)?.resultCode, .SQLITE_CORRUPT)
        }

        let database = try ModuleDatabase(at: url)
        let folder = try setAsideFolder(for: database)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(url.lastPathComponent)), damaged)
        XCTAssertTrue(try database.read { try $0.tableExists("modules") })
    }

    func testOldLogDoesNotStayBesideTheFreshDatabase() throws {
        let url = try temporaryDatabase()
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let bytes = Data("a log from the old database".utf8)
        try Data("unreadable".utf8).write(to: url)
        try bytes.write(to: wal)

        let database = try ModuleDatabase(at: url)
        if FileManager.default.fileExists(atPath: wal.path) {
            XCTAssertNotEqual(try Data(contentsOf: wal), bytes)
        }
        // SQLite can clear a log left in place. Check where it went too.
        let folder = try setAsideFolder(for: database)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(wal.lastPathComponent)), bytes)
        XCTAssertTrue(try database.read { try $0.tableExists("modules") })
    }

    func testLogLeftByAnInterruptedMoveIsSetAsideBeforeOpening() throws {
        let url = try temporaryDatabase()
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let bytes = Data("orphan log".utf8)
        try bytes.write(to: wal)

        let database = try ModuleDatabase(at: url)
        let folder = try setAsideFolder(for: database)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(wal.lastPathComponent)), bytes)
        XCTAssertTrue(try database.read { try $0.tableExists("modules") })
    }

    func testFileNamedSetAsideIsLeftAlone() throws {
        let url = try temporaryDatabase()
        let document = url.deletingLastPathComponent().appendingPathComponent("Set Aside")
        let bytes = Data("someone's document".utf8)
        try bytes.write(to: document)
        let broken = Data("not a SQLite database".utf8)
        try broken.write(to: url)

        let database = try ModuleDatabase(at: url)
        let folder = try setAsideFolder(for: database, parentName: "Set Aside 2")
        XCTAssertEqual(try Data(contentsOf: document), bytes)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(url.lastPathComponent)), broken)
    }

    private func databaseWithNoteOnlyInWAL() throws -> URL {
        let source = try temporaryDatabase()
        let original = try DatabaseQueue(path: source.path)
        defer { try? original.close() }
        try original.writeWithoutTransaction { db in
            try db.execute(sql: "CREATE TABLE fixture (body TEXT)")
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL"), "wal")
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "INSERT INTO fixture VALUES ('Keep this note')")
        }

        // Copy while the writer is open, as a clean close checkpoints the log.
        let url = try temporaryDatabase()
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: source.path + suffix),
                                             to: URL(fileURLWithPath: url.path + suffix))
        }
        return url
    }

    func testDatabaseWithLiveSidecarsOpensWithTheNoteFromItsLog() throws {
        let url = try databaseWithNoteOnlyInWAL()
        let database = try ModuleDatabase(at: url)
        XCTAssertNil(database.setAsideFolder)
        let parent = url.deletingLastPathComponent().appendingPathComponent("Set Aside")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
        XCTAssertEqual(try database.read { try String.fetchOne($0, sql: "SELECT body FROM fixture") }, "Keep this note")
    }

    func testMigrationResourceErrorsLeaveTheDatabaseInPlace() throws {
        let codes: [GRDB.ResultCode] = [
            .SQLITE_FULL, .SQLITE_IOERR_READ, .SQLITE_CANTOPEN, .SQLITE_PERM,
            .SQLITE_BUSY, .SQLITE_PROTOCOL, .SQLITE_NOMEM, .SQLITE_READONLY, .SQLITE_ABORT,
        ]
        for code in codes {
            let url = try databaseWithNoteOnlyInWAL()
            let parent = url.deletingLastPathComponent().appendingPathComponent("Set Aside")
            XCTAssertThrowsError(try ModuleDatabase(at: url) { _ in
                throw GRDB.DatabaseError(resultCode: code)
            }) { error in
                XCTAssertEqual((error as? GRDB.DatabaseError)?.extendedResultCode, code)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path), "Set aside after \(code)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            let reopened = try DatabaseQueue(path: url.path)
            defer { try? reopened.close() }
            XCTAssertEqual(try reopened.read { try String.fetchOne($0, sql: "SELECT body FROM fixture") }, "Keep this note")
        }
    }

    func testFailedMigrationLeavesTheOriginalRowInTheSetAsideDatabase() throws {
        enum Failure: Error { case migration }
        try assertFailedMigrationSetsAsideOriginalRow(throwing: Failure.migration)
    }

    func testCorruptionDuringMigrationSetsAsideTheDatabase() throws {
        try assertFailedMigrationSetsAsideOriginalRow(throwing: GRDB.DatabaseError(resultCode: .SQLITE_CORRUPT))
    }

    private func assertFailedMigrationSetsAsideOriginalRow(throwing failure: Error) throws {
        let url = try databaseWithNoteOnlyInWAL()
        var attempts = 0
        // Don't let releasing the queue stand in for closing it before the move.
        var original: DatabaseQueue?
        defer { try? original?.close() }
        let database = try ModuleDatabase(at: url) { queue in
            attempts += 1
            if attempts == 1 {
                original = queue
                throw failure
            }
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(try database.read { try $0.tableExists("fixture") })

        // Beside its log the database could read the row even without the close.
        let saved = try setAsideFolder(for: database).appendingPathComponent(url.lastPathComponent)
        let mainFile = try temporaryDatabase()
        try FileManager.default.copyItem(at: saved, to: mainFile)
        let reopened = try DatabaseQueue(path: mainFile.path)
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.read { try String.fetchOne($0, sql: "SELECT body FROM fixture") }, "Keep this note")
    }
}

final class ModuleDatabaseWriteTests: XCTestCase {
    private final class FirstPassStore: ModuleDatabase {
        private let lock = NSLock()
        private var attempts = 0
        var creations: Int { lock.withLock { attempts } }
        var arriving: Module?

        @concurrent override func insertModule(_ module: Module, creation: ModuleCreation) async throws -> Bool {
            lock.withLock { attempts += 1 }
            return try await super.insertModule(module, creation: creation)
        }

        override func claimedModules(in snapshot: Set<ModuleType>?) throws -> [LampInstalledModuleFile] {
            let files = try super.claimedModules(in: snapshot)
            // The pass installs its copy after the first check, before the write.
            if let arriving {
                self.arriving = nil
                try saveModule(arriving)
            }
            return files
        }
    }

    @MainActor func testOverlappingDefaultNotesLoadsShareOneCreation() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try FirstPassStore(at: UserModulesFixture.empty(in: self).fileURL)
        let manager = ModuleSyncManager(database: store)
        let first = Task.immediate { try await manager.ensureDefaultNotesModule() }
        let second = Task.immediate { try await manager.ensureDefaultNotesModule() }
        try await first.value
        try await second.value
        XCTAssertEqual(store.creations, 1)
        XCTAssertEqual(try store.registry.getAllModules(type: .notes).map(\.id), ["notes"])
        XCTAssertEqual(try store.pendingModulePublications(type: .notes), ["notes"])
    }

    @MainActor func testDefaultNotesWaiterRetriesWhenOwnerIsCancelled() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Task.immediate needs iOS 26") }
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: store)
        // Both callers reach their await before the main actor can start
        // the shared attempt. Cancel its owner while the other is waiting.
        let owner = Task.immediate { try await manager.ensureDefaultNotesModule() }
        let waiter = Task.immediate { try await manager.ensureDefaultNotesModule() }
        owner.cancel()
        do {
            try await owner.value
            XCTFail("The cancelled owner succeeded")
        } catch is CancellationError {}
        try await waiter.value
        XCTAssertEqual(try store.pendingModulePublications(type: .notes), ["notes"])
    }

    func testDefaultNotesCanBeSavedAfterDeletionAndReset() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: store)
        let scope = NotesScope(moduleId: "notes", book: 43, chapter: 3)
        func reopenAndSave() async throws {
            XCTAssertNil(try store.registry.getModule(id: "notes"))
            let loaded = await NotesLoad.read(scope, manager: manager, database: store)
            XCTAssertTrue(try loaded.get().isEmpty)
            XCTAssertEqual(try store.registry.getModule(id: "notes")?.type, .notes)
            let note = NoteEntry(moduleId: "notes", verseId: scope.verseId(16), content: "Saved")
            try store.saveChapterNotes([note], base: [], moduleId: "notes", book: 43, chapter: 3)
            try await manager.exportModule(id: "notes")
            XCTAssertEqual(try store.getNotesForChapter(moduleId: "notes", book: 43, chapter: 3).map(\.content), ["Saved"])
        }
        try await manager.ensureDefaultNotesModule()
        try store.deleteModuleAndEntries(id: "notes")
        try await reopenAndSave()
        try store.forceResetDatabase()
        try await reopenAndSave()
    }

    func testDefaultWritingCanBeSavedAfterDeletionAndReset() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: store)
        let id = WritingCollection.id
        func reopenAndSave() async throws {
            XCTAssertNil(try store.registry.getModule(id: id))
            try await manager.ensureDefaultDevotionalsModule()
            XCTAssertEqual(try store.registry.getModule(id: id)?.isEditable, true)
            let writing = Devotional(
                meta: DevotionalMeta(id: "reflection", title: "Saved", created: 100, lastModified: nil),
                markdownContent: "A reflection."
            )
            try await manager.saveDevotional(writing, moduleId: id, publishing: false)
            try await manager.exportModule(id: id)
            XCTAssertEqual(try store.getDevotionalEntry(id: "reflection")?.title, "Saved")
        }
        try await manager.ensureDefaultDevotionalsModule()
        try store.deleteModuleAndEntries(id: id)
        try await reopenAndSave()
        try store.forceResetDatabase()
        try await reopenAndSave()
    }

    func testDefaultCreationRetriesFailedPublicationWithoutRepublishing() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: store)
        for (id, type) in [("notes", ModuleType.notes), (WritingCollection.id, .devotional)] {
            func ensure() async throws {
                if type == .notes { try await manager.ensureDefaultNotesModule() }
                else { try await manager.ensureDefaultDevotionalsModule() }
            }
            try store.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refusePublication BEFORE INSERT ON sync_pending_module_publications
                    BEGIN SELECT RAISE(ABORT, 'publication refused'); END
                    """)
            }
            do {
                try await ensure()
                XCTFail("Creation succeeded without recording publication")
            } catch let error as GRDB.DatabaseError {
                XCTAssertEqual(error.message, "publication refused")
            }
            XCTAssertNil(try store.registry.getModule(id: id))
            try store.write { try $0.execute(sql: "DROP TRIGGER refusePublication") }
            try await ensure()
            XCTAssertEqual(try store.pendingModulePublications(type: type), [id])
            try store.clearPendingModulePublication(moduleId: id)
            try await ensure()
            XCTAssertEqual(try store.pendingModulePublications(type: type), [])
        }
    }

    func testReadOnlyDevotionalCannotStandInForDefaultWriting() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let id = WritingCollection.id
        try store.saveModule(Module(id: id, type: .devotional, name: "Read only", filePath: "\(id).lamp", isEditable: false))
        do {
            try await ModuleSyncManager(database: store).ensureDefaultDevotionalsModule()
            XCTFail("An uneditable module passed for the writing collection")
        } catch ModuleSyncError.importFailed {}
        XCTAssertEqual(try store.registry.getModule(id: id)?.isEditable, false)
        XCTAssertEqual(try store.pendingModulePublications(type: .devotional), [])
    }

    func testDefaultCollectionsInstalledDuringCreationKeepTheirMetadata() async throws {
        let store = try FirstPassStore(at: UserModulesFixture.empty(in: self).fileURL)
        let manager = ModuleSyncManager(database: store)
        for (id, type) in [("notes", ModuleType.notes), (WritingCollection.id, .devotional)] {
            store.arriving = Module(id: id, type: type, name: "From the Mac", filePath: "\(id).lamp", isEditable: true)
            if type == .notes { try await manager.ensureDefaultNotesModule() }
            else { try await manager.ensureDefaultDevotionalsModule() }
            XCTAssertNil(store.arriving)
            XCTAssertEqual(try store.registry.getModule(id: id)?.name, "From the Mac")
            XCTAssertEqual(try store.pendingModulePublications(type: type), [])
        }
    }

    func testExistingNotesIDCanBeEnsuredButCannotBeCreatedAsNew() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let notes = Module(id: "notes", type: .notes, name: "Original", filePath: "notes.lamp", isEditable: true)
        try store.saveModule(notes)
        var copy = notes
        copy.name = "Imported"
        let inserted = try await store.insertModule(copy, creation: .ifMissing)
        XCTAssertFalse(inserted)
        do {
            try await store.insertModule(copy)
            XCTFail("A request for a new collection reused an existing one")
        } catch ModuleSyncError.importFailed {}
        XCTAssertEqual(try store.registry.getModule(id: notes.id)?.name, notes.name)

        try store.write { try $0.execute(sql: "UPDATE modules SET type = 'unknown' WHERE id = 'notes'") }
        do {
            try await store.insertModule(copy, creation: .ifMissing)
            XCTFail("An unknown type was mistaken for notes")
        } catch ModuleSyncError.importFailed {}
    }

    func testFailedNotesCreationKeepsSavedSectionsAndClosesEditorUntilRetry() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let manager = ModuleSyncManager(database: store)
        let asked = NotesScope(moduleId: "notes", book: 43, chapter: 3)
        var load = NotesLoad()
        load.apply(.success([.verse(16, content: "Already saved")]), for: asked)
        try store.saveModule(Module(id: "notes", type: .book, name: "Taken", filePath: "notes.lamp"))
        let result = await NotesLoad.read(asked, manager: manager, database: store)
        XCTAssertThrowsError(try result.get()) { error in
            guard case ModuleSyncError.importFailed = error else { return XCTFail("Unexpected error \(error)") }
        }
        load.apply(result, for: asked)
        XCTAssertEqual(load.savedSections.map(\.content), ["Already saved"])
        XCTAssertNil(load.scope)
        try store.deleteModule(id: "notes")
        let retry = await NotesLoad.read(asked, manager: manager, database: store)
        load.apply(retry, for: asked)
        XCTAssertEqual(load.scope, asked)
        XCTAssertTrue(load.savedSections.isEmpty)
        XCTAssertEqual(try store.registry.getModule(id: "notes")?.type, .notes)
    }

    /// A write here holds the write lock from its start. Another connection
    /// writing meanwhile, as an import's word lists do, waits its turn
    /// rather than leaving this write's read stale and the write refused
    /// at once (SQLITE_BUSY_SNAPSHOT), as a module saved just after an
    /// import once was.
    func testAWriteThatReadsFirstHoldsTheLockAgainstAnotherConnection() throws {
        let database = ModuleDatabase.shared
        var config = Configuration()
        config.busyMode = .immediateError
        let other = try DatabaseQueue(path: database.fileURL.path, configuration: config)
        defer { try? other.close() }
        let ids = ["write-lock-\(UUID().uuidString)", "write-lock-other-\(UUID().uuidString)"]
        defer { for id in ids { try? database.deleteModule(id: id) } }
        let insert = "INSERT INTO modules (id, type, name, file_path, is_editable) VALUES (?, 'notes', 'Probe', 'p.lamp', 0)"

        try database.write { db in
            _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM modules")
            XCTAssertThrowsError(
                try other.write { try $0.execute(sql: insert, arguments: [ids[1]]) },
                "the other connection wrote while this write was under way"
            )
            try db.execute(sql: insert, arguments: [ids[0]])
        }
        XCTAssertNotNil(try database.registry.getModule(id: ids[0]))
    }
}

final class SyncFileRecordTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private let source = "webdav:https://records-\(UUID().uuidString).test/LampBible|someone"
    private let notes = "Notes/notes.lamp"

    override func tearDownWithError() throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ?", arguments: [source])
            try db.execute(sql: "DELETE FROM sync_pending_manifest_changes WHERE source = ?", arguments: [source])
        }
    }

    func testAnotherEndpointStartsFromNothing() throws {
        try database.recordSyncUpload(source: source, path: notes, digest: "d1", revision: "r1", replacing: nil)
        XCTAssertNil(try database.syncFileRecord(source: "folder:/elsewhere", path: notes))
    }

    func testChangesWaitForABundleAndANewerOneSurvivesTheClear() throws {
        try database.recordSyncUpload(
            source: source, path: notes, digest: "d1", revision: "r1", replacing: "r0",
            at: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try database.recordSyncLocalDeletion(
            source: source, path: "Highlights/old.lamp", at: Date(timeIntervalSince1970: 1_800_000_001)
        )
        let carried = try database.pendingManifestChanges(source: source)
        XCTAssertEqual(carried.map(\.change), [.delete, .write])
        XCTAssertEqual(try database.pendingManifestDeletions(source: source), ["Highlights/old.lamp": 1_800_000_001_000])

        // Uploaded again while the pass that read `carried` was still running.
        try database.recordSyncUpload(
            source: source, path: notes, digest: "d2", revision: "r2", replacing: "r1",
            at: Date(timeIntervalSince1970: 1_800_000_002)
        )
        try database.clearPendingManifestChanges(carried)

        let left = try database.pendingManifestChanges(source: source)
        XCTAssertEqual(left.map(\.revision), ["r2"])
    }
}

private extension XCTestCase {
    func temporaryModuleDatabaseForUnicodeTests() throws -> ModuleDatabase {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return try ModuleDatabase(at: folder.appendingPathComponent("usermodules.db"))
    }
}

final class CanonicalSyncPathTests: XCTestCase {
    private let source = "folder:/test"
    private let composed = "Notes/Café.lamp"
    private let decomposed = "Notes/Cafe\u{301}.lamp"
    private let early = Date(timeIntervalSince1970: 100)
    private let late = Date(timeIntervalSince1970: 200)

    func testPendingDeletionsKeepBothPathsAndReportTheLatestTime() throws {
        let database = try temporaryModuleDatabaseForUnicodeTests()
        for (older, newer) in [(composed, decomposed), (decomposed, composed)] {
            try database.recordSyncLocalDeletion(source: source, path: newer, at: late)
            try database.recordSyncLocalDeletion(source: source, path: older, at: early)
            let queued = try database.pendingManifestChanges(source: source)
            XCTAssertEqual(queued.map { LampExactID($0.path) }, [LampExactID(decomposed), LampExactID(composed)])
            XCTAssertEqual(try database.pendingManifestDeletions(source: source), [newer: 200_000])
        }
    }

    func testQueuedTwinDeletionsDuringRecordSaveAndDocumentInstall() async throws {
        let database = try temporaryModuleDatabaseForUnicodeTests()
        try database.recordSyncUpload(
            source: source, path: composed, digest: "a", revision: "r1", replacing: nil, at: early
        )
        let records = try database.libraryRecords(source: source)
        let library = PhonePassLibrary(
            storage: LibraryServerStorage(server: LibraryServer()), source: source, deviceName: "Phone", database: database
        )
        try database.recordSyncLocalDeletion(source: source, path: composed, at: early)
        try database.recordSyncLocalDeletion(source: source, path: decomposed, at: late)
        try database.saveLibraryRecords(records, source: source, at: late)
        XCTAssertTrue(try database.syncFileRecords(source: source).isEmpty)
        let queued = try database.pendingManifestChanges(source: source)
        XCTAssertEqual(queued.map { LampExactID($0.path) }, [LampExactID(decomposed), LampExactID(composed)])

        // Taking in any document reads the entire deletion queue. Delete
        // this one mid-pass so it must be skipped before opening the file.
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: "test", name: "outline.md")
        try database.recordSyncLocalDeletion(source: source, path: path, at: late)
        let missing = database.fileURL.deletingLastPathComponent().appendingPathComponent("missing.md")
        _ = try await library.install(path, from: missing, agreedDigest: nil)
        let skipped = await library.deletedWhileTakenIn
        XCTAssertEqual(skipped, [path])
    }

    func testSaveUpdatesOnlyTheExactPathOfTheNewestRecord() throws {
        let database = try temporaryModuleDatabaseForUnicodeTests()
        try database.recordSyncUpload(
            source: source, path: composed, digest: "a", revision: "r1", replacing: nil, at: late
        )
        try database.recordSyncUpload(
            source: source, path: decomposed, digest: "b", revision: "r2", replacing: nil, at: early
        )
        let sibling = try XCTUnwrap(database.syncFileRecord(source: source, path: decomposed))
        var records = try database.libraryRecords(source: source)
        let files = try XCTUnwrap(records.sources[source]?.files)
        XCTAssertEqual(files.keys.map { LampExactID($0) }, [LampExactID(composed)])
        XCTAssertEqual(files[composed], LampSyncFileRecords.Record(uploadedDigest: "a", installedRevision: "r1"))

        records.recordUpload(composed, in: source, digest: "changed", revision: "r3")
        try database.saveLibraryRecords(records, source: source, at: Date(timeIntervalSince1970: 300))
        let changed = try XCTUnwrap(database.syncFileRecord(source: source, path: composed))
        XCTAssertEqual(changed.lastRevision, "r1")
        XCTAssertEqual(changed.pendingRevision, "r3")
        XCTAssertEqual(changed.uploadedDigest, "changed")
        XCTAssertEqual(changed.updatedAt, 300_000)
        XCTAssertEqual(try database.syncFileRecord(source: source, path: decomposed), sibling)

        try database.saveLibraryRecords(LampSyncFileRecords(), source: source, at: late)
        XCTAssertTrue(try database.syncFileRecords(source: source).isEmpty)
    }

    func testTiedRecordsUseBinaryPathOrderAndDeletingTheWinnerKeepsItsSibling() throws {
        let database = try temporaryModuleDatabaseForUnicodeTests()
        for (path, revision) in [(composed, "a"), (decomposed, "b")] {
            try database.recordSyncUpload(
                source: source, path: path, digest: nil, revision: revision, replacing: nil, at: early
            )
        }
        let records = try database.libraryRecords(source: source)
        let files = try XCTUnwrap(records.sources[source]?.files)
        XCTAssertEqual(files.keys.map { LampExactID($0) }, [LampExactID(decomposed)])
        XCTAssertEqual(files[decomposed]?.installedRevision, "b")
        try database.recordSyncLocalDeletion(source: source, path: decomposed, at: late)
        try database.saveLibraryRecords(records, source: source, at: late)
        XCTAssertNil(try database.syncFileRecord(source: source, path: decomposed))
        XCTAssertEqual(try database.syncFileRecord(source: source, path: composed)?.lastRevision, "a")
    }
}

final class CanonicalModuleIDTests: XCTestCase {
    private let ids = ["Cafe\u{301}", "Café"]

    func testHighlightDeletionsQueueBothExactModules() throws {
        let database = try temporaryModuleDatabaseForUnicodeTests()
        for (index, id) in ids.enumerated() {
            try database.saveModule(Module(id: id, type: .highlights, name: id, filePath: "\(id).lamp", isEditable: true))
            let set = HighlightSet(id: "\(id)-set", moduleId: id, name: id, translationId: "KJV", created: 1, lastModified: 1)
            try database.saveHighlightSet(set)
            try database.write { db in
                var entry = HighlightEntry(setId: set.id, ref: 1_001_001 + index, sc: 0, ec: 3)
                try entry.insert(db)
                try ModuleDatabase.recordPersonalDeletion(db, .highlight, ModuleDatabase.ledgerKey(entry), at: 2_000)
            }
        }
        try database.applyPersonalDeletionLedger()
        let queued = try database.pendingModulePublications(type: .highlights)
        XCTAssertEqual(queued.map(LampExactID.init), ids.map(LampExactID.init))
    }

    func testBookParentAndChildCanDifferOnlyInUnicodeForm() {
        func section(_ id: String, parent: String?) -> BookSection {
            BookSection(
                id: id, moduleId: "book", sectionId: id, parentId: parent, sectionType: "chapter",
                title: id, depth: parent == nil ? 0 : 1, orderIndex: 0, contentJson: "[]", searchText: id
            )
        }
        let roots = BookSectionHierarchy.roots(from: [
            section(ids[0], parent: nil), section(ids[1], parent: ids[0])
        ])
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots.first?.children?.map { LampExactID($0.id) }, [LampExactID(ids[1])])
        XCTAssertNil(roots.first?.children?.first?.children)
    }

    func testSyncCompletedReadingsKeepsBothRowsAndRecordsTheLatestTick() throws {
        let queue = try DatabaseQueue()
        try UserDatabase.migrator.migrate(queue)
        let local = ids.map { CompletedReading(id: "\($0)_1_r0_2026", completedAt: Date(timeIntervalSince1970: 10)) }
        let remote = zip(local, [100.0, 200.0]).map { row, time in
            CompletedReading(id: row.id, completedAt: Date(timeIntervalSince1970: time))
        }
        try queue.write { db in
            for row in local { try row.insert(db) }
            XCTAssertTrue(try UserDatabase.syncCompletedReadings(with: remote, in: db))

            // SQLite keeps both IDs byte for byte, each with its own time.
            // The String-keyed ledger can hold only one completion.
            let rows = try CompletedReading.order(Column("id")).fetchAll(db)
            XCTAssertEqual(rows.map { LampExactID($0.id) }, remote.map { LampExactID($0.id) })
            XCTAssertEqual(rows.map(\.completedAt), remote.map(\.completedAt))
            let progress = try XCTUnwrap(UserDatabase.planProgress(in: db))
            XCTAssertEqual(progress.completedReadings, [remote[1].id: 200_000])
            XCTAssertFalse(try UserDatabase.syncCompletedReadings(with: remote, in: db))
        }
    }

    @MainActor
    func testSyncedReadingIDsSurviveTheBaseAndCanBeDeletedSeparately() throws {
        let settings = UserSettings()
        let readings = zip(ids, [200.0, 100.0]).map { id, time in
            CompletedReading(id: "\(id)_1_r0_2026", completedAt: Date(timeIntervalSince1970: time))
        }
        let base = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: nil, readingIDs: [], settings: settings
        )
        let plan = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: settings, localReadings: [], remoteSettings: settings, remoteReadings: readings, base: base
        )
        XCTAssertEqual(plan.readings.map { LampExactID($0.id) }, readings.map { LampExactID($0.id) })
        let next = UserSettingsSyncManager.SettingsSyncBase(
            source: "test", token: nil, readingIDs: plan.readingIDs, settings: settings
        )
        let decoded = try JSONDecoder().decode(
            UserSettingsSyncManager.SettingsSyncBase.self, from: JSONEncoder().encode(next)
        )
        XCTAssertEqual(decoded.readingIDs.count, 2)
        let after = try UserSettingsSyncManager.shared.planSettingsMerge(
            localSettings: settings, localReadings: readings,
            remoteSettings: settings, remoteReadings: [readings[1]], base: decoded
        )
        XCTAssertEqual(after.readings.map { LampExactID($0.id) }, [LampExactID(readings[1].id)])
    }
}

final class LibraryRecordMappingTests: XCTestCase {
    func testEveryCoreRecordFieldSurvivesDatabaseRoundTrip() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let database = try ModuleDatabase(at: folder.appendingPathComponent("usermodules.db"))
        let source = "folder:/test"
        let path = "Notes/notes.lamp"
        let record = LampSyncFileRecords.Record(
            uploadedDigest: "digest", installedRevision: "installed", pendingRevision: "pending"
        )

        // Only Source.files goes through this mapping. The phone keeps each
        // highlight set's module ID in highlight_sets.module_id.
        func saveAndLoad(_ value: LampSyncFileRecords.Record, _ change: String) throws -> LampSyncFileRecords.Record {
            var records = LampSyncFileRecords()
            records.sources[source, default: .init()].files[path] = value
            try database.saveLibraryRecords(records, source: source)
            let loaded = try database.libraryRecords(source: source)
            return try XCTUnwrap(loaded.record(path, in: source), "Missing record after \(change)")
        }

        func fields(_ value: LampSyncFileRecords.Record) throws -> [String: NSObject] {
            let data = try JSONEncoder().encode(value)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: NSObject])
        }

        let allowedOmissions: [String: String] = [:] // Codable key to reason
        let expected = try fields(record)
        let restored = try saveAndLoad(record, "initial save")
        let actual = try fields(restored)
        let defaults = try fields(.init())
        // Synthesized Codable omits nil optionals. Mirror catches a new field
        // even before the fixture supplies a non-default value for it.
        let labels = Set(Mirror(reflecting: record).children.compactMap(\.label))
        let unmatched = labels.subtracting(expected.keys).subtracting(allowedOmissions.keys)
        XCTAssertTrue(unmatched.isEmpty, """
            Unmatched Record Mirror labels \(unmatched.sorted()). Encoded keys \(expected.keys.sorted()).
            Check for nil fixture values, renamed CodingKeys or property wrappers.
            """)
        for (key, reason) in allowedOmissions {
            XCTAssertFalse(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Explain omitting Record.\(key)")
        }
        let keys = expected.keys.filter { allowedOmissions[$0] == nil }.sorted()
        for key in keys {
            XCTAssertNotEqual(expected[key], defaults[key], "Set Record.\(key) to a non-default value in the fixture")
            XCTAssertEqual(actual[key], expected[key], "Record.\(key) did not survive saveLibraryRecords / libraryRecords")
        }
        if allowedOmissions.isEmpty {
            XCTAssertEqual(restored, record)
        }

        func checkUpdate(_ key: String, to value: NSObject?, _ change: String) throws {
            var input = expected
            input[key] = value // Removing the key decodes an optional as nil.
            let data = try JSONSerialization.data(withJSONObject: input)
            let updated = try JSONDecoder().decode(LampSyncFileRecords.Record.self, from: data)
            let result = try saveAndLoad(updated, "\(change) Record.\(key)")
            let saved = try fields(result)
            for field in keys {
                XCTAssertEqual(saved[field], input[field], "Record.\(key) \(change) failed. Wrong value for \(field)")
            }
        }

        // An existing row is saved only if the comparison notices a change.
        // Restore the baseline so the previous clear can't trigger the next write.
        for key in keys {
            let original = try XCTUnwrap(expected[key] as? String, "Supply an alternate value for Record.\(key)")
            try checkUpdate(key, to: "\(original)-new" as NSString, "set")
            try checkUpdate(key, to: defaults[key], "clear")
            try checkUpdate(key, to: expected[key], "restore")
        }
    }
}

final class LibrarySyncPathTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testDeletingADocumentHerePublishesALocalRemoval() throws {
        let folder = try temporaryDirectory()
        let database = try ModuleDatabase(at: folder.appendingPathComponent("usermodules.db"))
        let documents = LampWritingDocumentStore(rootURL: folder.appendingPathComponent("WritingWorkspaces"))
        let reviews = LampWritingReviewStore(rootURL: folder)
        let writingID = UUID().uuidString
        let name = "outline.md"
        let seen = Data("Outline.".utf8)
        XCTAssertTrue(try documents.write(seen, writingID: writingID, name: name, replacing: nil))
        let watch = LampDocumentPublication.watch(try documents.url(writingID: writingID, name: name))

        try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: name, seen: seen, source: nil, device: "iPhone",
            documents: documents, reviews: reviews, database: database
        )

        XCTAssertEqual(watch.latest?.source, .localRemoval)
    }

    func testRemovingABookWhoseIDStartsWithAMarkRecordsItsDeletion() throws {
        let database = try ModuleDatabase(at: temporaryDirectory().appendingPathComponent("usermodules.db"))
        let source = "folder:/test"
        let id = "\u{301}x"
        let book = "Books/\(id).lamp"
        for path in [book, "Dictionaries/\(id).lamp"] {
            try database.recordSyncUpload(source: source, path: path, digest: "d", revision: "r", replacing: nil)
        }

        ModuleSyncManager.recordModuleRemoval(type: .book, moduleId: id, source: source, database: database)

        XCTAssertEqual(Array(try database.pendingManifestDeletions(source: source).keys), [book])
    }

    func testRemovingABookDeletesOnlyTheExactFormOfItsID() throws {
        let database = try ModuleDatabase(at: temporaryDirectory().appendingPathComponent("usermodules.db"))
        let source = "folder:/test"
        let removed = "Books/\u{E9}.lamp"
        let kept = "Books/e\u{301}.lamp"
        for path in [removed, kept] {
            try database.recordSyncUpload(source: source, path: path, digest: "d", revision: "r", replacing: nil)
        }

        ModuleSyncManager.recordModuleRemoval(type: .book, moduleId: "\u{E9}", source: source, database: database)

        // Read the rows directly: a String-keyed dictionary takes the two paths for one.
        let deletions = try database.pendingManifestChanges(source: source).filter { $0.change == .delete }
        XCTAssertEqual(deletions.map { LampExactID($0.path) }, [LampExactID(removed)])
        XCTAssertNotNil(try database.syncFileRecord(source: source, path: kept))
    }

    func testTranslationIDKeepsTheMarkAfterTheListPrefix() {
        let displayID = "translation-\u{301}x"
        XCTAssertEqual(DisplayModule.translationID(from: displayID, type: .translation), "\u{301}x")
        XCTAssertNil(DisplayModule.translationID(from: displayID, type: .book))
        XCTAssertNil(DisplayModule.translationID(from: "x", type: .translation))
    }

    func testModuleInfoShowsTheIDAndPathOfATranslationStartingWithAMark() throws {
        let folder = try temporaryDirectory()
        let database = try ModuleDatabase(at: folder.appendingPathComponent("usermodules.db"))
        let storage = ICloudModuleStorage(documentsURL: folder)
        let module = DisplayModule(from: Module(
            id: "translation-\u{301}x", type: .translation, name: "Translation", filePath: "\u{301}x.lamp"
        ))
        let path = "Translations/\u{301}x.lamp"
        try database.recordSyncUpload(
            source: ICloudLibraryStorage.librarySource, path: path, digest: "d", revision: "r", replacing: nil
        )

        let info = ModuleInfo.read(module, storage: storage, database: database)

        XCTAssertEqual(info.details.first { $0.label == "ID" }?.value, "\u{301}x")
        XCTAssertEqual(info.details.first { $0.label == "Library Path" }?.value, path)
    }

    func testModuleInfoFindsOnlyTheExactBookPath() throws {
        let folder = try temporaryDirectory()
        let database = try ModuleDatabase(at: folder.appendingPathComponent("usermodules.db"))
        let storage = ICloudModuleStorage(documentsURL: folder)
        let ids = ["\u{301}x", "\u{E9}", "e\u{301}"]
        for id in ids {
            try database.recordSyncUpload(
                source: ICloudLibraryStorage.librarySource, path: "Books/\(id).lamp",
                digest: "d", revision: "r", replacing: nil
            )
        }

        for id in ids {
            let module = DisplayModule(from: Module(id: id, type: .book, name: "Book", filePath: "\(id).lamp"))
            let info = ModuleInfo.read(module, storage: storage, database: database)
            let paths = info.details.filter { $0.label == "Library Path" }.compactMap(\.value)
            XCTAssertEqual(paths.map { LampExactID($0) }, [LampExactID("Books/\(id).lamp")])
        }
    }

    func testWritingDropFolderRequestsTheFullNameBehindAPlaceholder() throws {
        let folder = try temporaryDirectory()
        try Data().write(to: folder.appendingPathComponent(".\u{301}x.md.icloud"))
        try Data().write(to: folder.appendingPathComponent("visible.icloud"))
        var requested: [String] = []

        let pending = WritingDropFolder.requestDownloads(in: folder) { requested.append($0.lastPathComponent) }

        XCTAssertTrue(pending)
        XCTAssertEqual(requested, ["\u{301}x.md"])
    }

    func testAWritingsPictureCanStartWithAMark() throws {
        let database = ModuleDatabase.shared
        let moduleID = "\u{301}collection-\(UUID().uuidString)"
        let writingID = UUID().uuidString
        let source = "folder:/\(UUID().uuidString)"
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let media = "\(LampSyncFolderLayout.devotionalMediaDirectory)/\(moduleID)"
        let folder = documents.appendingPathComponent(media, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? database.saveLibraryRecords(LampSyncFileRecords(), source: source)
            try? database.deleteModule(id: moduleID)
            try? database.write { db in
                try db.execute(sql: "DELETE FROM devotional_collection_changes WHERE module_id = ?", arguments: [moduleID])
            }
        }

        // The collection is already up, so only a picture of this writing can make it wait.
        let module = Module(
            id: moduleID, type: .devotional, name: "Writings", filePath: "\(moduleID).lamp", isEditable: true
        )
        try database.saveModule(module)
        let exported = try ModuleSyncManager.shared.exportDevotionalModuleToSQLite(module)
        var records = LampSyncFileRecords()
        records.recordInstall(
            "\(ModuleType.devotional.libraryFolder)/\(moduleID).lamp", in: source,
            revision: "r", digest: LibrarySyncPass.digest(exported)
        )
        try database.saveLibraryRecords(records, source: source)

        let picture = Data([1])
        func addPicture(to id: String, named name: String) throws {
            let own = folder.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            try picture.write(to: own.appendingPathComponent(name))
        }
        try addPicture(to: writingID + "-other", named: "map.png")
        XCTAssertFalse(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleID, source: source))
        try addPicture(to: writingID, named: "\u{301}map.png")
        XCTAssertTrue(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleID, source: source))

        records.recordInstall(
            "\(media)/\(writingID)/\u{301}map.png", in: source,
            revision: "p", digest: LampSyncContentRevision.digest(for: picture)
        )
        try database.saveLibraryRecords(records, source: source)
        XCTAssertFalse(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleID, source: source))
    }

    func testABookKeepsItsLibraryPathWhenInstalled() throws {
        let path = "Books/\u{301}x.lamp"
        let file = try XCTUnwrap(PhonePassLibrary.moduleFileInfo(for: path))
        XCTAssertEqual(file.id, "\u{301}x")
        XCTAssertEqual("\(file.type.libraryFolder)/\(file.filePath)", path)
    }

    func testCompressedModuleExtensionsAfterAnArabicNumberSign() {
        XCTAssertTrue(ModuleSyncManager.isCompressedModule("x\u{600}.lamp"))
        XCTAssertTrue(ModuleSyncManager.isCompressedModule("x\u{600}.DB.ZLIB"))
        XCTAssertFalse(ModuleSyncManager.isCompressedModule("x\u{600}.lamp.tmp"))
    }

    func testICloudFindsAndListsAPlaceholderWhoseModuleNameStartsWithAMark() async throws {
        let documents = try temporaryDirectory()
        let notes = documents.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let name = "\u{301}x\u{600}.lamp"
        try Data().write(to: notes.appendingPathComponent(".\(name).icloud"))
        let storage = ICloudModuleStorage(documentsURL: documents, downloadItem: { try Data([1]).write(to: $0) })

        XCTAssertEqual(ICloudModuleStorage.inspectExistingContent(documentsURL: documents), .hasContent)
        let files = try await storage.listFiles(path: "Notes")
        XCTAssertEqual(files.map(\.name), [name])
    }
}

// MARK: - Design B pass

/// A WebDAV server holding the library as files, with strong revisions and
/// conditional writes and deletes, as the Synology serves them.
actor LibraryServer {
    private(set) var files: [String: LampSyncRemoteFile] = [:]
    private var next = 0
    private(set) var writes: [String] = []
    private(set) var deletes: [String] = []

    func file(_ path: String) -> LampSyncRemoteFile? { files[path] }

    /// A missing file reappears with its original revision.
    func restore(_ path: String, _ file: LampSyncRemoteFile) { files[path] = file }

    /// Downloads, by path, as a device's reads.
    private(set) var fetches: [String] = []
    private(set) var listings: [String] = []
    private(set) var revisionLookups: [String] = []

    private(set) var deleteAttempts: [String] = []

    func resetLog() {
        attempts = []
        writeConditions = [:]
        writes = []
        fetches = []
        listings = []
        revisionLookups = []
        deleteAttempts = []
        deletes = []
    }

    func fetch(_ path: String) -> LampSyncRemoteFile? {
        fetches.append(path)
        whileFetching.removeValue(forKey: path)?()
        return visible(path)
    }

    /// What the person does on the device while `path` downloads, once.
    private var whileFetching: [String: @Sendable () -> Void] = [:]
    func whileFetching(_ path: String, _ action: @escaping @Sendable () -> Void) {
        whileFetching[path] = action
    }

    /// Another device's write.
    @discardableResult
    func seed(_ path: String, _ data: Data) -> String {
        next += 1
        let revision = "\"lib-\(next)\""
        files[path] = LampSyncRemoteFile(data: data, revision: revision)
        return revision
    }

    /// As a Synology: a PUT answers with no ETag, so a writer confirms by
    /// reading back. With `lagging`, reads keep showing the body from before
    /// each write until `catchUp()`.
    private(set) var withholdsRevisions = false
    private(set) var lagging = false
    private var before: [String: LampSyncRemoteFile?] = [:]
    /// Apache, which the Synology runs, tags a file weak for the second after
    /// it changes: modelled as the next reads of each written path.
    private var weakReadsAfterWrite = 0
    private var weakReadsLeft: [String: Int] = [:]
    func behaveLikeASynology(lagging: Bool, weakReadsAfterWrite: Int = 0) {
        withholdsRevisions = true
        self.lagging = lagging
        self.weakReadsAfterWrite = weakReadsAfterWrite
    }
    func catchUp() { before = [:]; lagging = false }
    /// What a read sees now.
    func visible(_ path: String) -> LampSyncRemoteFile? {
        let file: LampSyncRemoteFile?
        if let stale = before[path] { file = stale } else { file = files[path] }
        return file.map { weakened($0, at: path) }
    }
    private func weakened(_ file: LampSyncRemoteFile, at path: String) -> LampSyncRemoteFile {
        guard let left = weakReadsLeft[path], left > 0, let revision = file.revision else { return file }
        weakReadsLeft[path] = left - 1
        return LampSyncRemoteFile(data: file.data, revision: "W/" + revision)
    }

    /// Every write sent, taken or refused.
    private(set) var attempts: [String] = []
    private(set) var writeConditions: [String: LampSyncWriteCondition] = [:]

    private var competingWrites: [String: Data] = [:]
    func replaceBeforeNextWrite(_ path: String, with data: Data) { competingWrites[path] = data }

    func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) throws -> String? {
        writeConditions[path] = condition
        attempts.append(path)
        if let replacement = competingWrites.removeValue(forKey: path) { seed(path, replacement) }
        let current = files[path]
        switch condition {
        case .ifAbsent where current != nil:
            throw LampWebDAVStorage.StorageError.preconditionFailed
        case .ifRevision(let expected)
            where !LampWebDAVStorage.isStrongETag(expected)
                || !LampSyncConditionalWrite.namesSameRevision(current?.revision, expected):
            throw LampWebDAVStorage.StorageError.preconditionFailed
        default:
            break
        }
        writes.append(path)
        if weakReadsAfterWrite > 0 { weakReadsLeft[path] = weakReadsAfterWrite }
        if lagging, before[path] == nil { before[path] = .some(current) }
        let revision = seed(path, data)
        whileWriting.removeValue(forKey: path)?()
        return withholdsRevisions ? nil : revision
    }

    /// What the person does on the device once `path` is written, before the
    /// pass hears back, once.
    private var whileWriting: [String: @Sendable () -> Void] = [:]
    func whileWriting(_ path: String, _ action: @escaping @Sendable () -> Void) {
        whileWriting[path] = action
    }

    /// Paths whose next ask for a revision goes unanswered.
    private var unansweredRevisions: Set<String> = []
    func failNextRevision(of path: String) { unansweredRevisions.insert(path) }
    func answerRevision(_ path: String) throws {
        revisionLookups.append(path)
        if unansweredRevisions.remove(path) != nil { throw URLError(.timedOut) }
    }

    /// Paths whose next removal fails, as one cut off partway would.
    private var failingDeletes: Set<String> = []
    func failNextDelete(of path: String) { failingDeletes.insert(path) }

    func delete(_ path: String, condition: LampSyncWriteCondition) throws {
        deleteAttempts.append(path)
        if failingDeletes.remove(path) != nil { throw URLError(.networkConnectionLost) }
        guard let current = files[path] else { return }
        if case .ifRevision(let expected) = condition,
           !LampSyncConditionalWrite.namesSameRevision(current.revision, expected) {
            throw LampWebDAVStorage.StorageError.preconditionFailed
        }
        files[path] = nil
        deletes.append(path)
    }

    /// Another device's bundle, written the moment the pass first lists a
    /// module folder: after the pass read the bundle, before it writes.
    private var interloper: Data?
    func writeBundleDuringThePass(_ data: Data) { interloper = data }

    /// What the person does on the device when the pass first lists
    /// `directory`, once: after it gathered, before it acts on its plan.
    private var whileListing: [String: @Sendable () -> Void] = [:]
    func whileListing(_ directory: String, _ action: @escaping @Sendable () -> Void) {
        whileListing[directory] = action
    }

    func list(_ directory: String) -> [LampSyncRemoteEntry] {
        listings.append(directory)
        whileListing.removeValue(forKey: directory.trimmingCharacters(in: CharacterSet(charactersIn: "/")))?()
        if let interloper, !directory.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty {
            self.interloper = nil
            seed(LampSyncSettingsStore.path, interloper)
        }
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        return files.keys.sorted().compactMap { path in
            // A leading combining mark belongs to the file name, even
            // when Swift groups it with the preceding slash.
            guard let name = LampPath.removingPrefix(prefix, from: path),
                  !name.utf8.contains(0x2F), let file = visible(path) else { return nil }
            return LampSyncRemoteEntry(
                path: path, name: name, isDirectory: false,
                revision: file.revision, modifiedAt: nil, size: Int64(file.data.count)
            )
        }
    }
}

struct LibraryServerStorage: ModuleStorage, LampSyncRemoteStore {
    let server: LibraryServer
    var listingDate: Date? = nil

    func isAvailable() async -> Bool { true }
    func list(directory: String) async throws -> [LampSyncRemoteEntry]? { await server.list(directory) }
    func read(path: String) async throws -> LampSyncRemoteFile? { await server.fetch(path) }
    func revision(path: String) async throws -> String? {
        try await server.answerRevision(path)
        return await server.visible(path)?.revision
    }
    func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
        try await server.write(data, to: path, condition: condition)
    }
    func delete(path: String, condition: LampSyncWriteCondition) async throws {
        try await server.delete(path, condition: condition)
    }
    func readModuleSnapshot(type: ModuleType, fileName: String) async throws -> LampSyncRemoteFile {
        let path = "\(directoryName(for: type))/\(fileName)"
        guard let file = await server.fetch(path) else { throw ModuleStorageError.fileNotFound(path) }
        return file
    }
    func readModuleFile(type: ModuleType, fileName: String) async throws -> Data {
        try await readModuleSnapshot(type: type, fileName: fileName).data
    }
    func readFile(path: String) async throws -> Data {
        guard let file = await server.fetch(path) else { throw ModuleStorageError.fileNotFound(path) }
        return file.data
    }
    func listFiles(path: String) async throws -> [StoredFileListing] {
        await server.list(path).map { StoredFileListing(name: $0.name, modificationDate: listingDate) }
    }
    func listModuleFiles(type: ModuleType) async throws -> [ModuleFileInfo] { [] }
    func writeModuleFile(type: ModuleType, fileName: String, data: Data) async throws {
        fatalError("Design B writes go through the conditional store")
    }
    func writeFile(path: String, data: Data) async throws {
        fatalError("Design B writes go through the conditional store")
    }
    func deleteModuleFile(type: ModuleType, fileName: String) async throws {
        fatalError("Design B deletes are conditional reaps")
    }
    func getFileHash(type: ModuleType, fileName: String) async throws -> String? {
        await server.file("\(directoryName(for: type))/\(fileName)")?.revision
    }
    func getModificationDate(type: ModuleType, fileName: String) async throws -> Date? { nil }
    func ensureDirectoryExists(type: ModuleType) async throws {}
    func directoryURL(for type: ModuleType) -> URL? { nil }
    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus { .notAvailable }
}

extension UserModulesFixture {
    /// The old store has no files to send for installed modules. Give the
    /// server their original bytes, then let a real pass adopt them and
    /// publish the editable collections. With no app archive digest shortcut,
    /// this reinstalls every compiled module through the real importer. Use
    /// settled() or make() for tests of the rows copied by hand.
    @MainActor static func agreed(in test: XCTestCase, editableBook: Bool = true) async throws -> (
        store: ModuleDatabase, server: LibraryServer, pass: LibrarySyncPass
    ) {
        var files: [(String, Data)] = []
        let store = try settled(in: test, editableBook: editableBook) { result in
            let path = try LampSyncFolderLayout.modulePath(kind: .init(result.kind), moduleID: result.moduleID)
            files.append((path, try Data(contentsOf: result.outputURL)))
        }
        return try await agree(store, with: files, in: test, sent: [
            "Notes/notes.lamp", "Notes/\(extraNotes).lamp", "Writing/writing.lamp",
            "Highlights/personal-highlights-HEB1.lamp", "Highlights/verbs.lamp", "Highlights/heb1-highlights-2.lamp",
            "NoteMedia/notes/1001001/map.png", "WritingMedia/writing/Café/map.png", "CommentaryMedia/beginnings/map.png",
            "CommentaryMedia/origins/map.png", "BookMedia/guide/map.png"
        ])
    }

    @MainActor static func agreedPersonal(in test: XCTestCase) async throws -> (
        store: ModuleDatabase, server: LibraryServer, pass: LibrarySyncPass
    ) {
        let (store, files) = try await Task.detached { try personal(in: test) }.value
        return try await agree(store, with: files, in: test, sent: [
            "Notes/notes.lamp", "Notes/group.lamp", "Writing/writing.lamp", "Writing/journal.lamp",
            "Highlights/personal-highlights-HEB1.lamp", "Highlights/verbs.lamp", "Highlights/heb1-highlights-2.lamp",
            "Highlights/empty.lamp", "NoteMedia/notes/1001001/map.png", "WritingMedia/writing/Café/map.png"
        ])
    }

    @MainActor private static func agree(
        _ store: ModuleDatabase, with files: [(String, Data)], in test: XCTestCase, sent: [String]
    ) async throws -> (ModuleDatabase, LibraryServer, LibrarySyncPass) {
        let server = LibraryServer()
        await server.seed(LampSyncSettingsStore.path, try LampSyncSettingsBundle().encoded())
        for (path, data) in files { await server.seed(path, data) }
        let suite = "settled-pass-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        test.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let pass = LibrarySyncPass(
            storage: LibraryServerStorage(server: server), source: source, database: store, defaults: defaults
        )
        guard case .synced(_, let seed) = try await pass.run() else {
            throw LibrarySyncError.incomplete(["Expected a migrated library"])
        }
        XCTAssertEqual(seed.broughtDown, files.map { $0.0 }.sorted())
        XCTAssertEqual(seed.sent, sent.sorted())
        XCTAssertEqual(seed.missing, [:])
        XCTAssertEqual(seed.deletedHere, [])
        XCTAssertEqual(seed.deletionsSent, [])
        await server.resetLog()
        return (store, server, pass)
    }
}

@MainActor
final class SettledLibraryPassTests: XCTestCase {
    func testAgreedPersonalPassIsQuiet() async throws {
        let (store, server, pass) = try await UserModulesFixture.agreedPersonal(in: self)
        let reports = try await Task.detached {
            try PersonalConversionPreflight.read(store, source: UserModulesFixture.source)
        }.value
        XCTAssertEqual(reports.map(\.kind), [.highlights, .notes, .devotional])
        XCTAssertEqual(reports.map { $0.modules.reduce(0) { $0 + $1.items } }, [6, 4, 4])
        XCTAssertEqual(reports.flatMap(\.blockers), [])
        XCTAssertEqual(reports.map(\.needsPass), [0, 0, 0])
        let files = await server.files
        for report in reports {
            for module in report.modules {
                let path = try LampSyncFolderLayout.modulePath(kind: .init(report.kind), moduleID: module.id)
                let remote = try XCTUnwrap(files[path])
                let record = try XCTUnwrap(store.syncFileRecord(source: UserModulesFixture.source, path: path))
                XCTAssertEqual(record.lastRevision, remote.revision, path)
            }
        }

        guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected a synced pass") }
        let writes = await server.attempts
        let fetches = await server.fetches.filter { $0 != LampSyncSettingsStore.path }
        let deletes = await server.deleteAttempts
        XCTAssertEqual(writes, [])
        XCTAssertEqual(fetches, [])
        XCTAssertEqual(deletes, [])
        XCTAssertEqual(report.line, "nothing to do")
    }

    func testMissingQuizIsReportedAndKeptLocally() async throws {
        let (store, server, pass) = try await UserModulesFixture.agreed(in: self)
        let path = "Quizzes/review.lamp"
        try await server.delete(path, condition: .unconditional)
        await server.resetLog()

        guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected a synced pass") }
        XCTAssertEqual(report.missing, [path: .notOnServer])
        XCTAssertTrue(report.line.contains("missing 1: \(path)"))
        XCTAssertNotNil(try store.quizzes.getQuizModule(id: "review"))
    }

    func testFixtureWritingChangesDoNotNotifyTheApp() async throws {
        let store = try UserModulesFixture.empty(in: self)
        let library = PhonePassLibrary(
            storage: LibraryServerStorage(server: LibraryServer()), source: UserModulesFixture.source,
            deviceName: "Phone", database: store
        )
        let id = "study"
        let name = "outline.md"
        let document = try LampWritingWorkspaceLayout.documentPath(writingID: id, name: name)
        let review = try LampSyncFolderLayout.writingReviewPath(writingID: id, document: name)
        let body = Data("Notes, kept.".utf8)
        let text = store.documentsURL.appendingPathComponent("body.md")
        let marks = store.documentsURL.appendingPathComponent("marks.json")
        try body.write(to: text)
        var record = LampWritingReview(writingID: id, document: name)
            .markingAssistantChange(from: "Notes.", to: "Notes, kept.")
        record.document = name
        try record.encoded().write(to: marks)

        let center = NotificationCenter.default
        let observers = [Notification.Name.writingDocumentsDidChange, .writingReviewsDidChange].map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                XCTFail("Fixture posted \(name)")
            }
        }
        defer { for observer in observers { center.removeObserver(observer) } }
        _ = try await library.install(document, from: text, agreedDigest: nil)
        _ = try await library.install(review, from: marks)
        _ = try await library.reconcile([document: text, review: marks])
        try await library.deleteLocally(document, agreedDigest: LibrarySyncPass.digest(body))
        try await library.deleteLocally(review)
        await library.cleanUp()
    }

    func testFixtureManagerLeavesSettledConflictsAlone() throws {
        let store = try UserModulesFixture.empty(in: self)
        let note = NoteEntry(id: "a", moduleId: "notes", verseId: 1_001_001, content: "Same")
        try store.replacePendingModuleConflicts(
            moduleId: "notes", type: .notes,
            conflicts: [NoteConflict(id: "a", verseId: note.verseId, localEntry: note, cloudEntry: note)],
            key: { $0.id }
        )
        _ = ModuleSyncManager.forPass(in: store)
        XCTAssertTrue(try store.hasPendingModuleConflicts(moduleId: "notes"))
    }

    func testSettledPassIsQuietWhenTheBookIsRegisteredReadOnly() async throws {
        let (store, server, pass) = try await UserModulesFixture.agreed(in: self)
        // A read-only registration holds the same agreed file and picture.
        try store.write { db in
            try db.execute(sql: "UPDATE modules SET is_editable = 0 WHERE id = 'guide'")
        }

        guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected a synced pass") }
        let writes = await server.attempts
        let fetches = await server.fetches.filter { $0 != LampSyncSettingsStore.path }
        let deletes = await server.deleteAttempts
        XCTAssertEqual(report.missing, [:])
        XCTAssertEqual(writes, [])
        XCTAssertEqual(fetches, [])
        XCTAssertEqual(deletes, [])
        XCTAssertEqual(report.line, "nothing to do")
    }

    func testAgreedEditableBookIsNeitherFetchedNorRewrittenOnSuccessivePasses() async throws {
        let (store, server, pass) = try await UserModulesFixture.agreed(in: self)
        let path = "Books/guide.lamp"
        XCTAssertEqual(try store.registry.getModule(id: "guide")?.isEditable, true)
        try store.write { db in
            try db.execute(sql: """
                CREATE TABLE rewritten(section TEXT);
                CREATE TRIGGER observeGuide AFTER INSERT ON book_sections WHEN NEW.module_id = 'guide'
                BEGIN INSERT INTO rewritten VALUES (NEW.id); END;
                """)
        }
        for _ in 0..<2 {
            await server.resetLog()
            guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected a synced pass") }
            let gets = await server.fetches.filter { $0 == path }
            XCTAssertEqual(gets, [])
            XCTAssertFalse(report.fetchedAgain.contains(path))
            XCTAssertEqual(try store.read { try String.fetchAll($0, sql: "SELECT section FROM rewritten") }, [])
        }
    }

    func testSettledPassHoldsTheEditableBookAndItsPicture() async throws {
        let (store, server, pass) = try await UserModulesFixture.agreed(in: self)
        let source = UserModulesFixture.source
        let guide = "Books/guide.lamp"
        XCTAssertEqual(try store.registry.getModule(id: "guide")?.isEditable, true)
        XCTAssertFalse(LibrarySyncPass.hasStoredWork(librarySource: source, database: store))
        let records = try store.libraryRecords(source: source)
        for path in [
            guide, "Quizzes/review.lamp", "Quizzes/practice.lamp", "Plans/start.lamp",
            "Dictionaries/roots.lamp", "Dictionaries/terms.lamp", "Commentaries/beginnings.lamp",
            "Commentaries/origins.lamp", "Translations/HEB1.lamp", "Notes/notes.lamp", "Writing/writing.lamp",
            "Notes/\(UserModulesFixture.extraNotes).lamp", "Highlights/verbs.lamp"
        ] {
            let file = await server.file(path)
            let agreed = try XCTUnwrap(file, path)
            let record = try XCTUnwrap(records.record(path, in: source), path)
            XCTAssertEqual(record.installedRevision, agreed.revision, path)
            XCTAssertEqual(record.uploadedDigest, LibrarySyncPass.digest(agreed.data), path)
            XCTAssertNil(record.pendingRevision, path)
        }
        let other = try store.syncFileRecord(source: UserModulesFixture.otherSource, path: "Quizzes/review.lamp")
        XCTAssertEqual(other?.lastRevision, "other-q")

        XCTAssertNotNil(records.record("BookMedia/guide/map.png", in: source))
        guard case .synced(_, let report) = try await pass.run() else { return XCTFail("Expected a synced pass") }
        let writes = await server.attempts
        let fetches = await server.fetches.filter { $0 != LampSyncSettingsStore.path }
        let deletes = await server.deleteAttempts
        XCTAssertEqual(report.missing, [:])
        XCTAssertEqual(writes, [])
        XCTAssertEqual(deletes, [])
        XCTAssertEqual(fetches, [])
        XCTAssertEqual(report.broughtDown, [])
        XCTAssertEqual(report.fetchedAgain, [])
        XCTAssertEqual(report.line, "nothing to do")
    }
}

@MainActor
final class LibrarySyncPassTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private var server: LibraryServer!
    private var storage: LibraryServerStorage!
    private var moduleId: String!
    private var source: String!

    private var notesPath: String { "Notes/\(moduleId!).lamp" }

    override func setUp() async throws {
        server = LibraryServer()
        storage = LibraryServerStorage(server: server)
        moduleId = "library-pass-\(UUID().uuidString)"
        source = "webdav:https://library-\(UUID().uuidString).test/LampBible|someone"
    }

    override func tearDown() async throws {
        try? DevotionalMediaStorage.notes.deleteAllMedia(moduleId: moduleId)
        try? database.deleteAllEntriesForModule(moduleId: moduleId)
        try? database.deleteModule(id: moduleId)
        try? database.clearPendingModulePublication(moduleId: moduleId)
        try? database.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ?", arguments: [source])
            try db.execute(sql: "DELETE FROM sync_pending_manifest_changes WHERE source = ?", arguments: [source])
            try db.execute(sql: "DELETE FROM personal_sync_ledger")
        }
    }

    private func pass() -> LibrarySyncPass {
        var pass = LibrarySyncPass(storage: storage, source: source)
        pass.patience = .immediate
        return pass
    }

    // MARK: - Review marks

    /// A writing's review marks with one mark in them, kept in the phone's store.
    private func keepReview(for writingID: String) throws {
        let review = LampWritingReview(writingID: writingID)
            .markingAssistantChange(from: "Grace abounds.", to: "Grace abounds all the more.")
        XCTAssertFalse(review.isEmpty)
        try LibrarySyncPass.reviewStore.save(review)
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: writingID) }
    }

    func testAWritingsReviewMarksGoUpAndAQuietPassFollows() async throws {
        let writingID = "review-\(UUID().uuidString)"
        try keepReview(for: writingID)
        let path = try LampSyncFolderLayout.writingReviewPath(writingID: writingID)

        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }

        let uploaded = await server.file(path)
        XCTAssertNotNil(uploaded, "the marks went up")
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true)
        let before = await server.writes.count
        _ = try await pass().run()
        let after = await server.writes.count
        XCTAssertEqual(after, before, "nothing new to send")
        XCTAssertFalse(LibrarySyncPass.hasUnsentReviews(source: source), "sent, so nothing waits")

        // A clear here waits to go up, and says so, so a pass is started.
        try LibrarySyncPass.reviewStore.update(writingID: writingID) { $0.clearingAll() }
        XCTAssertTrue(LibrarySyncPass.hasUnsentReviews(source: source))
    }

    /// What the assistant's sheet waits on: a writing whose collection, or a
    /// picture of its own, isn't at this server as it's held here, until a
    /// pass sends it. Another server hasn't had it, whatever this one has.
    func testAWritingWaitsToGoUpUntilItAndItsPicturesAreSent() async throws {
        let writingID = UUID().uuidString
        try database.saveModule(Module(
            id: moduleId, type: .devotional, name: "Writings", filePath: "\(moduleId!).lamp", isEditable: true
        ))
        func save(_ text: String, at revision: Int) throws {
            try database.saveDevotionalEntry(DevotionalEntry(
                from: Devotional(
                    meta: DevotionalMeta(id: writingID, title: "Waiting", created: 100, lastModified: revision),
                    markdownContent: text
                ),
                moduleId: moduleId
            ))
        }
        try save("Grace abounds.", at: 200)
        XCTAssertTrue(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleId, source: source), "never sent")

        _ = try await pass().run()
        XCTAssertFalse(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleId, source: source))
        XCTAssertTrue(LibrarySyncPass.hasUnsentWriting(
            writingID, inModule: moduleId, source: "webdav:https://elsewhere-\(UUID().uuidString).test/LampBible|someone"
        ), "sent to this server only")

        try save("Grace abounds all the more.", at: 300)
        XCTAssertTrue(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleId, source: source), "edited since")
        _ = try await pass().run()
        XCTAssertFalse(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleId, source: source))

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = documents.appendingPathComponent(
            "\(LampSyncFolderLayout.devotionalMediaDirectory)/\(moduleId!)", isDirectory: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let own = folder.appendingPathComponent(writingID, isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try Data("a picture".utf8).write(to: own.appendingPathComponent("picture.png"))
        XCTAssertTrue(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleId, source: source), "its picture isn't up")
        _ = try await pass().run()
        XCTAssertFalse(LibrarySyncPass.hasUnsentWriting(writingID, inModule: moduleId, source: source))
    }

    // MARK: - A writing's documents

    /// A writing's documents, kept in the phone's store; removed after.
    private func keepDocument(_ text: String, named name: String, for writingID: String) throws {
        let store = LibrarySyncPass.documentStore
        addTeardownBlock { try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID)) }
        let held = try store.documents(writingID: writingID).first { $0.name == name }?.data
        XCTAssertTrue(try store.write(Data(text.utf8), writingID: writingID, name: name, replacing: held))
    }

    private func documents(of writingID: String) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try LibrarySyncPass.documentStore.documents(writingID: writingID)
            .map { ($0.name, try XCTUnwrap($0.text)) })
    }

    /// Another device's write of a document, as its pass would make it.
    private func publishDocumentElsewhere(_ path: String, _ text: String) async throws {
        let previous = await server.file(path)?.revision
        let revision = await server.seed(path, Data(text.utf8))
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: previous, at: ModuleDatabase.nowMilliseconds()
            )
        }
    }

    private func deleteDocumentElsewhere(_ path: String) async throws {
        let revision = await server.file(path)?.revision
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(path, at: ModuleDatabase.nowMilliseconds(), revision: revision)
        }
    }

    func testAWritingsDocumentGoesUpAndAnotherDevicesEditComesDown() async throws {
        let writingID = UUID().uuidString
        try keepDocument("# Outline\n\n1. Grace", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")

        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }
        let uploaded = await server.file(path)
        XCTAssertEqual(uploaded.map { String(decoding: $0.data, as: UTF8.self) }, "# Outline\n\n1. Grace")
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true)
        XCTAssertFalse(LibrarySyncPass.hasUnsentDocuments(source: source), "sent, so nothing waits")

        try await publishDocumentElsewhere(path, "# Outline\n\n1. Grace\n2. Peace")
        _ = try await pass().run()
        XCTAssertEqual(try documents(of: writingID), ["outline.md": "# Outline\n\n1. Grace\n2. Peace"],
                       "taken, with nothing kept beside it: it wasn't edited here")
    }

    /// Edited here and elsewhere between passes: the server's copy keeps the
    /// name, and this device's edits are kept beside it, named for this
    /// device, and go up as a document of their own.
    func testADocumentEditedHereAndElsewhereKeepsBothEdits() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Notes.", named: "notes.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "notes.md")
        _ = try await pass().run()

        try keepDocument("Notes, edited on the phone.", named: "notes.md", for: writingID)
        try await publishDocumentElsewhere(path, "Notes, edited on the Mac.")
        _ = try await pass().run()

        let held = try documents(of: writingID)
        XCTAssertEqual(held["notes.md"], "Notes, edited on the Mac.")
        let copies = held.filter { LampWritingWorkspaceLayout.isKeptCopy($0.key) }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(copies.first?.value, "Notes, edited on the phone.")
        XCTAssertEqual(copies.first.map { $0.key.hasPrefix("notes (edits from ") }, true, "named for this device")

        _ = try await pass().run()
        let copyPath = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: XCTUnwrap(copies.first?.key))
        let sent = await server.file(copyPath)
        XCTAssertEqual(sent.map { String(decoding: $0.data, as: UTF8.self) }, "Notes, edited on the phone.")
    }

    /// Deleted elsewhere: removed here, unless edited here since this device
    /// last agreed with the server, when the edit is kept as a copy.
    func testADocumentDeletedElsewhereIsRemovedUnlessEditedHere() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Sources.", named: "sources.md", for: writingID)
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let sources = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "sources.md")
        let outline = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()

        try keepDocument("Outline, edited on the phone.", named: "outline.md", for: writingID)
        try await deleteDocumentElsewhere(sources)
        try await deleteDocumentElsewhere(outline)
        _ = try await pass().run()

        let held = try documents(of: writingID)
        XCTAssertNil(held["sources.md"], "unedited here, so removed")
        XCTAssertNil(held["outline.md"], "the deleted name is gone")
        XCTAssertEqual(held.filter { LampWritingWorkspaceLayout.isKeptCopy($0.key) }.map(\.value),
                       ["Outline, edited on the phone."], "the edit the deletion never saw is kept")
    }

    func testADocumentDeletedHereIsDeletedEverywhere() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()

        XCTAssertNil(try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
        ), "deleted as seen, so nothing is kept")
        _ = try await pass().run()

        XCTAssertEqual(try documents(of: writingID), [:])
        let written = try await bundle()
        XCTAssertNotEqual(written.manifest.entry(at: path)?.isMember, true, "deleted in the library")
    }

    /// A deletion made here whose file the server kept, its removal cut off,
    /// has it removed by a later pass: core asks about a young deletion's
    /// file though the phone keeps no record of it once the deletion is
    /// queued.
    func testADocumentDeletedHereWhoseRemovalFailedIsRemovedNextPass() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()

        _ = try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
        )
        await server.failNextDelete(of: path)
        _ = try? await pass().run()
        let attempts = await server.deleteAttempts
        XCTAssertTrue(attempts.contains(path), "a refused delete is still a request")
        let kept = await server.file(path)
        XCTAssertNotNil(kept, "the removal was cut off")
        let deleted = try await bundle()
        XCTAssertNotEqual(deleted.manifest.entry(at: path)?.isMember, true, "deleted in the library")

        _ = try await pass().run()
        let removed = await server.file(path)
        XCTAssertNil(removed, "removed by the next pass")
        XCTAssertEqual(try documents(of: writingID), [:])
    }

    /// Deleted here while its own upload was sent, first or an edit: the
    /// deletion saw that upload, and isn't outlived by it.
    func testADocumentDeletedWhileItsUploadIsSentStaysDeleted() async throws {
        for edited in [false, true] {
            let writingID = UUID().uuidString
            try keepDocument("Outline.", named: "outline.md", for: writingID)
            let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
            if edited {
                _ = try await pass().run()
                try await Task.sleep(for: .milliseconds(20))
                try keepDocument("Outline, edited.", named: "outline.md", for: writingID)
            }
            let source = source!, seen = Data((edited ? "Outline, edited." : "Outline.").utf8)
            await server.whileWriting(path) {
                _ = try? LibrarySyncPass.deleteDocument(
                    writingID: writingID, name: "outline.md", seen: seen, source: source, device: "iPhone"
                )
            }
            _ = try await pass().run()
            _ = try await pass().run()

            XCTAssertEqual(try documents(of: writingID), [:], "still deleted here (edited: \(edited))")
            let written = try await bundle()
            XCTAssertNotEqual(written.manifest.entry(at: path)?.isMember, true, "deleted in the library (edited: \(edited))")
            let left = await server.file(path)
            XCTAssertNil(left, "removed from the server (edited: \(edited))")
        }
    }

    /// Deleted while its upload was sent, then made again under its name
    /// before the deletion went up, while that pass still ran or after it:
    /// the new file is the writer's, and goes up over the deletion. Made
    /// during the pass it's older than the upload the deletion is dated
    /// after, so only being held keeps it.
    func testADocumentMadeAgainBeforeItsDeletionWentUpGoesUp() async throws {
        for duringThePass in [false, true] {
            let writingID = UUID().uuidString
            try keepDocument("Outline.", named: "outline.md", for: writingID)
            let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
            let source = source!
            await server.whileWriting(path) {
                _ = try? LibrarySyncPass.deleteDocument(
                    writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
                )
                if duringThePass {
                    _ = try? LibrarySyncPass.documentStore.write(
                        Data("A new outline.".utf8), writingID: writingID, name: "outline.md", replacing: nil
                    )
                }
            }
            _ = try await pass().run()
            if !duringThePass {
                try await Task.sleep(for: .milliseconds(20))
                try keepDocument("A new outline.", named: "outline.md", for: writingID)
            }
            _ = try await pass().run()
            _ = try await pass().run()

            XCTAssertEqual(
                try documents(of: writingID), ["outline.md": "A new outline."],
                "kept under its name (during the pass: \(duringThePass))"
            )
            let written = try await bundle()
            XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true, "during the pass: \(duringThePass)")
            let sent = await server.file(path)
            XCTAssertEqual(
                sent.map { String(decoding: $0.data, as: UTF8.self) }, "A new outline.", "during the pass: \(duringThePass)"
            )
        }
    }

    /// Deleted here while another device's edit came down, before that
    /// device's manifest named it: the edit was never seen here, so the
    /// deletion isn't dated after it, and it outlives the deletion.
    func testAnEditDeletedHereWhileItCameDownOutlivesTheDeletion() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()
        let first = await server.file(path)?.revision

        let edit = await server.seed(path, Data("Outline, edited on the Mac.".utf8))
        let source = source!
        await server.whileFetching(path) {
            _ = try? LibrarySyncPass.deleteDocument(
                writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
            )
        }
        _ = try await pass().run()
        XCTAssertEqual(try documents(of: writingID), [:], "deleted while the edit came down, and not taken in")
        try await Task.sleep(for: .milliseconds(20))
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: edit, replacing: first, at: ModuleDatabase.nowMilliseconds()
            )
        }
        _ = try await pass().run()
        _ = try await pass().run()

        let kept = await server.file(path)
        XCTAssertEqual(kept.map { String(decoding: $0.data, as: UTF8.self) }, "Outline, edited on the Mac.")
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true, "the edit outlives the deletion")
        XCTAssertEqual(try documents(of: writingID), ["outline.md": "Outline, edited on the Mac."])
    }

    /// Deleted during its upload, deleted on another device too, then made
    /// again here with the same bytes before the deletion went up: made
    /// after the other device's deletion, it outlives it.
    func testADocumentMadeAgainWithTheSameBytesOutlivesAnEarlierDeletionElsewhere() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        let source = source!
        await server.whileWriting(path) {
            _ = try? LibrarySyncPass.deleteDocument(
                writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
            )
        }
        _ = try await pass().run()
        try await deleteDocumentElsewhere(path)
        try await Task.sleep(for: .milliseconds(20))
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        _ = try await pass().run()
        _ = try await pass().run()

        XCTAssertEqual(try documents(of: writingID), ["outline.md": "Outline."], "kept under its name")
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true, "goes up over both deletions")
        let sent = await server.file(path)
        XCTAssertEqual(sent.map { String(decoding: $0.data, as: UTF8.self) }, "Outline.")
    }

    /// Deleted between passes and made again before the deletion went up,
    /// with new text: it goes up over the copy the deletion took, under its
    /// name, with nothing kept beside it, since no other device edited it.
    func testADocumentMadeAgainBeforeItsDeletionWentUpReplacesTheCopyItDeleted() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()
        try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
        )
        try await Task.sleep(for: .milliseconds(20))
        try keepDocument("A new outline.", named: "outline.md", for: writingID)
        _ = try await pass().run()
        _ = try await pass().run()

        XCTAssertEqual(try documents(of: writingID), ["outline.md": "A new outline."], "under its name, alone")
        let sent = await server.file(path)
        XCTAssertEqual(sent.map { String(decoding: $0.data, as: UTF8.self) }, "A new outline.")
    }

    /// Deleted during its upload, made again with the same bytes, and edited
    /// on another device before the next pass: the re-creation is the
    /// writer's, so it's kept beside the other device's edit, not replaced.
    func testADocumentMadeAgainWithTheSameBytesIsKeptBesideAnEditElsewhere() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        let source = source!
        await server.whileWriting(path) {
            _ = try? LibrarySyncPass.deleteDocument(
                writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
            )
        }
        _ = try await pass().run()
        try await Task.sleep(for: .milliseconds(20))
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        try await publishDocumentElsewhere(path, "Outline, edited on the Mac.")
        _ = try await pass().run()
        _ = try await pass().run()

        let held = try documents(of: writingID)
        XCTAssertEqual(held["outline.md"], "Outline, edited on the Mac.", "the server's copy keeps the name")
        XCTAssertEqual(held.count, 2, "and the re-creation is kept beside it: \(held)")
        XCTAssertTrue(held.contains { $0.key != "outline.md" && $0.value == "Outline." })
    }

    /// Deleted during its upload, then its removal from the server cut
    /// off: the record kept to date the deletion goes with it, so the file
    /// isn't reported as kept here against a deletion elsewhere, and a later
    /// pass still removes the file.
    func testADocumentsKeptRecordGoesWithItsDeletionThoughTheRemovalFailed() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        let source = source!
        await server.whileWriting(path) {
            _ = try? LibrarySyncPass.deleteDocument(
                writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
            )
        }
        _ = try await pass().run()
        XCTAssertNotNil(try database.libraryRecords(source: source).record(path, in: source), "kept to date the deletion")

        await server.failNextDelete(of: path)
        _ = try? await pass().run()
        XCTAssertNil(try database.pendingManifestDeletions(source: source)[path], "carried")
        XCTAssertNil(try database.libraryRecords(source: source).record(path, in: source), "and its record with it")

        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("expected a synced pass") }
        XCTAssertFalse(report.deletionsNotCarriedOut.contains(path), "not reported as kept here")
        let left = await server.file(path)
        XCTAssertNil(left, "removed by a later pass")
    }

    /// Made again under a name deleted here, then deleted again while
    /// another device's edit of it comes down: the second deletion is the
    /// writer's latest word, not the one the re-creation undid, and the
    /// download doesn't bring the file back.
    func testADocumentMadeAgainAndDeletedAgainWhileItComesDownStaysDeleted() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        let source = source!
        await server.whileWriting(path) {
            _ = try? LibrarySyncPass.deleteDocument(
                writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
            )
        }
        _ = try await pass().run()
        try await Task.sleep(for: .milliseconds(20))
        try keepDocument("A new outline.", named: "outline.md", for: writingID)
        try await publishDocumentElsewhere(path, "Outline, edited on the Mac.")
        await server.whileFetching(path) {
            _ = try? LibrarySyncPass.deleteDocument(
                writingID: writingID, name: "outline.md", seen: Data("A new outline.".utf8), source: source, device: "iPhone"
            )
        }
        _ = try await pass().run()
        XCTAssertEqual(try documents(of: writingID), [:], "not brought back by the download")
        _ = try await pass().run()
        XCTAssertEqual(try documents(of: writingID), [:], "and the second deletion isn't undone")
    }

    /// A deletion queued again for a path already tombstoned, as a pass
    /// that stopped before clearing its queue leaves it, whose file can't be
    /// asked about: the pass leaves it out, and it waits for the next pass
    /// rather than being dropped.
    func testADeletionWhoseFileCouldNotBeAskedAboutWaitsForTheNextPass() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()
        _ = try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
        )
        _ = try await pass().run()
        try database.recordSyncLocalDeletion(source: source, path: path)

        await server.failNextRevision(of: path)
        _ = try? await pass().run()
        XCTAssertNotNil(try database.pendingManifestDeletions(source: source)[path], "left for the next pass")

        _ = try await pass().run()
        XCTAssertNil(try database.pendingManifestDeletions(source: source)[path], "settled once asked")
        XCTAssertEqual(try documents(of: writingID), [:])
    }

    /// Deleted here, during its upload or between passes, then made again
    /// with the same bytes, which sends nothing, and only then a deletion
    /// made elsewhere before the re-creation arrives: the re-creation is
    /// still newer, and outlives it.
    func testADocumentMadeAgainWithTheSameBytesOutlivesADeletionElsewhereArrivingLater() async throws {
        for duringItsUpload in [true, false] {
            let writingID = UUID().uuidString
            try keepDocument("Outline.", named: "outline.md", for: writingID)
            let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
            let source = source!
            let delete: @Sendable () -> Void = {
                _ = try? LibrarySyncPass.deleteDocument(
                    writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
                )
            }
            if duringItsUpload { await server.whileWriting(path, delete) }
            _ = try await pass().run()
            if !duringItsUpload { delete() }
            try await Task.sleep(for: .milliseconds(20))
            let deletedElsewhereAt = ModuleDatabase.nowMilliseconds()
            try await Task.sleep(for: .milliseconds(20))
            try keepDocument("Outline.", named: "outline.md", for: writingID)
            _ = try await pass().run()

            let revision = await server.file(path)?.revision
            _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
                bundle.manifest = try bundle.manifest.removing(path, at: deletedElsewhereAt, revision: revision)
            }
            _ = try await pass().run()
            _ = try await pass().run()

            let during = "during its upload: \(duringItsUpload)"
            XCTAssertEqual(try documents(of: writingID), ["outline.md": "Outline."], "kept under its name (\(during))")
            let written = try await bundle()
            XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true, "goes up over the deletion (\(during))")
            let sent = await server.file(path)
            XCTAssertEqual(sent.map { String(decoding: $0.data, as: UTF8.self) }, "Outline.", during)
        }
    }

    /// A document the server took but hasn't shown back yet is settled by a
    /// later pass, as a collection is, and not refused as another device's.
    func testADocumentUploadTheServerHasNotShownBackIsSettledNextPass() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await LampSyncSettingsStore.readOrClaim(from: storage)
        await server.behaveLikeASynology(lagging: true)
        _ = try? await pass().run()
        await server.catchUp()

        _ = try await pass().run()
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true)
        let writes = await server.writes.count
        _ = try await pass().run()
        let after = await server.writes.count
        XCTAssertEqual(after, writes, "settled: nothing left to send")
    }

    /// A file made again under a name deleted earlier is the writer's new
    /// file: it goes up over the deletion, not taken by it.
    func testADocumentMadeAgainUnderADeletedNameGoesUp() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()
        try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: Data("Outline.".utf8), source: source, device: "iPhone"
        )
        _ = try await pass().run()

        try await Task.sleep(for: .milliseconds(20))
        try keepDocument("A new outline.", named: "outline.md", for: writingID)
        _ = try await pass().run()

        XCTAssertEqual(try documents(of: writingID), ["outline.md": "A new outline."], "kept under its name")
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true)
        let sent = await server.file(path)
        XCTAssertEqual(sent.map { String(decoding: $0.data, as: UTF8.self) }, "A new outline.")
    }

    /// A deleted writing's documents go with it everywhere, as its marks do.
    func testADeletedWritingsDocumentsAreSweptAndDeletedEverywhere() async throws {
        let writingID = UUID().uuidString
        try keepDocument("Outline.", named: "outline.md", for: writingID)
        let path = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        _ = try await pass().run()

        try database.write { db in
            try db.execute(
                sql: "INSERT INTO personal_sync_ledger (kind, item_key, present_since, deleted_at) VALUES (?, ?, ?, ?)",
                arguments: ["devotional", writingID, 1, Int64(Date().timeIntervalSince1970 * 1_000)]
            )
        }
        _ = try await pass().run()

        XCTAssertEqual(try documents(of: writingID), [:], "swept here")
        let written = try await bundle()
        XCTAssertNotEqual(written.manifest.entry(at: path)?.isMember, true, "deleted in the library")
    }

    /// A deleted writing's marks go with it: swept here and recorded as a
    /// deletion, so the other devices remove theirs.
    func testADeletedWritingsReviewMarksAreSweptAndDeletedEverywhere() async throws {
        let writingID = "review-\(UUID().uuidString)"
        try keepReview(for: writingID)
        let path = try LampSyncFolderLayout.writingReviewPath(writingID: writingID)
        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }

        try database.write { db in
            try db.execute(
                sql: "INSERT INTO personal_sync_ledger (kind, item_key, present_since, deleted_at) VALUES (?, ?, ?, ?)",
                arguments: ["devotional", writingID, 1, Int64(Date().timeIntervalSince1970 * 1_000)]
            )
        }
        _ = try await pass().run()

        XCTAssertEqual(try LibrarySyncPass.reviewStore.writingIDs().contains(writingID), false, "swept here")
        let written = try await bundle()
        XCTAssertNotEqual(written.manifest.entry(at: path)?.isMember, true, "deleted in the library")
    }

    // MARK: - A document's review marks

    /// A document's marks beside its writing's, in the phone's store.
    private func keepDocumentReview(for writingID: String, document: String) throws -> LampWritingReview {
        var review = LampWritingReview(writingID: writingID, document: document)
            .markingAssistantChange(from: "Outline.", to: "Outline, in three parts.")
        review.document = document
        XCTAssertFalse(review.isEmpty)
        try LibrarySyncPass.reviewStore.save(review)
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: writingID, document: document) }
        return review
    }

    private func publishFromElsewhere(_ path: String, _ data: Data) async throws {
        let previous = await server.file(path)?.revision
        let revision = await server.seed(path, data)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: previous, at: ModuleDatabase.nowMilliseconds()
            )
        }
    }

    /// Each document's marks go up at a path of their own, and the writing's
    /// own path isn't written for them.
    func testADocumentsReviewMarksGoUpAtTheirOwnPath() async throws {
        let writingID = "review-\(UUID().uuidString)"
        _ = try keepDocumentReview(for: writingID, document: "outline.md")
        let path = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "outline.md")

        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }

        let uploaded = await server.file(path)
        XCTAssertNotNil(uploaded)
        let prose = await server.file(try LampSyncFolderLayout.writingReviewPath(writingID: writingID))
        XCTAssertNil(prose, "the writing's own marks aren't these")
        XCTAssertFalse(LibrarySyncPass.hasUnsentReviews(source: source))
    }

    /// A document's marks from another device are taken into that
    /// document's record, never the writing's own.
    func testADocumentsReviewMarksFromElsewhereAreTheDocuments() async throws {
        let writingID = "review-\(UUID().uuidString)"
        try keepReview(for: writingID)
        let prose = try LibrarySyncPass.reviewStore.review(writingID: writingID)
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: writingID, document: "notes.md") }
        var theirs = LampWritingReview(writingID: writingID, document: "notes.md")
            .markingAssistantChange(from: "Notes.", to: "Notes, kept.")
        theirs.document = "notes.md"
        let path = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "notes.md")
        try await publishFromElsewhere(path, try theirs.encoded())

        _ = try await pass().run()

        XCTAssertEqual(try LibrarySyncPass.reviewStore.review(writingID: writingID, document: "notes.md").marks, theirs.marks)
        XCTAssertEqual(try LibrarySyncPass.reviewStore.review(writingID: writingID), prose, "the writing's own untouched")
    }

    /// A record arriving at a document's path that says it's another's is
    /// not taken in anywhere.
    func testAReviewPathIsTheRecordsOwnOrNothing() throws {
        let path = try LampSyncFolderLayout.writingReviewPath(writingID: "w", document: "outline.md")
        XCTAssertEqual(LampWritingDocumentReview.place(of: path, record: nil)?.document, "outline.md")
        let prose = try LampSyncFolderLayout.writingReviewPath(writingID: "w")
        XCTAssertNil(try XCTUnwrap(LampWritingDocumentReview.place(of: prose, record: nil)).document)

        // A name too long to keep is a digest, and named by its record.
        let long = String(repeating: "בראשית", count: 20) + ".md"
        let digest = try LampSyncFolderLayout.writingReviewPath(writingID: "w", document: long)
        XCTAssertNil(LampSyncFolderLayout.documentName(fromReviewKey: try XCTUnwrap(
            LampSyncFolderLayout.reviewTarget(ofPath: digest)?.documentKey
        )))
        var record = LampWritingReview(writingID: "w", document: long)
        XCTAssertEqual(LampWritingDocumentReview.place(of: digest, record: record)?.document, long)
        record.document = "other.md"
        XCTAssertNil(LampWritingDocumentReview.place(of: digest, record: record), "a record of another document")
    }

    /// A document's marks deleted on another device go here too, and the
    /// writing's own marks stay.
    func testADocumentsMarksDeletedElsewhereLeaveTheWritingsOwn() async throws {
        let writingID = "review-\(UUID().uuidString)"
        try keepReview(for: writingID)
        _ = try keepDocumentReview(for: writingID, document: "outline.md")
        let path = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "outline.md")
        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }

        let revision = await server.file(path)?.revision
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(path, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision)
        }
        _ = try await pass().run()

        let url = try LibrarySyncPass.reviewStore.url(writingID: writingID, document: "outline.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the document's marks went")
        XCTAssertFalse(try LibrarySyncPass.reviewStore.review(writingID: writingID).isEmpty, "the writing's stayed")
    }

    /// A document the writer deletes here takes its marks with it, and their
    /// deletion reaches the server with the next pass, so no device fetches
    /// them again: those it held, and those another device sent that never
    /// reached it.
    func testADocumentDeletedHereTakesItsMarksEverywhere() async throws {
        let writingID = "review-\(UUID().uuidString)"
        let store = LibrarySyncPass.documentStore
        addTeardownBlock { try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID)) }
        let body = Data("Outline, in three parts.".utf8)
        XCTAssertTrue(try store.write(body, writingID: writingID, name: "outline.md", replacing: nil))
        XCTAssertTrue(try store.write(Data("Notes.".utf8), writingID: writingID, name: "notes.md", replacing: nil))
        _ = try keepDocumentReview(for: writingID, document: "outline.md")
        let outline = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "outline.md")
        let notes = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "notes.md")
        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }
        // Marks for the notes, sent from the Mac and not yet here.
        var theirs = LampWritingReview(writingID: writingID, document: "notes.md")
            .markingAssistantChange(from: "Notes.", to: "Notes, kept.")
        theirs.document = "notes.md"
        try await publishFromElsewhere(notes, try theirs.encoded())

        XCTAssertNil(try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: body, source: source, device: "iPhone"
        ))
        XCTAssertNil(try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "notes.md", seen: Data("Notes.".utf8), source: source, device: "iPhone"
        ))
        let url = try LibrarySyncPass.reviewStore.url(writingID: writingID, document: "outline.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "gone here at once")

        _ = try await pass().run()

        let written = try await bundle()
        XCTAssertNotEqual(written.manifest.entry(at: outline)?.isMember, true, "deleted in the library")
        XCTAssertNotEqual(written.manifest.entry(at: notes)?.isMember, true, "though it never reached this device")
        let fetched = try LibrarySyncPass.reviewStore.url(writingID: writingID, document: "notes.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fetched.path), "and not fetched")
    }

    /// A document written again elsewhere after the writer deleted it here
    /// outlives the deletion, and so do the marks sent with it.
    func testADocumentWrittenAgainElsewhereKeepsItsMarks() async throws {
        let writingID = "review-\(UUID().uuidString)"
        let store = LibrarySyncPass.documentStore
        addTeardownBlock { try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID)) }
        let body = Data("Outline, in three parts.".utf8)
        XCTAssertTrue(try store.write(body, writingID: writingID, name: "outline.md", replacing: nil))
        _ = try keepDocumentReview(for: writingID, document: "outline.md")
        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }
        XCTAssertNil(try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: body, source: source, device: "iPhone"
        ))

        // Written again on the Mac, with a new change marked.
        try await Task.sleep(for: .milliseconds(20))
        let documentPath = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        let again = "Outline, in four parts now."
        try await publishFromElsewhere(documentPath, Data(again.utf8))
        var theirs = LampWritingReview(writingID: writingID, document: "outline.md")
            .markingAssistantChange(from: "Outline, in three parts.", to: again)
        theirs.document = "outline.md"
        let reviewPath = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "outline.md")
        try await publishFromElsewhere(reviewPath, try theirs.encoded())

        _ = try await pass().run()

        XCTAssertEqual(try store.documents(writingID: writingID).map { try XCTUnwrap($0.text) }, [again], "the document outlived it")
        XCTAssertFalse(try LibrarySyncPass.reviewStore.review(writingID: writingID, document: "outline.md").isEmpty,
                       "and its marks")
    }

    /// Written again elsewhere with its marks as they were, the document
    /// outlives the deletion here, and the marks it had come back with it.
    func testADocumentWrittenAgainElsewhereKeepsTheMarksItHad() async throws {
        let writingID = "review-\(UUID().uuidString)"
        let store = LibrarySyncPass.documentStore
        addTeardownBlock { try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID)) }
        let body = Data("Outline, in three parts.".utf8)
        XCTAssertTrue(try store.write(body, writingID: writingID, name: "outline.md", replacing: nil))
        let marks = try keepDocumentReview(for: writingID, document: "outline.md")
        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }
        XCTAssertNil(try LibrarySyncPass.deleteDocument(
            writingID: writingID, name: "outline.md", seen: body, source: source, device: "iPhone"
        ))

        try await Task.sleep(for: .milliseconds(20))
        let documentPath = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        try await publishFromElsewhere(documentPath, Data("Outline, in three parts. And a fourth.".utf8))

        _ = try await pass().run()

        XCTAssertEqual(try store.documents(writingID: writingID).count, 1, "the document outlived it")
        XCTAssertEqual(try LibrarySyncPass.reviewStore.review(writingID: writingID, document: "outline.md").marks,
                       marks.marks, "and the marks it had")
        let reviewPath = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "outline.md")
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: reviewPath)?.isMember, true, "kept in the library")
    }

    /// Marks left in the library for a document deleted there are swept,
    /// though this device never held the document.
    func testMarksOfADocumentDeletedInTheLibraryAreSwept() async throws {
        let writingID = "review-\(UUID().uuidString)"
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: writingID, document: "outline.md") }
        let documentPath = try LampWritingWorkspaceLayout.documentPath(writingID: writingID, name: "outline.md")
        try await publishFromElsewhere(documentPath, Data("Outline, in three parts.".utf8))
        var theirs = LampWritingReview(writingID: writingID, document: "outline.md")
            .markingAssistantChange(from: "Outline.", to: "Outline, in three parts.")
        theirs.document = "outline.md"
        let reviewPath = try LampSyncFolderLayout.writingReviewPath(writingID: writingID, document: "outline.md")
        try await publishFromElsewhere(reviewPath, try theirs.encoded())
        let revision = await server.file(documentPath)?.revision
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(documentPath, at: ModuleDatabase.nowMilliseconds(), revision: revision)
        }

        _ = try await pass().run()

        let url = try LibrarySyncPass.reviewStore.url(writingID: writingID, document: "outline.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "not kept here")
        let written = try await bundle()
        XCTAssertNotEqual(written.manifest.entry(at: reviewPath)?.isMember, true, "nor in the library")
    }

    private func saveNotesModule(notes: [String]) throws {
        try database.saveModule(Module(
            id: moduleId, type: .notes, name: "My Notes",
            filePath: "\(moduleId!).lamp", isEditable: true
        ))
        for (offset, id) in notes.enumerated() {
            try database.saveImportedNoteEntry(NoteEntry(
                id: id, moduleId: moduleId, verseId: 43_001_001 + offset,
                title: nil, content: "Note \(id)", verseRefs: nil,
                lastModified: 1_788_132_249, footnotes: nil
            ))
        }
    }

    private func storedNoteIDs() throws -> [String] {
        try database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM note_entries WHERE module_id = ? ORDER BY id", arguments: [moduleId])
        }
    }

    private func bundle() async throws -> LampSyncSettingsBundle {
        let stored = await server.file(LampSyncSettingsStore.path)
        let file = try XCTUnwrap(stored)
        return try LampSyncSettingsBundle.decode(file.data)
    }

    /// A Mac's archive, as an unmoved library holds it.
    private func macArchive() throws -> Data {
        try LampSyncArchive(entries: [])
            .replacingEntry(at: "Modules/Translations/KJV.lamp", with: Data("module".utf8))
            .compressedData()
    }

    /// The revision the phone last imported, while that archive is still
    /// there: nothing has moved. Who kept it is judged once for that
    /// revision, and later passes neither read it nor judge it again.
    func testTheArchiveLastImportedIsNotReadAgain() async throws {
        let revision = await server.seed(LampSyncSettingsStore.path, try macArchive())

        let outcome = try await pass().run(knownArchiveRevision: revision)
        let judged = await server.fetches.filter { $0 == LampSyncSettingsStore.path }.count
        let again = try await pass().run(knownArchiveRevision: revision)

        XCTAssertEqual(outcome, .notMigrated(archiveRevision: revision))
        XCTAssertEqual(again, .notMigrated(archiveRevision: revision))
        let later = await server.fetches.filter { $0 == LampSyncSettingsStore.path }.count
        XCTAssertEqual(later, judged, "read again once judged")
    }

    /// Once the Mac has moved the library the bundle stands where the archive
    /// was, and the archive revision this phone remembers names nothing there.
    func testABundleWhereTheImportedArchiveWasIsSynced() async throws {
        let archived = await server.seed(
            LampSyncSettingsStore.path, try LampSyncArchive(entries: []).compressedData()
        )
        await server.seed(LampSyncSettingsStore.path, try LampSyncSettingsBundle().encoded())

        let outcome = try await pass().run(knownArchiveRevision: archived)

        guard case .synced = outcome else { return XCTFail("expected a synced pass, got \(outcome)") }
    }

    func testAnArchiveAtThePathMeansTheMacHasNotMigrated() async throws {
        let revision = await server.seed(LampSyncSettingsStore.path, try macArchive())
        let outcome = try await pass().run()
        XCTAssertEqual(outcome, .notMigrated(archiveRevision: revision))
        let writes = await server.writes
        XCTAssertEqual(writes, [], "the phone never migrates")
    }

    func testAFreshServerGetsABundleAndThisDevicesNotesAndThenAQuietPass() async throws {
        try saveNotesModule(notes: ["a", "b"])

        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }

        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: notesPath)?.isMember, true)
        let uploaded = await server.file(notesPath)
        XCTAssertNotNil(uploaded)
        XCTAssertEqual(written.manifest.entry(at: notesPath)?.revision, uploaded?.revision)

        let before = await server.writes.count
        _ = try await pass().run()
        let after = await server.writes.count
        XCTAssertEqual(after, before, "nothing changed, so nothing is written")
    }

    /// A file replaced by hand on the server touches no bundle, so the poll
    /// compares the folders' listing with this device's records, which must
    /// name each file it holds by the revision a listing reports.
    func testAFileReplacedByHandIsWhatTheListingProbeFinds() async throws {
        try saveNotesModule(notes: ["a"])
        guard case .synced = try await pass().run() else { return XCTFail("expected a synced pass") }
        let recorded = try database.libraryRecords(source: source).listedRevisions(in: source)

        let quiet = try await LampSyncFilePlan.listing(in: storage, recorded: recorded)
        await server.seed(notesPath, Data("replaced by hand".utf8))
        let replaced = try await LampSyncFilePlan.listing(in: storage, recorded: recorded)

        XCTAssertEqual(LampSyncFilePlan.remoteChanges(listing: quiet, recorded: recorded), [])
        XCTAssertEqual(LampSyncFilePlan.remoteChanges(listing: replaced, recorded: recorded), [notesPath])
    }

    func testANoteAddedElsewhereArrivesAndDoesNotEchoBack() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()

        // Another device adds note "b" and publishes: export it from here, then
        // take it back out without a deletion, as if this device never had it.
        try database.saveImportedNoteEntry(NoteEntry(
            id: "b", moduleId: moduleId, verseId: 43_001_002, title: nil, content: "Note b",
            verseRefs: nil, lastModified: 1_788_132_300, footnotes: nil
        ))
        let module = try XCTUnwrap(database.registry.getModule(id: moduleId))
        let theirs = try ModuleSyncManager.shared.exportNoteModuleToSQLite(module)
        try database.write { db in
            try db.execute(sql: "DELETE FROM note_entries WHERE id = 'b' AND module_id = ?", arguments: [moduleId])
            try db.execute(sql: "DELETE FROM personal_sync_ledger WHERE item_key = 'b'")
        }
        let previous = await server.file(notesPath)?.revision
        let revision = await server.seed(notesPath, theirs)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                notesPath, revision: revision, replacing: previous, at: ModuleDatabase.nowMilliseconds()
            )
        }
        let before = await server.writes.filter { $0 == notesPath }.count

        _ = try await pass().run()

        XCTAssertEqual(try storedNoteIDs(), ["a", "b"])
        let after = await server.writes.filter { $0 == notesPath }.count
        XCTAssertEqual(after, before, "a download is not uploaded back")
        let record = try XCTUnwrap(database.syncFileRecord(source: source, path: notesPath))
        XCTAssertEqual(record.lastRevision, revision)
    }

    func testAModuleDeletedElsewhereIsRemovedHere() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()
        let revision = await server.file(notesPath)?.revision
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(
                notesPath, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision
            )
        }

        let outcome = try await pass().run()

        XCTAssertNil(try database.registry.getModule(id: moduleId))
        let reaped = await server.file(notesPath)
        XCTAssertNil(reaped, "the tombstoned copy is reaped")
        guard case .synced(_, let report) = outcome else { return XCTFail("expected a synced pass") }
        XCTAssertEqual(report.deletedHere, [notesPath])
        XCTAssertEqual(report.line, "deleted here 1: \(notesPath)", "a deletion here is said")
    }

    /// A plan made on another device and taken in here, as the Mac's
    /// "Made on the Mac" would be: its path and the revision taken.
    private func takeAPlanMadeElsewhere() async throws -> (path: String, revision: String) {
        let path = "Plans/\(moduleId!).lamp"
        var form = NewPlanForm()
        form.name = "Made on the Mac"
        form.tracks = [PlanFormTrack(passages: "Romans 1–8")]
        form.readingDays = 8
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(moduleId, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(moduleId).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: try form.request().draft(id: moduleId).moduleJSON(),
            sourceFilename: "\(moduleId!).json", destinationURL: url
        )

        _ = try await pass().run()
        let revision = await server.seed(path, try Data(contentsOf: url))
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: nil, at: ModuleDatabase.nowMilliseconds()
            )
        }
        _ = try await pass().run()
        XCTAssertEqual(try database.plans.getPlan(id: moduleId)?.name, "Made on the Mac")
        XCTAssertEqual(try planDayCount(), 8)
        return (path, revision)
    }

    private func planDayCount() throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM plan_days WHERE plan_id = ?", arguments: [moduleId]) ?? 0
        }
    }

    /// A plan keeps its file in its own row rather than in `modules`. Once
    /// taken it is held, so it is not fetched again, and a deletion on
    /// another device takes it and its days away here.
    func testAPlanIsHeldOnceTakenAndGoesWhenDeletedElsewhere() async throws {
        defer { try? database.deletePlan(id: moduleId) }
        let (path, revision) = try await takeAPlanMadeElsewhere()

        let taken = await server.fetches.filter { $0 == path }.count
        let second = try await pass().run()
        let again = await server.fetches.filter { $0 == path }.count
        XCTAssertEqual(again, taken, "a plan held here is not fetched again")
        guard case .synced(_, let report) = second else { return XCTFail("expected a synced pass") }
        XCTAssertEqual(report.fetchedAgain, [], "nor said to be")

        // Unclaimed, as every plan was: fetched again, and the pass says so.
        try database.write { db in
            try db.execute(sql: "UPDATE plans SET file_path = NULL WHERE id = ?", arguments: [moduleId])
        }
        guard case .synced(_, let unclaimed) = try await pass().run() else { return XCTFail("expected a synced pass") }
        XCTAssertEqual(unclaimed.fetchedAgain, [path])
        XCTAssertTrue(unclaimed.line.contains("fetched again, though held here 1: \(path)"))

        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(
                path, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision
            )
        }
        _ = try await pass().run()

        XCTAssertNil(try database.plans.getPlan(id: moduleId))
        XCTAssertEqual(try planDayCount(), 0, "its days go with it")
    }

    /// As a phone meets a plan the Mac deleted: tombstoned, and the file
    /// already reaped from the server, so the pass lists nothing there.
    func testAPlanDeletedAndReapedElsewhereGoesHere() async throws {
        defer { try? database.deletePlan(id: moduleId) }
        let (path, revision) = try await takeAPlanMadeElsewhere()

        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(
                path, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision
            )
        }
        try await server.delete(path, condition: .ifRevision(revision))
        _ = try await pass().run()

        XCTAssertNil(try database.plans.getPlan(id: moduleId))
        XCTAssertEqual(try planDayCount(), 0, "its days go with it")
    }

    /// As a phone meets decks a Mac deleted: named in the bundle's ledger,
    /// whether or not the file has left the server yet.
    func testADeckDeletedElsewhereGoesHere() async throws {
        let decks = PresentationDeckStorage.shared
        func deck(_ title: String) -> LampPresentationDeck {
            var deck = LampPresentationDeck.starter(title: title)
            deck.id = "pass-\(UUID().uuidString.lowercased())"
            return deck
        }
        let reaped = deck("Reaped"), listed = deck("Still listed"), kept = deck("Kept")
        let all = [reaped, listed, kept]
        defer { for deck in all { try? decks.syncedStore.delete(id: deck.id) } }
        func path(_ deck: LampPresentationDeck) -> String {
            "\(LampPresentationDeckPortableLayout.directoryPath)/\(deck.id).lampdeck"
        }
        func held() -> Set<String> {
            Set(decks.entries().map(\.id)).intersection(all.map(\.id))
        }

        _ = try await pass().run()
        for deck in all {
            await server.seed(path(deck), try decks.syncedStore.encoded(deck))
        }
        _ = try await pass().run()
        XCTAssertEqual(held(), Set(all.map(\.id)))

        var ledger = LampPresentationDeckDeletionLedger()
        ledger.record(reaped.id)
        ledger.record(listed.id)
        let deletions = try ledger.encoded()
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.deckDeletions = deletions
        }
        try await server.delete(path(reaped), condition: .unconditional)
        _ = try await pass().run()

        XCTAssertEqual(held(), [kept.id])
    }

    /// Held here without saying so, a plan deleted elsewhere stays, as every
    /// plan did before plans were claimed; the pass now says so.
    func testADeletionLeftUndoneHereIsSaid() async throws {
        defer { try? database.deletePlan(id: moduleId) }
        let (path, revision) = try await takeAPlanMadeElsewhere()
        try database.write { db in
            try db.execute(sql: "UPDATE plans SET file_path = NULL WHERE id = ?", arguments: [moduleId])
        }

        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(
                path, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision
            )
        }
        try await server.delete(path, condition: .ifRevision(revision))
        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("expected a synced pass") }

        XCTAssertNotNil(try database.plans.getPlan(id: moduleId))
        XCTAssertEqual(report.deletionsNotCarriedOut, [path])
        XCTAssertTrue(report.line.contains("deleted elsewhere, but kept here 1: \(path)"))
    }

    /// A quiz keeps neither a file nor a row in `modules`: it is held at the
    /// path its id spells, so once taken it is not fetched again, and a
    /// deletion on another device takes it and its questions away here.
    func testAQuizIsHeldOnceTakenAndGoesWhenDeletedElsewhere() async throws {
        let path = "Quizzes/\(moduleId!).lamp"
        defer { try? database.deleteAllEntriesForModule(moduleId: moduleId) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(moduleId, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(moduleId).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: Data(#"""
            {
              "meta": {
                "schemaVersion": "1.0", "id": "\#(moduleId!)", "type": "quiz",
                "planId": "romans-in-a-week", "name": "Questions from the Mac",
                "questionsPerReading": 1,
                "ageGroups": [{"id": "adult", "label": "Adult", "ageRange": "18+"}]
              },
              "days": [{
                "day": 1,
                "readings": [{
                  "sv": 45001001, "ev": 45001032,
                  "quizzes": {"adult": [{
                    "question": {"text": "Of what is Paul not ashamed?"},
                    "answer": "The gospel, the power of God for salvation.",
                    "theme": "doctrine", "christFocused": true,
                    "references": [45001016]
                  }]}
                }]
              }]
            }
            """#.utf8),
            sourceFilename: "\(moduleId!).json", destinationURL: url
        )
        let questions = {
            try self.database.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quiz_questions WHERE quiz_module_id = ?", arguments: [self.moduleId]) ?? 0
            }
        }

        _ = try await pass().run()
        let revision = await server.seed(path, try Data(contentsOf: url))
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: nil, at: ModuleDatabase.nowMilliseconds()
            )
        }
        _ = try await pass().run()
        XCTAssertEqual(try database.quizzes.getQuizModule(id: moduleId)?.name, "Questions from the Mac")
        XCTAssertEqual(try questions(), 1)

        let taken = await server.fetches.filter { $0 == path }.count
        guard case .synced(_, let second) = try await pass().run() else { return XCTFail("expected a synced pass") }
        let again = await server.fetches.filter { $0 == path }.count
        XCTAssertEqual(again, taken, "a quiz held here is not fetched again")
        XCTAssertEqual(second.fetchedAgain, [], "nor said to be")

        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(
                path, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision
            )
        }
        try await server.delete(path, condition: .ifRevision(revision))
        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("expected a synced pass") }

        XCTAssertNil(try database.quizzes.getQuizModule(id: moduleId))
        XCTAssertEqual(try questions(), 0, "its questions go with it")
        XCTAssertEqual(report.deletedHere, [path])
        XCTAssertEqual(report.deletionsNotCarriedOut, [])
    }

    /// Compiles a module's JSON and puts it in the library as another device
    /// would, over `replacing` when it is a rebuild; returns its revision.
    private func publishCompiledElsewhere(_ json: String, at path: String, replacing: String? = nil) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(moduleId).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(
            data: Data(json.utf8), sourceFilename: "\(moduleId!).json", destinationURL: url
        )
        let revision = await server.seed(path, try Data(contentsOf: url))
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: replacing, at: ModuleDatabase.nowMilliseconds()
            )
        }
        return revision
    }

    /// A quiz module need not say how many questions a reading has. The
    /// compiler then writes none, which is taken as unknown; it once failed
    /// the column's NOT NULL and rolled the whole install back.
    func testAQuizThatDoesNotSayHowManyQuestionsEachReadingHasIsTaken() async throws {
        defer { try? database.deleteAllEntriesForModule(moduleId: moduleId) }
        _ = try await pass().run()
        _ = try await publishCompiledElsewhere(#"""
            {
              "meta": {
                "schemaVersion": "1.0", "id": "\#(moduleId!)", "type": "quiz",
                "planId": "romans-in-a-week", "name": "Questions without a count",
                "ageGroups": [{"id": "adult", "label": "Adult", "ageRange": "18+"}]
              },
              "days": [{
                "day": 1,
                "readings": [{
                  "sv": 45001001, "ev": 45001032,
                  "quizzes": {"adult": [{
                    "question": {"text": "Of what is Paul not ashamed?"},
                    "answer": "The gospel, the power of God for salvation.",
                    "theme": "doctrine", "christFocused": true,
                    "references": [45001016]
                  }]}
                }]
              }]
            }
            """#, at: "Quizzes/\(moduleId!).lamp")
        // A failed install fails the pass, which throws.
        _ = try await pass().run()

        let quiz = try XCTUnwrap(database.quizzes.getQuizModule(id: moduleId))
        XCTAssertNil(quiz.questionsPerReading)
        let questions = try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quiz_questions WHERE quiz_module_id = ?", arguments: [self.moduleId])
        }
        XCTAssertEqual(questions, 1)
    }

    /// Highlights as core's compiler builds them from JSON that gives no
    /// `lastModified`.
    private func highlightsJSON(_ highlights: [(ref: Int, sc: Int, ec: Int)]) -> String {
        let verses = highlights.map {
            #"{"ref": \#($0.ref), "highlights": [{"sc": \#($0.sc), "ec": \#($0.ec), "style": 0}]}"#
        }
        return #"""
            {
              "meta": {
                "schemaVersion": "1.0", "id": "\#(moduleId!)", "type": "highlights",
                "name": "Shared Highlights", "translationId": "KJV"
              },
              "verses": [\#(verses.joined(separator: ", "))]
            }
            """#
    }

    private func storedHighlightRefs() throws -> [Int] {
        try database.getAllHighlights(setId: moduleId).map(\.ref).sorted()
    }

    /// A highlights module rebuilt elsewhere replaces the set here when the
    /// set here is as last agreed. With no time in the module, the set here,
    /// stamped when it arrived, once looked newer and kept the old content,
    /// with the pass reporting success.
    func testARebuiltHighlightsModuleWithNoTimeReplacesAnUneditedSetHere() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let first = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        XCTAssertEqual(try storedHighlightRefs(), [43_003_016])

        _ = try await publishCompiledElsewhere(
            highlightsJSON([(43_003_016, 0, 3), (43_003_017, 0, 5)]), at: path, replacing: first
        )
        _ = try await pass().run()

        XCTAssertEqual(try storedHighlightRefs(), [43_003_016, 43_003_017])
    }

    /// A highlight added while the rebuilt module downloads: the pass
    /// planned from a set as last agreed, but the set has changed since, so
    /// it is weighed as both sides changed: both sides' highlights are kept,
    /// and the set goes up next pass.
    func testAHighlightAddedWhileTheModuleDownloadsIsKeptAndSent() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let first = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        let rebuilt = try await publishCompiledElsewhere(
            highlightsJSON([(43_003_016, 0, 3), (43_003_017, 0, 5)]), at: path, replacing: first
        )
        let setId = moduleId!
        await server.whileFetching(path) {
            _ = try? ModuleDatabase.shared.saveHighlight(HighlightEntry(setId: setId, ref: 43_003_018, sc: 0, ec: 4))
            try? ModuleDatabase.shared.updateHighlightSetModified(id: setId)
        }

        _ = try await pass().run()
        XCTAssertEqual(
            try storedHighlightRefs(), [43_003_016, 43_003_017, 43_003_018],
            "the highlight added during the download, and the one added elsewhere"
        )

        _ = try await pass().run()
        let published = await server.file(path)
        XCTAssertNotEqual(published?.revision, rebuilt, "the set here goes up next pass")
    }

    // MARK: - Core's editable-install checks

    /// This phone's pass as core's checks drive it (`LampSyncEditableInstallChecks`).
    private func device(at path: String) -> LampSyncEditableInstallChecks.Device {
        LampSyncEditableInstallChecks.Device(path: path, store: storage) {
            guard case .synced(_, let report) = try await self.pass().run() else { throw PassDidNotSync() }
            return Set(report.broughtDown)
        }
    }

    private struct PassDidNotSync: Error {}

    /// Core's three checks of the notes collection, one after another on one
    /// library: another device's unchanged copy is taken without sending
    /// anything back, a note added while the pass downloads goes up, and so
    /// does the collection while its publication is pending.
    func testTheNotesCollectionKeepsCoresEditableInstallChecks() async throws {
        try saveNotesModule(notes: ["a"])
        let device = device(at: notesPath)
        try await LampSyncEditableInstallChecks.anUnchangedInstallSendsNothing(device)

        let moduleId = moduleId!
        try await LampSyncEditableInstallChecks.anEditDuringAPassIsSent(device) {
            await self.server.whileFetching(self.notesPath) {
                try? ModuleDatabase.shared.saveImportedNoteEntry(NoteEntry(
                    id: "added", moduleId: moduleId, verseId: 43_001_005, title: nil,
                    content: "Added while the pass downloaded.", verseRefs: nil,
                    lastModified: Int(Date().timeIntervalSince1970), footnotes: nil
                ))
            }
        }
        XCTAssertTrue(try storedNoteIDs().contains("added"))
        // And it is in what went up, as a reader of the file finds it.
        let published = await server.file(notesPath)
        let sent = try XCTUnwrap(published?.data)
        let reader = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: reader, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: reader) }
        let file = reader.appendingPathComponent("sent.lamp")
        try sent.write(to: file)
        let library = LampLibrary(rootURL: reader)
        _ = try await library.importPersonalStudyData(from: file)
        let added = try await library.verseNotes(reference: 43_001_005)
        XCTAssertEqual(added.map(\.content), ["Added while the pass downloaded."])

        try await LampSyncEditableInstallChecks.aPendingPublicationIsSent(device) {
            try self.database.markPendingModulePublication(moduleId: moduleId, type: .notes)
        }
    }

    /// Core's check that another device's unchanged copy of a highlight set,
    /// taken in, sends nothing back: highlights take their own path through
    /// the install.
    func testAnUnchangedHighlightSetTakenInSendsNothingBack() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        try await LampSyncEditableInstallChecks.anUnchangedInstallSendsNothing(device(at: path))
        XCTAssertEqual(try storedHighlightRefs(), [43_003_016])
    }

    /// A highlight added after the pass found the set as last agreed, but
    /// before the set is replaced: the pass looks off the main thread, so
    /// the reader can highlight in between. The replacement asks, in its own
    /// transaction, whether the set is still as found, and merges instead.
    func testASetEditedBeforeItsReplacementIsMergedNotReplaced() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let first = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        let agreedAt = try database.devotionalCollectionChanges(moduleID: moduleId)
        try database.saveHighlight(HighlightEntry(setId: moduleId, ref: 43_003_018, sc: 0, ec: 4))
        try database.updateHighlightSetModified(id: moduleId)
        _ = try await publishCompiledElsewhere(
            highlightsJSON([(43_003_016, 0, 3), (43_003_017, 0, 5)]), at: path, replacing: first
        )
        let published = await server.file(path)
        let rebuilt = try XCTUnwrap(published)
        let info = ModuleFileInfo(
            id: moduleId, type: .highlights, filePath: "\(moduleId!).lamp", fileHash: nil, modificationDate: nil
        )

        let merged = try await ModuleSyncManager.shared.importRemoteModuleSnapshot(
            fileInfo: info, type: .highlights,
            snapshot: LampSyncRemoteFile(data: rebuilt.data, revision: nil), storage: storage,
            mergingHighlights: false, replacingUnchangedSince: agreedAt
        )

        XCTAssertTrue(merged, "said so, so the pass sends the set rather than recording it as sent")
        XCTAssertEqual(
            try storedHighlightRefs(), [43_003_016, 43_003_017, 43_003_018],
            "the highlight made here is kept beside the one from elsewhere"
        )
    }

    /// A highlights module taken in here, last saved here well before, then
    /// deleted on another device now. Returns its path.
    private func takeASetThenDeleteItElsewhere() async throws -> String {
        try await takeASetThenDeleteItElsewhere(sameSecond: false, sentInThatSecond: false).path
    }

    /// A highlights module taken in here, then deleted on another device.
    /// `sameSecond`: deleted half a second into a whole second chosen once
    /// setup is done, two ahead so the passes before it can't overtake it;
    /// `sentInThatSecond`: last saved here in that second, and sent so.
    private func takeASetThenDeleteItElsewhere(
        sameSecond: Bool, sentInThatSecond: Bool
    ) async throws -> (path: String, second: Int) {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        _ = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        XCTAssertEqual(try storedHighlightRefs(), [43_003_016])
        let now = Int(Date().timeIntervalSince1970)
        let second = sameSecond ? now + 2 : now
        let saved = sentInThatSecond ? second : now - 5
        try database.write { db in
            try db.execute(
                sql: "UPDATE highlight_sets SET last_modified = ? WHERE module_id = ?", arguments: [saved, moduleId]
            )
        }
        // A set carries its time, so a new one is sent with it: the copy
        // here is then the one last sent.
        if sentInThatSecond { _ = try await pass().run() }
        let revision = await server.file(path)?.revision
        let deletedAt = sameSecond ? Int64(second) * 1_000 + 500 : ModuleDatabase.nowMilliseconds()
        if sameSecond {
            XCTAssertLessThan(ModuleDatabase.nowMilliseconds(), deletedAt, "setup overran the deletion's time")
        }
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(path, at: deletedAt, revision: revision)
        }
        return (path, second)
    }

    /// A highlight added after the pass gathered a set another device
    /// deleted: the pass planned the deletion from the set as gathered, and
    /// the reader can highlight before it is carried out, since the pass
    /// runs off the main thread. The deletion asks, in its own transaction,
    /// whether the set is still as gathered, and keeps it; the next pass
    /// weighs the edit's time against the deletion's and sends it back up.
    func testASetEditedAfterThePassGatheredItOutlivesItsDeletionElsewhere() async throws {
        // Saved in the same second as the deletion, after it: the phone
        // keeps whole seconds, the deletion is half a second in.
        let (path, second) = try await takeASetThenDeleteItElsewhere(sameSecond: true, sentInThatSecond: false)
        let setId = moduleId!
        await server.whileListing("Highlights") {
            _ = try? ModuleDatabase.shared.saveHighlight(HighlightEntry(setId: setId, ref: 43_003_018, sc: 0, ec: 4))
            try? ModuleDatabase.shared.write { db in
                try db.execute(
                    sql: "UPDATE highlight_sets SET last_modified = ? WHERE id = ?", arguments: [second, setId]
                )
            }
        }

        let outcome = try await pass().run()

        XCTAssertNotNil(try database.registry.getModule(id: moduleId), "the set edited during the pass is kept")
        XCTAssertEqual(try storedHighlightRefs(), [43_003_016, 43_003_018], "with the highlight made here")
        guard case .synced(_, let report) = outcome else { return XCTFail("expected a synced pass") }
        XCTAssertEqual(report.deletedHere, [], "not said to be deleted")
        XCTAssertEqual(report.changedDuringPass, [path])

        _ = try await pass().run()
        let sent = await server.file(path)
        XCTAssertNotNil(sent, "the set goes back up")
        let entry = try await bundle().manifest.entry(at: path)
        XCTAssertEqual(entry?.isMember, true, "the library holds it again")
        XCTAssertEqual(try storedHighlightRefs(), [43_003_016, 43_003_018])
    }

    /// A theme renamed here after another device deleted its set: the set
    /// still goes, theme and all. A theme edit doesn't date its set (see
    /// `saveHighlightTheme`).
    func testAThemeRenamedAfterItsSetWasDeletedElsewhereGoesWithIt() async throws {
        _ = try await takeASetThenDeleteItElsewhere()
        try database.saveHighlightTheme(HighlightTheme(setId: moduleId!, color: "FFD700", style: 0, name: "Promises"))

        _ = try await pass().run()

        XCTAssertNil(try database.registry.getModule(id: moduleId), "deleted with its set")
    }

    /// A copy as it was last sent, saved in the same second as its deletion
    /// elsewhere: the deletion deleted that very copy, so it goes. Only a
    /// copy changed since is taken as saved at the end of its second.
    func testASetAsLastSentDeletedInItsOwnSecondIsRemovedHere() async throws {
        _ = try await takeASetThenDeleteItElsewhere(sameSecond: true, sentInThatSecond: true)

        _ = try await pass().run()

        XCTAssertNil(try database.registry.getModule(id: moduleId), "deleted, not put back")
    }

    /// The same deletion, with nothing done here since the pass gathered
    /// the set: carried out.
    func testAnUntouchedSetDeletedElsewhereIsRemovedHere() async throws {
        let path = try await takeASetThenDeleteItElsewhere()

        let outcome = try await pass().run()

        XCTAssertNil(try database.registry.getModule(id: moduleId))
        XCTAssertEqual(try storedHighlightRefs(), [], "its highlights go with it")
        guard case .synced(_, let report) = outcome else { return XCTFail("expected a synced pass") }
        XCTAssertEqual(report.deletedHere, [path])
        XCTAssertEqual(report.changedDuringPass, [])
    }

    /// A set made here under the same name as one another device has, while
    /// the pass that first brings that one down is under way: a new device
    /// highlighting before its first pass ends. The set here wasn't there
    /// when the pass gathered, so the pass would take the download for a
    /// first install and replace it; it is merged, and goes up next pass.
    func testASetMadeHereDuringItsFirstDownloadIsMergedNotReplaced() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let elsewhere = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        let id = moduleId!
        await server.whileFetching(path) {
            let now = Int(Date().timeIntervalSince1970)
            try? ModuleDatabase.shared.saveModule(Module(
                id: id, type: .highlights, name: "My KJV Highlights", description: nil, author: nil,
                version: nil, filePath: "\(id).lamp", fileHash: nil, lastSynced: nil, isEditable: true,
                keyType: nil, seriesFull: nil, seriesAbbrev: nil, seriesId: nil, createdAt: now, updatedAt: now
            ))
            try? ModuleDatabase.shared.saveHighlightSet(HighlightSet(
                id: id, moduleId: id, name: "My KJV Highlights", description: nil,
                translationId: "KJV", created: now, lastModified: now
            ))
            _ = try? ModuleDatabase.shared.saveHighlight(HighlightEntry(setId: id, ref: 43_003_018, sc: 0, ec: 4))
        }

        _ = try await pass().run()
        XCTAssertEqual(
            try storedHighlightRefs(), [43_003_016, 43_003_018],
            "the highlight made here is kept beside the one from elsewhere"
        )

        _ = try await pass().run()
        let published = await server.file(path)
        XCTAssertNotEqual(published?.revision, elsewhere, "the set here goes up next pass")
    }

    /// Highlighted here and elsewhere between passes: each device's new
    /// highlight is kept, as the Mac keeps them, rather than whichever copy
    /// of the set was newer, which lost the other's. The set goes back up.
    func testHighlightsAddedOnBothSidesAreAllKept() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let first = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        try database.saveHighlight(HighlightEntry(setId: moduleId, ref: 43_003_018, sc: 0, ec: 4))
        try database.updateHighlightSetModified(id: moduleId)

        let rebuilt = try await publishCompiledElsewhere(
            highlightsJSON([(43_003_016, 0, 3), (43_003_017, 0, 5)]), at: path, replacing: first
        )
        _ = try await pass().run()

        XCTAssertEqual(try storedHighlightRefs(), [43_003_016, 43_003_017, 43_003_018])
        let published = await server.file(path)
        XCTAssertNotEqual(published?.revision, rebuilt, "the set here goes back up")
    }

    /// A set renamed here is changed as of the rename, so its name is the
    /// newer one when the copies meet. Renamed with its old time, each
    /// device kept its own name for good.
    func testRenamingASetIsAnEdit() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        _ = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        let before = try XCTUnwrap(database.getHighlightSets(forModule: moduleId).first)

        try database.renameHighlightSets(forModule: moduleId, name: "Gospel of John", description: nil)

        let after = try XCTUnwrap(database.getHighlightSets(forModule: moduleId).first)
        XCTAssertEqual(after.name, "Gospel of John")
        XCTAssertGreaterThan(after.lastModified, before.lastModified)
    }

    /// What makes the union safe: a highlight deleted here is not brought
    /// back by another copy that still has it.
    func testAHighlightDeletedHereIsNotBroughtBackByAnotherCopy() async throws {
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let first = try await publishCompiledElsewhere(highlightsJSON([(43_003_016, 0, 3)]), at: path)
        _ = try await pass().run()
        try database.deleteHighlight(setId: moduleId, ref: 43_003_016, sc: 0, ec: 3)
        try database.saveHighlight(HighlightEntry(setId: moduleId, ref: 43_003_018, sc: 0, ec: 4))
        try database.updateHighlightSetModified(id: moduleId)

        _ = try await publishCompiledElsewhere(
            highlightsJSON([(43_003_016, 0, 3), (43_003_017, 0, 5)]), at: path, replacing: first
        )
        _ = try await pass().run()

        XCTAssertEqual(try storedHighlightRefs(), [43_003_017, 43_003_018])
        let published = try await publishedHighlightRefs(at: path)
        XCTAssertEqual(published, [43_003_017, 43_003_018], "nor sent back")
    }

    /// The highlights in the set as it was last sent.
    private func publishedHighlightRefs(at path: String) async throws -> [Int] {
        let stored = await server.file(path)
        let compressed = try XCTUnwrap(stored).data
        let data = try XCTUnwrap((compressed as NSData).decompressed(using: .zlib) as Data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try await DatabaseQueue(path: url.path).read { db in
            try Int.fetchAll(db, sql: "SELECT ref FROM highlights ORDER BY ref")
        }
    }

    /// This device's default notes and writings land on the two paths core
    /// keeps whole; a second notes module, or a highlight set with a
    /// colliding ID, deletes like any other module.
    func testThisDevicesDefaultModulesAreTheCollectionsCoreKeeps() {
        func path(_ type: ModuleType, _ id: String) -> String { "\(storage.directoryName(for: type))/\(id).lamp" }
        XCTAssertEqual(LampSyncLocalDeletion.target(of: path(.notes, LampSyncLocalDeletion.notesCollectionID)), .collection)
        XCTAssertEqual(LampSyncLocalDeletion.target(of: path(.devotional, LampSyncLocalDeletion.writingCollectionID)), .collection)
        XCTAssertEqual(LampSyncLocalDeletion.target(of: path(.notes, "grandads-notes")), .module("grandads-notes"))
        XCTAssertEqual(LampSyncLocalDeletion.target(of: path(.highlights, "notes")), .module("notes"))
    }

    /// Another device's deletion of the default notes file never takes every
    /// note here: the file is kept, the pass reads clean, and the next edit
    /// supersedes the deletion.
    func testTheDefaultNotesOutliveADeletionElsewhere() async throws {
        let existed = try database.registry.getModule(id: "notes") != nil
        if !existed {
            try database.saveModule(Module(
                id: "notes", type: .notes, name: "Notes", filePath: "notes.lamp", isEditable: true
            ))
        }
        let noteID = "kept-\(UUID().uuidString)"
        try database.saveImportedNoteEntry(NoteEntry(
            id: noteID, moduleId: "notes", verseId: 43_001_001, title: nil, content: "Kept",
            verseRefs: nil, lastModified: Int(Date().timeIntervalSince1970) - 3_600, footnotes: nil
        ))
        defer {
            try? database.write { db in
                _ = try NoteEntry.deleteOne(db, key: noteID)
                if !existed { try db.execute(sql: "DELETE FROM modules WHERE id = 'notes'") }
            }
        }
        _ = try await pass().run()
        let path = "Notes/notes.lamp"
        let revision = await server.file(path)?.revision
        XCTAssertNotNil(revision)
        // Deleted elsewhere after this device's last save and upload, and
        // before its next pass.
        try await Task.sleep(nanoseconds: 20_000_000)
        let deletedAt = ModuleDatabase.nowMilliseconds()
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(path, at: deletedAt, revision: revision)
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        _ = try await pass().run()

        XCTAssertNotNil(try database.getNoteEntry(id: noteID), "a deletion elsewhere took every note")
        let kept = await server.file(path)
        XCTAssertNotNil(kept, "the notes stay on the server")
        _ = try await pass().run()

        // The next edit here goes up and supersedes the deletion.
        try database.saveImportedNoteEntry(NoteEntry(
            id: noteID, moduleId: "notes", verseId: 43_001_001, title: nil, content: "Kept, edited",
            verseRefs: nil, lastModified: Int(Date().timeIntervalSince1970), footnotes: nil
        ))
        _ = try await pass().run()
        let entry = try await bundle().manifest.entry(at: path)
        XCTAssertEqual(entry?.isMember, true)
    }

    /// Resetting a notes module sends each note's own deletion, so a device
    /// still holding them lets them go rather than merging them back.
    func testResettingAModuleRecordsEachEntrysDeletion() throws {
        try saveNotesModule(notes: ["a", "b"])

        try database.resetPersonalModule(moduleId: moduleId)

        XCTAssertEqual(try storedNoteIDs(), [])
        XCTAssertNotNil(try database.registry.getModule(id: moduleId), "the module itself stays")
        let ledger = try database.personalDeletionLedger()
        XCTAssertNotNil(ledger.entry(.note, "a")?.deletedAt)
        XCTAssertNotNil(ledger.entry(.note, "b")?.deletedAt)
    }

    // MARK: Settings

    private let settingsKeys = [
        "UserSettingsSync.remoteChangeToken",
        "UserSettingsSync.readingsBase.v1",
        "UserDatabase.lastExportedAt",
        "SharedPreferenceArchiveSync.bases.v1",
    ]
    private var savedSettingsKeys: [Any?] = []
    private var addedReadings: [String] = []

    private func keepSettingsState() {
        savedSettingsKeys = settingsKeys.map { UserDefaults.standard.object(forKey: $0) }
    }

    private func restoreSettingsState() {
        for reading in addedReadings { try? UserDatabase.shared.removeCompletedReading(reading) }
        for (key, value) in zip(settingsKeys, savedSettingsKeys) { UserDefaults.standard.set(value, forKey: key) }
    }

    private func settingsPass() -> LibrarySyncPass {
        var pass = LibrarySyncPass(storage: storage, source: source)
        let storage = self.storage!
        pass.makeParticipants = { bundle, versions in
            try UserSettingsSyncManager.shared.bundleParticipants(
                for: bundle, versions: versions.map(\.bundle), storage: storage
            )
        }
        return pass
    }

    private func readings(in settingsDatabase: Data) throws -> Set<String> {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try settingsDatabase.write(to: url)
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        return Set(try queue.read { try String.fetchAll($0, sql: "SELECT id FROM completed_readings") })
    }

    /// Another device's settings: these, with one more reading finished.
    private func adding(reading: String, to settingsDatabase: Data) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try settingsDatabase.write(to: url)
        let queue = try DatabaseQueue(path: url.path)
        try queue.writeWithoutTransaction { db in
            try CompletedReading(id: reading).insert(db)
            try db.checkpoint(.truncate)
        }
        try queue.close()
        return try Data(contentsOf: url)
    }

    func testSettingsAndReadingsTravelInTheBundle() async throws {
        keepSettingsState()
        defer { restoreSettingsState() }
        let reading = "bundle-here-\(UUID().uuidString)"
        addedReadings.append(reading)
        try UserDatabase.shared.addCompletedReading(reading)

        _ = try await settingsPass().run()

        let written = try await bundle()
        XCTAssertTrue(try readings(in: XCTUnwrap(written.userSettings)).contains(reading))
        XCTAssertFalse(UserDatabase.shared.hasUnsyncedChanges)
    }

    func testAReadingFinishedElsewhereArrivesFromTheBundle() async throws {
        keepSettingsState()
        defer { restoreSettingsState() }
        _ = try await settingsPass().run()
        let theirs = "bundle-there-\(UUID().uuidString)"
        addedReadings.append(theirs)
        let current = try await bundle()
        let changed = try adding(reading: theirs, to: XCTUnwrap(current.userSettings))
        _ = try await LampSyncSettingsStore.update(in: storage) { $0.userSettings = changed }

        _ = try await settingsPass().run()

        XCTAssertTrue(UserDatabase.shared.isReadingCompleted(theirs))
    }

    /// iCloud kept another device's settings beside the current copy: both
    /// devices' finished readings survive, whatever base this one recorded.
    func testSettingsVersionsIcloudKeptAreMergedWithoutTheBase() async throws {
        keepSettingsState()
        defer { restoreSettingsState() }
        _ = try await settingsPass().run()
        let first = try await bundle()
        let base = try XCTUnwrap(first.userSettings)
        let lost = "bundle-lost-\(UUID().uuidString)"
        let current = "bundle-current-\(UUID().uuidString)"
        addedReadings += [lost, current]
        let lostCopy = try adding(reading: lost, to: base)
        let currentCopy = try adding(reading: current, to: base)

        let participants = try UserSettingsSyncManager.shared.bundleParticipants(
            for: LampSyncSettingsBundle(userSettings: currentCopy),
            versions: [LampSyncSettingsBundle(userSettings: lostCopy)],
            storage: storage
        )
        var written = LampSyncSettingsBundle(userSettings: currentCopy)
        for participant in participants { try participant.change(&written, now: 0) }

        XCTAssertTrue(UserDatabase.shared.isReadingCompleted(lost))
        XCTAssertTrue(UserDatabase.shared.isReadingCompleted(current))
        let published = try readings(in: XCTUnwrap(written.userSettings))
        XCTAssertTrue(published.isSuperset(of: [lost, current]))
    }

    /// On iCloud Drive, end to end: another device's settings write was kept
    /// beside the bundle as a conflict version. The pass merges its readings
    /// in, publishes them, and resolves exactly that version.
    func testAnIcloudConflictVersionIsMergedAndResolved() async throws {
        keepSettingsState()
        defer { restoreSettingsState() }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-versions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        final class Staged: @unchecked Sendable {
            let lock = NSLock()
            var versions: [URL] = []
            var resolved: [URL] = []
        }
        let staged = Staged()
        let store = LampSyncDirectoryStore(
            root: root,
            conflictVersions: .init(
                unresolved: { file in
                    staged.lock.withLock {
                        file.lastPathComponent == LampSyncSettingsStore.path ? staged.versions : []
                    }
                },
                resolve: { _, urls in
                    staged.lock.withLock {
                        staged.resolved += urls
                        staged.versions.removeAll { urls.map(\.standardizedFileURL).contains($0.standardizedFileURL) }
                    }
                }
            )
        )
        let iCloud = ICloudLibraryStorage(store: store)
        var pass = LibrarySyncPass(storage: iCloud, source: "icloud:test-\(UUID().uuidString)")
        pass.makeParticipants = { bundle, versions in
            try UserSettingsSyncManager.shared.bundleParticipants(
                for: bundle, versions: versions.map(\.bundle), storage: iCloud
            )
        }
        _ = try await pass.run()
        let bundleURL = root.appendingPathComponent(LampSyncSettingsStore.path)
        let current = try LampSyncSettingsBundle.decode(Data(contentsOf: bundleURL))

        // Another device's write, lost to this one's and kept as a version.
        let theirs = "version-\(UUID().uuidString)"
        addedReadings.append(theirs)
        var lost = current
        lost.userSettings = try adding(reading: theirs, to: XCTUnwrap(current.userSettings))
        let versionURL = root.appendingPathComponent("conflict-\(UUID().uuidString).lampsync")
        try lost.encoded().write(to: versionURL)
        staged.lock.withLock { staged.versions = [versionURL] }

        _ = try await pass.run()

        XCTAssertTrue(UserDatabase.shared.isReadingCompleted(theirs))
        let published = try LampSyncSettingsBundle.decode(Data(contentsOf: bundleURL))
        XCTAssertTrue(try readings(in: XCTUnwrap(published.userSettings)).contains(theirs))
        XCTAssertEqual(staged.lock.withLock { staged.resolved.map(\.lastPathComponent) }, [versionURL.lastPathComponent])
    }

    /// Prepared against one bundle, met with a newer one at the write: the
    /// pass prepares again against what is there, rather than writing over it.
    func testABundleThatMovesMidPassIsPreparedAgain() async throws {
        await server.writeBundleDuringThePass(
            try LampSyncSettingsBundle(macSettings: Data("the Mac wrote".utf8)).encoded()
        )
        final class Count { var value = 0 }
        let prepared = Count()
        var pass = LibrarySyncPass(storage: storage, source: source)
        pass.makeParticipants = { bundle, _ in
            prepared.value += 1
            return [ExpectingParticipant(expected: bundle?.macSettings)]
        }

        _ = try await pass.run()

        XCTAssertEqual(prepared.value, 2)
        let written = try await bundle()
        XCTAssertEqual(written.macSettings, Data("the Mac wrote".utf8))
        XCTAssertEqual(written.userSettings, Data("the phone wrote".utf8))
    }

    /// After the switch nothing is recorded per file, so every installed
    /// module is fetched once; one whose bytes the archive already installed
    /// is recorded, not reinstalled.
    func testAModuleTheArchiveInstalledIsRecordedNotReinstalled() async throws {
        let key = ModuleSyncManager.portableArchiveImportStateKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        // Not a module at all: importing it would fail, so the pass can only
        // succeed by recognising the bytes.
        let bytes = Data("the archive's copy".utf8)
        try database.saveModule(Module(
            id: moduleId, type: .dictionary, name: "Lexicon",
            filePath: "\(moduleId!).lamp", isEditable: false
        ))
        UserDefaults.standard.set(try JSONEncoder().encode(ModuleSyncManager.PortableArchiveImportState(
            source: "archive", revision: nil,
            modules: [.init(path: "Dictionaries/\(moduleId!).lamp", id: moduleId, type: .dictionary,
                            digest: LibrarySyncPass.digest(bytes))]
        )), forKey: key)
        let path = "Dictionaries/\(moduleId!).lamp"
        let revision = await server.seed(path, bytes)

        _ = try await pass().run()

        XCTAssertEqual(try database.syncFileRecord(source: source, path: path)?.lastRevision, revision)
    }

    /// A WebDAV library only this phone kept: the archive it made holds its
    /// settings and nothing of a Mac's. Judged from a copy the phone decoded,
    /// it is offered, and moving it carries the settings into the bundle.
    func testAnArchiveOnlyThisPhoneMadeIsOfferedAndMovedWithItsSettings() async throws {
        let settings = Data("the phone's settings".utf8)
        let archive = try LampSyncSettingsArchive.replacingData(settings, in: nil, observedLegacy: nil)
        let revision = await server.seed(LampSyncSettingsStore.path, try archive.compressedData())

        let outcome = try await pass().run()
        XCTAssertEqual(outcome, .phoneLibrary)

        _ = try await LampSyncSettingsStore.migratePhoneLibrary(in: storage)
        let moved = try await bundle()
        XCTAssertEqual(moved.userSettings, settings)
    }

    /// The same archive with anything of a Mac's in it waits for the Mac.
    func testAnArchiveTheMacKeptIsNeverOffered() async throws {
        var archive = try LampSyncSettingsArchive.replacingData(Data("settings".utf8), in: nil, observedLegacy: nil)
        archive = try archive.replacingEntry(at: "Modules/Translations/KJV.lamp", with: Data("module".utf8))
        let revision = await server.seed(LampSyncSettingsStore.path, try archive.compressedData())

        let outcome = try await pass().run()
        XCTAssertEqual(outcome, .notMigrated(archiveRevision: revision))
    }

    /// A writing with an attachment.
    private func saveWritingModule(attachment: String) throws -> DevotionalMediaReference {
        try database.saveModule(Module(
            id: moduleId, type: .devotional, name: "My Writings",
            filePath: "\(moduleId!).lamp", isEditable: true
        ))
        let reference = DevotionalMediaReference(id: "A1", type: .image, filename: attachment, mimeType: "image/png")
        try database.saveDevotionalEntry(DevotionalEntry(
            from: Devotional(meta: DevotionalMeta(id: "w1", title: "Sunrise", lastModified: 1_788_132_249), media: [reference]),
            moduleId: moduleId
        ))
        return reference
    }

    /// An attachment on neither this device nor the server is reported, and
    /// the writing goes up regardless: all writings share one file.
    func testAWritingWhoseAttachmentNothingHoldsGoesUpAndIsReported() async throws {
        _ = try saveWritingModule(attachment: "gone.png")
        SyncCoordinator.shared.unsuppliedAttachments = []
        defer { SyncCoordinator.shared.unsuppliedAttachments = [] }

        _ = try await pass().run()

        let published = await server.file("Writing/\(moduleId!).lamp")
        XCTAssertNotNil(published)
        XCTAssertEqual(
            SyncCoordinator.shared.unsuppliedAttachments.map { ($0 as NSString).lastPathComponent },
            ["gone.png"]
        )
    }

    /// Missing here but a member of the library: it is on the server, so
    /// there is nothing to report.
    func testAnAttachmentAlreadyInTheLibraryIsNotReported() async throws {
        let reference = try saveWritingModule(attachment: "there.png")
        let mediaPath = try LampPortableDevotionalMedia.iOSRemotePath(
            moduleID: moduleId, devotionalID: "w1", filename: reference.filename
        )
        let revision = await server.seed(mediaPath, Data("image".utf8))
        _ = try await LampSyncSettingsStore.readOrClaim(from: storage)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                mediaPath, revision: revision, replacing: nil, at: ModuleDatabase.nowMilliseconds()
            )
        }

        SyncCoordinator.shared.unsuppliedAttachments = ["stale"]
        defer { SyncCoordinator.shared.unsuppliedAttachments = [] }

        _ = try await pass().run()

        let published = await server.file("Writing/\(moduleId!).lamp")
        XCTAssertNotNil(published)
        XCTAssertEqual(SyncCoordinator.shared.unsuppliedAttachments, [])
    }

    /// The earlier sync left a copy of the notes under their old name. Its
    /// notes were merged into `notes` long ago, and taken in again they would
    /// make a second notes module and bring back notes deleted before the
    /// ledger existed: it stays out of the library.
    func testTheNotesOldNameStaysOutOfTheLibrary() async throws {
        let entry = "legacy-\(UUID().uuidString)"
        defer {
            try? database.write { db in
                try db.execute(sql: "DELETE FROM note_entries WHERE id = ?", arguments: [entry])
            }
            try? database.deleteAllEntriesForModule(moduleId: "bible-notes")
            try? database.deleteModule(id: "bible-notes")
        }
        let legacy = Module(id: "bible-notes", type: .notes, name: "Bible Notes", filePath: "bible-notes.lamp", isEditable: true)
        try database.saveModule(legacy)
        try database.saveImportedNoteEntry(NoteEntry(
            id: entry, moduleId: "bible-notes", verseId: 43_001_001, title: nil, content: "Old",
            verseRefs: nil, lastModified: 1_788_132_249, footnotes: nil
        ))
        let data = try ModuleSyncManager.shared.exportNoteModuleToSQLite(legacy)
        try database.deleteAllEntriesForModule(moduleId: "bible-notes")
        try database.deleteModule(id: "bible-notes")
        _ = try await LampSyncSettingsStore.readOrClaim(from: storage)
        await server.seed("Notes/bible-notes.lamp", data)

        _ = try await pass().run()

        let fetches = await server.fetches
        XCTAssertFalse(fetches.contains("Notes/bible-notes.lamp"))
        let manifest = try await bundle().manifest
        XCTAssertNil(manifest.entry(at: "Notes/bible-notes.lamp"))
        XCTAssertNil(try database.registry.getModule(id: "bible-notes"))
        let file = await server.file("Notes/bible-notes.lamp")
        XCTAssertNotNil(file, "nothing old is deleted")
    }

    /// A deck is the Mac's to sync, but its deletion is the library's: a
    /// tombstone past its lifetime still waits while the deck's file is on
    /// the server, or the Mac's next pass would adopt the file back.
    func testAnOldDeckDeletionWaitsForItsFileToGo() async throws {
        let deck = "\(LampSyncFolderLayout.decksDirectory)/old.\(LampSyncFolderLayout.deckExtension)"
        let revision = await server.seed(deck, Data("deck".utf8))
        _ = try await LampSyncSettingsStore.readOrClaim(from: storage)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest
                .recordingWrite(deck, revision: revision, replacing: nil, at: 1_000)
                .removing(deck, at: 2_000, revision: revision)
        }
        // Something of the phone's own, so the pass writes the bundle.
        try saveNotesModule(notes: ["a"])

        _ = try await pass().run()

        let entry = try await bundle().manifest.entry(at: deck)
        XCTAssertNotNil(entry?.deletedAt, "the deletion went while its file is still on the server")
    }

    /// A Synology sends no ETag with a PUT: each upload is confirmed by
    /// reading it back, recorded, and the next pass has nothing to send.
    func testUploadsToAServerThatSendsNoETagAreConfirmedByReadingBack() async throws {
        await server.behaveLikeASynology(lagging: false)
        try saveNotesModule(notes: ["a"])

        _ = try await pass().run()
        let writes = await server.writes.count
        _ = try await pass().run()

        let after = await server.writes.count
        XCTAssertEqual(after, writes, "the second pass sent something again")
        let manifest = try await bundle().manifest
        XCTAssertEqual(manifest.entry(at: notesPath)?.isMember, true)
    }

    /// An attachment sent to a server that names no revision for it is asked
    /// for one, so the next pass knows it is there and sends nothing.
    func testAnAttachmentSentWithoutARevisionIsNotSentAgain() async throws {
        await server.behaveLikeASynology(lagging: false)
        let reference = try saveWritingModule(attachment: "sunrise.png")
        try DevotionalMediaStorage.shared.ensureMediaDirectory(devotionalId: "w1", moduleId: moduleId)
        let local = DevotionalMediaStorage.shared.expectedMediaURL(
            for: reference, devotionalId: "w1", moduleId: moduleId
        )
        try Data("image".utf8).write(to: local)
        defer {
            try? FileManager.default.removeItem(at: local.deletingLastPathComponent().deletingLastPathComponent())
        }
        let mediaPath = try LampPortableDevotionalMedia.iOSRemotePath(
            moduleID: moduleId, devotionalID: "w1", filename: reference.filename
        )

        _ = try await pass().run()
        let sent = await server.attempts.filter { $0 == mediaPath }.count
        _ = try await pass().run()

        let after = await server.attempts.filter { $0 == mediaPath }.count
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(after, sent, "the attachment was sent again")
        XCTAssertNotNil(try database.syncFileRecord(source: source, path: mediaPath)?.lastRevision)
    }

    /// Apache tags a file weak for the second after it changes, so the read
    /// after any write may carry no usable revision. With patience to wait it
    /// out, a pass completes and the next has nothing to send.
    func testWeakRevisionsJustAfterAWriteAreWaitedOut() async throws {
        await server.behaveLikeASynology(lagging: false, weakReadsAfterWrite: 2)
        try saveNotesModule(notes: ["a"])
        var patient = pass()
        patient.patience = LampSyncConditionalWrite.Patience(
            confirm: [.zero, .zero, .zero, .zero], retry: [.zero, .zero]
        )

        _ = try await patient.run()
        let writes = await server.writes.count
        _ = try await patient.run()

        let after = await server.writes.count
        XCTAssertEqual(after, writes, "the second pass sent something again")
        let manifest = try await bundle().manifest
        XCTAssertEqual(manifest.entry(at: notesPath)?.isMember, true)
    }

    /// Taken but not yet shown back: the pass says so rather than calling it
    /// a lost race, and once the server catches up the next pass settles it
    /// without losing anything.
    func testAnUploadTheServerHasNotShownBackIsSettledNextPass() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await LampSyncSettingsStore.readOrClaim(from: storage)
        await server.behaveLikeASynology(lagging: true)

        // The engine says the server took it but has not shown it back: as a
        // failure line for a file, or as the error itself for the bundle.
        // Never as a refusal, which would read as another device writing.
        do {
            _ = try await pass().run()
            XCTFail("the unconfirmed upload should be reported")
        } catch let error as LampSyncConditionalWrite.Unconfirmed {
            XCTAssertFalse(LampSyncConditionalWrite.isRefusal(error))
        } catch let LibrarySyncError.incomplete(failures) {
            XCTAssertTrue(failures.contains { $0.contains("not shown it back") }, "\(failures)")
        }
        await server.catchUp()
        _ = try await pass().run()

        let manifest = try await bundle().manifest
        XCTAssertEqual(manifest.entry(at: notesPath)?.isMember, true)
        XCTAssertEqual(try storedNoteIDs(), ["a"])
        let writes = await server.writes.count
        _ = try await pass().run()
        let after = await server.writes.count
        XCTAssertEqual(after, writes, "settled: nothing left to send")
    }

    /// A highlight set deleted on another device reaches this one through the
    /// ledger, which takes the set and leaves its module with nothing to
    /// export. The pass carries on, the module goes, and its file is
    /// tombstoned so the library agrees the set has gone.
    func testAHighlightSetDeletedElsewhereTakesItsModuleWithIt() async throws {
        let setID = "set-\(UUID().uuidString)"
        defer {
            try? database.deleteModule(id: moduleId)
            try? database.write { db in
                try db.execute(sql: "DELETE FROM highlight_sets WHERE id = ?", arguments: [setID])
            }
        }
        try database.saveModule(Module(
            id: moduleId, type: .highlights, name: "My Highlights",
            filePath: "\(moduleId!).lamp", isEditable: true
        ))
        try database.saveHighlightSet(HighlightSet(
            id: setID, moduleId: moduleId, name: "My Highlights", description: nil,
            translationId: "KJV", created: 1_788_132_249, lastModified: 1_788_132_249
        ))
        let path = "Highlights/\(moduleId!).lamp"
        _ = try await pass().run()
        let published = try await bundle().manifest.entry(at: path)
        XCTAssertEqual(published?.isMember, true)

        var ledger = LampPersonalDeletionLedger()
        ledger.recordDeletion(.highlightSet, setID, at: ModuleDatabase.nowMilliseconds() + 60_000)
        let encoded = try ledger.encoded()
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.personalDeletions = encoded
        }

        _ = try await pass().run()
        _ = try await pass().run()

        XCTAssertNil(try database.registry.getModule(id: moduleId))
        let after = try await bundle().manifest.entry(at: path)
        XCTAssertEqual(after?.isMember, false, "the set's file should be tombstoned")
    }

    /// A conflict the person has not settled is not published: neither side's
    /// version goes up until they choose, and the module is not taken for one
    /// this device lacks and fetched again.
    func testAModuleWithAnUnsettledConflictIsNotPublished() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()
        let published = await server.file(notesPath)
        let firstRevision = try XCTUnwrap(published?.revision)

        try database.saveImportedNoteEntry(NoteEntry(
            id: "b", moduleId: moduleId, verseId: 43_001_002, title: nil, content: "Edited here",
            verseRefs: nil, lastModified: 1_788_132_300, footnotes: nil
        ))
        let local = NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, title: nil, content: "Mine",
            verseRefs: nil, lastModified: 1_788_132_249, footnotes: nil
        )
        var remote = local
        remote.content = "Theirs"
        try database.replacePendingModuleConflicts(
            moduleId: moduleId, type: .notes,
            conflicts: [NoteConflict(id: "a", verseId: 43_001_001, localEntry: local, cloudEntry: remote)],
            key: { $0.id }
        )
        defer {
            try? database.write { db in
                try db.execute(sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ?", arguments: [moduleId])
            }
        }

        _ = try await pass().run()

        let after = await server.file(notesPath)
        XCTAssertEqual(after?.revision, firstRevision, "published while a conflict was unsettled")
        let fetches = await server.fetches.filter { $0 == notesPath }
        XCTAssertTrue(fetches.isEmpty, "held, not fetched as missing")
    }

    /// Held for an unsettled conflict is still saved here when it was: a
    /// deletion from another device older than an edit here does not take it.
    func testAModuleHeldForAConflictSurvivesAnOlderDeletionElsewhere() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()
        let local = NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, title: nil, content: "Mine",
            verseRefs: nil, lastModified: 1_788_132_249, footnotes: nil
        )
        var remote = local
        remote.content = "Theirs"
        try database.replacePendingModuleConflicts(
            moduleId: moduleId, type: .notes,
            conflicts: [NoteConflict(id: "a", verseId: 43_001_001, localEntry: local, cloudEntry: remote)],
            key: { $0.id }
        )
        defer {
            try? database.write { db in
                try db.execute(sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ?", arguments: [moduleId])
            }
        }
        // Another device deletes the module; this device edits it after that.
        let deletedAt = ModuleDatabase.nowMilliseconds() + 60_000
        try database.saveImportedNoteEntry(NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, title: nil, content: "Mine, edited",
            verseRefs: nil, lastModified: Int((deletedAt + 60_000) / 1_000), footnotes: nil
        ))
        let path = notesPath
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(path, at: deletedAt, revision: nil)
        }

        _ = try await pass().run()

        XCTAssertNotNil(try database.registry.getModule(id: moduleId), "an older deletion took a module saved after it")
        XCTAssertEqual(try storedNoteIDs(), ["a"])
    }

    /// A ledger no device can read must not stop the library syncing.
    func testAnUnreadableDeletionLedgerDoesNotStopThePass() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await LampSyncSettingsStore.readOrClaim(from: storage)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.personalDeletions = Data("{ not a ledger".utf8)
        }

        _ = try await pass().run()

        let published = await server.file(notesPath)
        XCTAssertNotNil(published)
    }

    func testADeletionHereIsTombstonedAndReaped() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()
        try database.recordSyncLocalDeletion(source: source, path: notesPath)
        try database.deleteAllEntriesForModule(moduleId: moduleId)
        try database.deleteModule(id: moduleId)

        _ = try await pass().run()

        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: notesPath)?.isMember, false)
        let left = await server.file(notesPath)
        XCTAssertNil(left)
        XCTAssertEqual(try database.pendingManifestChanges(source: source), [])
    }
}

/// Writes only over the bundle it was prepared against.
@MainActor
private struct ExpectingParticipant: SettingsBundleParticipant {
    let expected: Data?
    func change(_ bundle: inout LampSyncSettingsBundle, now: Int64) throws {
        guard bundle.macSettings == expected else { throw LibrarySyncPass.BundleMoved() }
        bundle.userSettings = Data("the phone wrote".utf8)
    }
    func committed(_ written: LampSyncSettingsStore.Snapshot) throws {}
}

/// The library pass over core's folder store, as iCloud Drive runs it, on a
/// plain folder: digests as revisions, writes checked under coordination.
@MainActor
final class ICloudLibraryPassTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private var root: URL!
    private var moduleId: String!
    private var storage: ICloudLibraryStorage!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storage = ICloudLibraryStorage(store: LampSyncDirectoryStore(root: root))
        moduleId = "icloud-pass-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        try? database.deleteAllEntriesForModule(moduleId: moduleId)
        try? database.deleteModule(id: moduleId)
        try? database.write { db in
            try db.execute(sql: "DELETE FROM sync_file_records WHERE source = ?", arguments: [storage.librarySource])
            try db.execute(sql: "DELETE FROM sync_pending_manifest_changes WHERE source = ?", arguments: [storage.librarySource])
        }
        // The older-device check keeps a baseline per endpoint, and every test
        // here shares one.
        var seen = UserDefaults.standard.dictionary(forKey: "LibrarySync.settingsFileRevisions.v1") ?? [:]
        seen[storage.librarySource] = nil
        UserDefaults.standard.set(seen, forKey: "LibrarySync.settingsFileRevisions.v1")
        try? FileManager.default.removeItem(at: root)
    }

    /// An earlier library on the folder, as the phone's old iCloud sync left
    /// it: its notes file and settings, and no bundle.
    private func seedPhoneLibrary() throws {
        try database.saveModule(Module(
            id: moduleId, type: .notes, name: "My Notes", filePath: "\(moduleId!).lamp", isEditable: true
        ))
        try database.saveImportedNoteEntry(NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, title: nil, content: "In the beginning",
            verseRefs: nil, lastModified: 1_788_132_249, footnotes: nil
        ))
        let module = try XCTUnwrap(database.registry.getModule(id: moduleId))
        let notes = root.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try ModuleSyncManager.shared.exportNoteModuleToSQLite(module)
            .write(to: notes.appendingPathComponent("\(moduleId!).lamp"))
        let userData = root.appendingPathComponent("UserData", isDirectory: true)
        try FileManager.default.createDirectory(at: userData, withIntermediateDirectories: true)
        try Data("settings".utf8).write(to: userData.appendingPathComponent("user-settings.db"))
    }

    func testALibraryOnlyThisDeviceKeptIsOfferedNotMoved() async throws {
        try seedPhoneLibrary()
        let pass = LibrarySyncPass(storage: storage, source: storage.librarySource)

        let outcome = try await pass.run()
        XCTAssertEqual(outcome, .phoneLibrary)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(LampSyncSettingsStore.path).path
        ), "nothing moves until the person agrees")
    }

    func testALibraryTheMacKeptWaitsForTheMac() async throws {
        try seedPhoneLibrary()
        try Data("{}".utf8).write(to: root.appendingPathComponent("lamp-sync-snapshot.json"))
        let pass = LibrarySyncPass(storage: storage, source: storage.librarySource)

        let outcome = try await pass.run()
        XCTAssertEqual(outcome, .notMigrated(archiveRevision: nil))
        do {
            try await LibrarySyncPass.movePhoneLibrary(storage: storage)
            XCTFail("the phone must not move a library the Mac kept")
        } catch LampSyncSettingsStore.StoreError.notMigrated {}
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(LampSyncSettingsStore.path).path
        ))
    }

    func testMovingALibraryOnlyThisDeviceKeptKeepsItsNotes() async throws {
        try seedPhoneLibrary()

        guard case .synced = try await LibrarySyncPass.movePhoneLibrary(storage: storage) else {
            return XCTFail("expected the moved library to sync")
        }

        let bundle = try LampSyncSettingsBundle.decode(
            Data(contentsOf: root.appendingPathComponent(LampSyncSettingsStore.path))
        )
        XCTAssertEqual(bundle.manifest.entry(at: "Notes/\(moduleId!).lamp")?.isMember, true)
        let notes = try database.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM note_entries WHERE module_id = ?", arguments: [moduleId])
        }
        XCTAssertEqual(notes, ["a"])
    }

    /// The bundle is written before the first sync runs, so a sync that
    /// fails then leaves the library moved, and says so.
    func testAMoveWhoseFirstSyncFailsSaysTheLibraryMoved() async throws {
        try seedPhoneLibrary()
        struct Offline: Error {}

        do {
            try await LibrarySyncPass.movePhoneLibrary(storage: storage) { _ in throw Offline() }
            XCTFail("expected the first sync's failure")
        } catch let error as LibrarySyncPass.MovedButNotSynced {
            XCTAssertTrue(error.underlying is Offline)
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(LampSyncSettingsStore.path).path
        ))
        let pass = LibrarySyncPass(storage: storage, source: storage.librarySource)
        guard case .synced = try await pass.run() else { return XCTFail("expected the next sync to run") }
    }

    /// A bundle the server took but couldn't show back has still been written.
    func testAMoveWhoseClaimIsUnconfirmedSaysTheLibraryMoved() async throws {
        do {
            try await LibrarySyncPass.movePhoneLibrary(
                storage: storage,
                claim: { _ in throw LampSyncConditionalWrite.Unconfirmed(path: LampSyncSettingsStore.path) },
                sync: { _ in XCTFail("no sync after an unconfirmed claim"); return .phoneLibrary }
            )
            XCTFail("expected the claim's failure")
        } catch let error as LibrarySyncPass.MovedButNotSynced {
            XCTAssertTrue(error.underlying is LampSyncConditionalWrite.Unconfirmed)
        }
    }

    /// An older Lamp Bible on iCloud Drive never reads the bundle and keeps
    /// writing the old settings file; the pass notices the file moving.
    func testAnOlderDeviceStillWritingTheOldSettingsFileIsNoticed() async throws {
        try seedPhoneLibrary()
        SyncCoordinator.shared.olderDeviceSyncing = false
        defer { SyncCoordinator.shared.olderDeviceSyncing = false }
        try await LibrarySyncPass.movePhoneLibrary(storage: storage)
        let pass = LibrarySyncPass(storage: storage, source: storage.librarySource)
        _ = try await pass.run()
        XCTAssertFalse(SyncCoordinator.shared.olderDeviceSyncing)

        try Data("an older phone's settings".utf8)
            .write(to: root.appendingPathComponent("UserData/user-settings.db"))
        _ = try await pass.run()

        XCTAssertTrue(SyncCoordinator.shared.olderDeviceSyncing)
    }

    func testNotesGoUpAsAFileWithABundleAndASecondPassWritesNothing() async throws {
        try database.saveModule(Module(
            id: moduleId, type: .notes, name: "My Notes", filePath: "\(moduleId!).lamp", isEditable: true
        ))
        try database.saveImportedNoteEntry(NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, title: nil, content: "In the beginning",
            verseRefs: nil, lastModified: 1_788_132_249, footnotes: nil
        ))
        let pass = LibrarySyncPass(storage: storage, source: storage.librarySource)

        guard case .synced(let first, _) = try await pass.run() else { return XCTFail("expected a synced pass") }

        let notes = root.appendingPathComponent("Notes/\(moduleId!).lamp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path))
        let bundle = try LampSyncSettingsBundle.decode(
            Data(contentsOf: root.appendingPathComponent(LampSyncSettingsStore.path))
        )
        XCTAssertEqual(bundle.manifest.entry(at: "Notes/\(moduleId!).lamp")?.isMember, true)
        let written = try FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate] as? Date

        guard case .synced(let second, let quiet) = try await pass.run() else { return XCTFail("expected a synced pass") }
        XCTAssertEqual(quiet.line, "nothing to do")

        XCTAssertEqual(second, first, "nothing changed, so the bundle is not rewritten")
        let after = try FileManager.default.attributesOfItem(atPath: notes.path)[.modificationDate] as? Date
        XCTAssertEqual(after, written, "nor is the module")
    }
}

/// A note's Markdown drawn natively: as the notes editor reads it, a line
/// break typed in a note is a break.
final class NoteMarkdownTests: XCTestCase {
    private func render(_ markdown: String) -> NSAttributedString {
        NoteMarkdown.render(markdown, fontSize: 16).text
    }

    /// Struck and underlined words as a writing stores them, `~~` and
    /// `<u>`: drawn as strikethrough and underline, the tags left out.
    func testStrikethroughAndUnderlineAreDrawnNotWritten() {
        let text = render("One ~~two~~ <u>three</u> four.")
        XCTAssertEqual(text.string, "One two three four.")
        let string = text.string as NSString
        func value(_ key: NSAttributedString.Key, at word: String) -> Int? {
            text.attribute(key, at: string.range(of: word).location, effectiveRange: nil) as? Int
        }
        XCTAssertEqual(value(.strikethroughStyle, at: "two"), NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(value(.underlineStyle, at: "three"), NSUnderlineStyle.single.rawValue)
        XCTAssertNil(value(.underlineStyle, at: "two"))
        XCTAssertNil(value(.underlineStyle, at: "four"))
        // The tags the editor writes where Markdown's marks would not read back.
        let tagged = render("See <u>note<s>(old)</s></u><s>copy</s>.")
        XCTAssertEqual(tagged.string, "See note(old)copy.")
        let taggedString = tagged.string as NSString
        func tagValue(_ key: NSAttributedString.Key, at word: String) -> Int? {
            tagged.attribute(key, at: taggedString.range(of: word).location, effectiveRange: nil) as? Int
        }
        XCTAssertEqual(tagValue(.strikethroughStyle, at: "(old)"), NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(tagValue(.underlineStyle, at: "(old)"), NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(tagValue(.strikethroughStyle, at: "copy"), NSUnderlineStyle.single.rawValue)
        XCTAssertNil(tagValue(.strikethroughStyle, at: "note"))
    }

    /// A picture the editor put in a note is drawn as the picture, with its
    /// caption under it, and the text around it as text.
    func testAPictureInANoteIsDrawnAsThePicture() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        try XCTUnwrap(image.pngData()).write(to: url)

        let text = NoteMarkdown.render(
            "Before\n![The well](media/pic)\nAfter", fontSize: 16, media: ["pic": url]
        ).text

        var pictures = 0
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if value is NotePictureAttachment { pictures += 1 }
        }
        XCTAssertEqual(pictures, 1)
        XCTAssertTrue(text.string.contains("The well"), "its caption is under it")
        XCTAssertFalse(text.string.contains("media/pic"), "not its Markdown")
        XCTAssertTrue(text.string.hasPrefix("Before\n") && text.string.hasSuffix("\nAfter"))
    }

    /// A notes module marks a span of a sentence with its picture: the span
    /// stays in the sentence, and the picture follows the line, captioned
    /// with it. A recording, which can't be played here, is its words.
    func testAPictureWithinASentenceFollowsTheLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        try XCTUnwrap(image.pngData()).write(to: url)

        let text = NoteMarkdown.render(
            "He wept at the ![tomb](media/TOMB), and then called him out.\n[Hear](media/READ) it read.",
            fontSize: 16, media: ["TOMB": url]
        ).text

        let lines = text.string.components(separatedBy: "\n")
        XCTAssertTrue(lines[0].hasPrefix("He wept at the tomb") && lines[0].hasSuffix(", and then called him out."))
        var pictureAt: Int?
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value is NotePictureAttachment { pictureAt = range.location }
        }
        let sentenceEnd = (text.string as NSString).range(of: "called him out.").upperBound
        XCTAssertGreaterThan(try XCTUnwrap(pictureAt, "the picture is drawn"), sentenceEnd, "after the line")
        XCTAssertTrue(lines.contains("Hear it read."), "the recording's words, as words")
        XCTAssertFalse(text.string.contains("media/"))
    }

    /// One not on this device yet is named where it will be.
    func testAPictureNotHereYetIsNamed() {
        let text = render("![](media/pic)")
        XCTAssertTrue(text.string.contains("Picture"))
        XCTAssertFalse(text.string.contains("media/pic"))
    }

    private func traits(_ text: NSAttributedString, at word: String) -> UIFontDescriptor.SymbolicTraits {
        let range = (text.string as NSString).range(of: word)
        let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
        return font?.fontDescriptor.symbolicTraits ?? []
    }

    func testAPlainTextNoteReadsAsItWasTyped() {
        let note = "Line one\nLine two\n\nAfter a gap"
        XCTAssertEqual(render(note).string, note)
    }

    func testEmphasisIsDrawnRatherThanShown() {
        let text = render("Some **strong** and *gentle* words")
        XCTAssertEqual(text.string, "Some strong and gentle words")
        XCTAssertTrue(traits(text, at: "strong").contains(.traitBold))
        XCTAssertTrue(traits(text, at: "gentle").contains(.traitItalic))
        XCTAssertFalse(traits(text, at: "words").contains(.traitBold))
    }

    func testListsQuotesAndHeadingsLoseTheirMarkers() {
        XCTAssertEqual(render("- one\n- two").string, "•\tone\n•\ttwo")
        XCTAssertEqual(render("1. first\n2. second").string, "1.\tfirst\n2.\tsecond")
        XCTAssertEqual(render("> The wind blows").string, "The wind blows")
        let heading = render("## Notes on John 3")
        XCTAssertEqual(heading.string, "Notes on John 3")
        XCTAssertTrue(traits(heading, at: "Notes").contains(.traitBold))
    }

    func testANestedItemIsIndentedFurther() {
        let text = render("- outer\n    - inner")
        let ns = text.string as NSString
        let outer = text.attribute(.paragraphStyle, at: ns.range(of: "outer").location, effectiveRange: nil) as? NSParagraphStyle
        let inner = text.attribute(.paragraphStyle, at: ns.range(of: "inner").location, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertGreaterThan(inner?.headIndent ?? 0, outer?.headIndent ?? 0)
    }

    func testAnEscapeShowsTheCharacterItKeeps() {
        XCTAssertEqual(render("5 \\* 3 = 15").string, "5 * 3 = 15")
    }

    func testAVerseLinkIsFoundWhereItsTextLands() {
        let rendered = NoteMarkdown.render("- See [verse 16](lampbible://verse/43003016/43003017) here", fontSize: 16)
        XCTAssertEqual(rendered.text.string, "•\tSee verse 16 here")
        XCTAssertEqual(rendered.verseLinks.count, 1)
        let link = rendered.verseLinks[0]
        XCTAssertEqual((rendered.text.string as NSString).substring(with: link.range), "verse 16")
        XCTAssertEqual(link.verseId, 43_003_016)
        XCTAssertEqual(link.endVerseId, 43_003_017)
    }

    func testAFootnoteMarkerIsLeftForItsOwnStyling() {
        XCTAssertEqual(render("Born again[^1] from above").string, "Born again[^1] from above")
    }

    /// Read by core as the note editor reads a note (LampProse, a line a
    /// line): what reading line by line by hand got wrong.
    func testANoteReadsAsItsEditorReadsIt() {
        // Bold across a typed line break is bold on both lines.
        let bold = render("**strong\nstill strong** not")
        XCTAssertEqual(bold.string, "strong\nstill strong not")
        XCTAssertTrue(traits(bold, at: "still").contains(.traitBold))
        XCTAssertFalse(traits(bold, at: "not").contains(.traitBold))
        // A list numbered from where the writer began.
        XCTAssertEqual(render("3. three\n4. four").string, "3.\tthree\n4.\tfour")
        // Nesting from the list, whatever the indent typed.
        let nested = render("- outer\n    - inner")
        let styles = nested.string.components(separatedBy: "\n").indices.map { index -> NSParagraphStyle? in
            let at = (nested.string as NSString).range(of: index == 0 ? "outer" : "inner").location
            return nested.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle
        }
        XCTAssertGreaterThan(styles[1]?.headIndent ?? 0, styles[0]?.headIndent ?? 0)
        // The apostrophe the writer typed.
        XCTAssertEqual(render("It's \"so\" -- yes").string, "It's \"so\" -- yes")
        // An item's second line under its words, not a paragraph of its own.
        let item = render("- first line\nsecond line")
        XCTAssertEqual(item.string, "•\tfirst line\nsecond line")
        let second = item.attribute(.paragraphStyle, at: (item.string as NSString).range(of: "second").location, effectiveRange: nil) as? NSParagraphStyle
        let first = item.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(second?.firstLineHeadIndent, first?.headIndent)
        // Paragraphs in a quotation keep their break.
        XCTAssertEqual(render("> first\n>\n> second").string, "first\n\nsecond")
        // A table's cells keep a verse link to tap.
        let table = NoteMarkdown.render("| Where |\n|--|\n| [here](lampbible://verse/43003016) |", fontSize: 16)
        XCTAssertEqual(table.verseLinks.count, 1)
        // A cell's break stays in its cell, and cells don't run together.
        XCTAssertEqual(render("| A | B |\n|--|--|\n| Jesus<br>and them | Galilee |").string, "A | B\nJesus and them | Galilee")
        // A quotation within one is set further in.
        let quotes = NoteMarkdown.render("> Outer\n>\n> > Inner", fontSize: 16).text
        func indent(_ words: String) -> CGFloat {
            (quotes.attribute(.paragraphStyle, at: (quotes.string as NSString).range(of: words).location, effectiveRange: nil) as? NSParagraphStyle)?.headIndent ?? 0
        }
        XCTAssertGreaterThan(indent("Inner"), indent("Outer"))
        // A link across a cell's break is one link.
        XCTAssertEqual(NoteMarkdown.render("| A |\n|--|\n| [Acts<br>4:12](lampbible://verse/44004012) |", fontSize: 16).verseLinks.count, 1)
        // A heading opening an item keeps the item's marker.
        XCTAssertEqual(render("- # First").string, "•\tFirst")
        // A footnote opening with a picture keeps its label.
        XCTAssertTrue(render("[^1]: ![The well](media/pic)").string.hasPrefix("[^1]:"))
    }
}

/// The note editor's page, borrowed and handed back as a person moves from
/// section to section, in WebKit itself.
@MainActor
final class NoteEditorPageTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.makeKeyAndVisible()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    private func host() -> NoteEditorHostView {
        let view = NoteEditorHostView(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
        window.addSubview(view)
        return view
    }

    /// Waits for a condition the page brings about, in its own time.
    private func eventually(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func run(_ js: String, on view: NoteEditorHostView) {
        let handle = NoteEditorHandle()
        handle.attachForTesting(view)
        handle.run(js)
    }

    func testAnOpenedSectionReportsItsHeightAndItsEdits() async {
        let view = host()
        var heights: [CGFloat] = []
        var contents: [String] = []
        view.onHeight = { heights.append($0) }
        view.onContent = { contents.append($0) }
        view.attach(key: "test|height", markdown: "Line one\nLine two", fontSize: 16)

        await eventually("a height") { heights.contains { $0 > 0 } }
        run("insertFootnoteRef('1')", on: view)
        await eventually("the edit") { contents.last?.contains("[^1]") == true }
        XCTAssertEqual(contents.last?.contains("Line one\nLine two"), true, "single line breaks are kept: \(contents)")
        view.detach()
    }

    func testTypingNotYetReportedIsHandedBackWhenTheEditorLetsGo() async {
        let view = host()
        var contents: [String] = []
        view.onContent = { contents.append($0) }
        view.attach(key: "test|flush", markdown: "Before", fontSize: 16)
        await eventually("the page") { view.isShowingDocument }

        // Inside the page's report delay, then let go at once.
        run("insertFootnoteRef('2')", on: view)
        view.detach()

        await eventually("the handed-back text") { contents.last?.contains("[^2]") == true }
    }

    func testAMessageAboutTheLastSectionNeverReachesTheNext() async {
        let first = host()
        var firstContents: [String] = []
        first.onContent = { firstContents.append($0) }
        first.attach(key: "test|first", markdown: "First section", fontSize: 16)
        await eventually("the first page") { first.isShowingDocument }
        run("insertFootnoteRef('3')", on: first)
        first.detach()

        let second = host()
        var secondContents: [String] = []
        second.onContent = { secondContents.append($0) }
        second.attach(key: "test|second", markdown: "Second section", fontSize: 16)
        await eventually("the first section's text") { firstContents.last?.contains("[^3]") == true }
        try? await Task.sleep(for: .milliseconds(600))

        XCTAssertTrue(secondContents.allSatisfy { !$0.contains("First") }, "\(secondContents)")
        second.detach()
    }

    func testASectionGivenItsPageBackKeepsWhatThePageHas() async {
        let view = host()
        view.onContent = { _ in }
        view.attach(key: "test|same", markdown: "Kept", fontSize: 16)
        await eventually("the page") { view.isShowingDocument }
        run("insertFootnoteRef('4')", on: view)
        try? await Task.sleep(for: .milliseconds(100))
        view.detach()

        // Rebuilt around the same section, with the text it had before the
        // edit reached it.
        let again = host()
        var contents: [String] = []
        again.onContent = { contents.append($0) }
        again.attach(key: "test|same", markdown: "Kept", fontSize: 16)
        await eventually("the page's own text") { contents.last?.contains("[^4]") == true }
        again.detach()
    }
}

/// The keyboard patch replaces a private WebKit method. A release that
/// renames it leaves the patch inert, which this notices.
final class NoteEditorKeyboardTests: XCTestCase {
    @MainActor
    func testThisIOSHasTheMethodTheKeyboardPatchReplaces() {
        _ = WKWebView(frame: .zero)
        XCTAssertTrue(TipTapKeyboard.isAvailable, "a note would again need a second tap to raise the keyboard")
    }
}

/// The catalog the notes editor finds verse references by is the one the
/// app finds them by where it draws a note.
final class VerseCatalogTests: XCTestCase {
    func testTheCatalogHasTheBooksAndVerseCountsOfTheTranslation() throws {
        let translationId = UserDatabase.shared.getSettings().readerTranslationId
        let started = Date()
        let catalog = VerseReferenceParser.shared.editorCatalog(translationId: translationId)
        print("verse catalog for \(translationId) in \(Int(Date().timeIntervalSince(started) * 1000)) ms")

        let names = try XCTUnwrap(catalog["names"] as? [String: Int])
        let abbreviations = try XCTUnwrap(catalog["abbreviations"] as? [String: Int])
        let verses = try XCTUnwrap(catalog["verses"] as? [String: [Int]])
        XCTAssertEqual(names["john"], 43)
        XCTAssertEqual(abbreviations["jn"], 43)
        XCTAssertEqual(verses["43"]?.count, 21, "John has 21 chapters")
        XCTAssertEqual(verses["43"]?[2], 36, "John 3 has 36 verses")
        XCTAssertNotNil(try JSONSerialization.data(withJSONObject: catalog))
    }
}

final class PresenterLayoutTests: XCTestCase {
    private func layout(_ width: CGFloat, _ height: CGFloat, wide: Double = PresenterLayout.standardWideShare, tall: Double = PresenterLayout.standardTallShare) -> PresenterLayout {
        PresenterLayout(size: CGSize(width: width, height: height), wideShare: wide, tallShare: tall)
    }

    func testTheShapeOfTheSpaceChoosesNotTheSizeClass() {
        // An iPad held upright (regular width) stacks; an iPhone on its side
        // (compact width) sets the notes beside the slide.
        XCTAssertFalse(layout(788, 1_050).isSideBySide)
        XCTAssertTrue(layout(700, 280).isSideBySide)
        XCTAssertFalse(layout(361, 640).isSideBySide)
        XCTAssertTrue(layout(1_150, 760).isSideBySide)
    }

    func testTheNotesBeginWithHalfTheHeightAndNearlyHalfTheWidth() {
        let upright = layout(361, 640)
        XCTAssertEqual(upright.available, 620)
        XCTAssertEqual(upright.notes, 310)
        XCTAssertEqual(upright.slide, 310)
        let onItsSide = layout(700, 280)
        XCTAssertEqual(onItsSide.notes, 306)
    }

    func testNeitherSideGoesUnderItsMinimum() {
        XCTAssertEqual(layout(361, 640, tall: 0.98).notes, 620 - PresenterLayout.slideMinimum.height)
        XCTAssertEqual(layout(361, 640, tall: 0.02).notes, PresenterLayout.notesMinimum.height)
        XCTAssertEqual(layout(1_150, 760, wide: 0.02).notes, PresenterLayout.notesMinimum.width)
        // Too little room for both: halves.
        XCTAssertEqual(layout(200, 230).notes, 105)
    }

    func testADragMovesTheSplitAndKeepsWithinTheMinimums() {
        let upright = layout(361, 640)
        XCTAssertEqual(upright.dragged(by: 100).notes, 210)
        XCTAssertEqual(upright.dragged(by: -100).notes, 410)
        XCTAssertEqual(upright.dragged(by: 1_000).notes, PresenterLayout.notesMinimum.height)
        XCTAssertEqual(upright.dragged(by: -100).share, 410.0 / 620.0, accuracy: 0.0001)
    }

    func testAShareHeldInByTheSpaceIsKeptForWhenThereIsRoom() {
        // Kept at 80% of the height: held in on a short window, there again
        // on a tall one, since only a drag changes what is kept.
        let short = layout(500, 600, tall: 0.8)
        XCTAssertEqual(short.notes, 580 - PresenterLayout.slideMinimum.height)
        let tall = layout(500, 1_020, tall: 0.8)
        XCTAssertEqual(tall.notes, 800)
    }

    func testTheNextSlideIsShownOnlyWhereItCostsTheSlideLittle() {
        let widescreen: CGFloat = 16.0 / 9.0
        // Upright on a phone: a column 310 tall holds a full-width slide
        // (203) and the next (74 + 12).
        XCTAssertTrue(layout(361, 640).showsNext(in: CGSize(width: 361, height: 640), aspectRatio: widescreen))
        // An iPad upright: the next costs the slide a tenth of its width.
        XCTAssertTrue(layout(1_000, 1_250).showsNext(in: CGSize(width: 1_000, height: 1_250), aspectRatio: widescreen))
        // A phone on its side: it would cost more than a quarter.
        XCTAssertFalse(layout(700, 240).showsNext(in: CGSize(width: 700, height: 240), aspectRatio: widescreen))
        // An iPad on its side has room for both.
        XCTAssertTrue(layout(1_150, 760).showsNext(in: CGSize(width: 1_150, height: 760), aspectRatio: widescreen))
        // Notes dragged to take most of an upright phone: the slide alone.
        let dragged = layout(361, 640).dragged(by: -150)
        XCTAssertFalse(dragged.showsNext(in: CGSize(width: 361, height: 640), aspectRatio: widescreen))
    }

    func testTheSlideIsDrawnAsAThumbnailOnlyWhenSmall() {
        let widescreen: CGFloat = 16.0 / 9.0
        // Upright on a phone, the full column's width.
        XCTAssertEqual(layout(361, 640).slideWidth(in: CGSize(width: 361, height: 640), aspectRatio: widescreen), 361)
        // On its side, as the height allows, with no next slide beneath.
        let side = layout(700, 240)
        XCTAssertEqual(side.slideWidth(in: CGSize(width: 700, height: 240), aspectRatio: widescreen), 374)
        // Notes taking most of an upright phone: smaller than a thumbnail's limit.
        let dragged = layout(361, 640).dragged(by: -200)
        XCTAssertLessThan(dragged.slideWidth(in: CGSize(width: 361, height: 640), aspectRatio: widescreen), PresenterLayout.thumbnailWidth)
    }

    func testNotesSizesStepAndStopAtTheEnds() {
        XCTAssertEqual(PresenterNotesSize.stepped(17, by: 1), 20)
        XCTAssertEqual(PresenterNotesSize.stepped(17, by: -1), 15)
        XCTAssertEqual(PresenterNotesSize.stepped(13, by: -1), 13)
        XCTAssertEqual(PresenterNotesSize.stepped(40, by: 1), 40)
        // From the nearest, if the size kept is not one of them.
        XCTAssertEqual(PresenterNotesSize.stepped(18, by: 1), 20)
        XCTAssertEqual(PresenterNotesSize.stepped(100, by: -1), 34)
    }
}

final class PresentationRemoteMemoryTests: XCTestCase {
    private final class InMemorySecrets: PresenterSecretStorage {
        var items: [String: Data] = [:]
        func load() -> [String: Data] { items }
        func save(_ data: Data, for id: String) { items[id] = data }
        func delete(_ id: String) { items[id] = nil }
    }

    private var storage: InMemorySecrets!
    private var memory: PresentationRemoteMemory!
    private let secret = LampPresentationRemotePairing.generatePresenterSecret()
    private let deviceCode = LampPresentationRemotePairing.generateCode()

    override func setUp() {
        storage = InMemorySecrets()
        memory = PresentationRemoteMemory(storage: storage)
    }

    private func hint(_ challenge: String, secret: String? = nil) -> String {
        LampPresentationRemotePairing.presenterHint(secret: secret ?? self.secret, challenge: challenge)!
    }

    /// Paired once by QR code: what the presenter sent on accepting is kept.
    private func pairedOnce() -> RememberedPresenter {
        var flow = PresentationRemotePairingFlow(memory: memory)
        XCTAssertEqual(flow.challenge(hint: nil, challenge: "first"), .askForCode(notice: nil))
        XCTAssertEqual(flow.accepted(deviceCode: deviceCode, presenterSecret: secret, presenterName: "Study Mac"), .presenting)
        return memory.presenters[0]
    }

    func testAPresenterPairedByQRCodeIsRemembered() {
        let presenter = pairedOnce()
        XCTAssertEqual(presenter.name, "Study Mac")
        XCTAssertEqual(presenter.deviceCode, deviceCode)
        XCTAssertEqual(presenter.presenterSecret, secret)
    }

    func testARecognisedPresenterIsOfferedItsSavedCode() {
        let presenter = pairedOnce()
        var flow = PresentationRemotePairingFlow(memory: memory)
        XCTAssertEqual(flow.challenge(hint: hint("second"), challenge: "second"), .offer(presenter))
        XCTAssertEqual(flow.offered, presenter)
        XCTAssertEqual(flow.accepted(deviceCode: nil, presenterSecret: nil, presenterName: "Study Mac"), .presenting)
        XCTAssertEqual(memory.presenters, [presenter])
    }

    func testAPresenterNotRecognisedAsksForTheCode() {
        _ = pairedOnce()
        var flow = PresentationRemotePairingFlow(memory: memory)
        // No hint, an old Mac's; a hint from another secret, a Mac that has
        // forgotten its remotes; a hint for another challenge, replayed.
        XCTAssertEqual(flow.challenge(hint: nil, challenge: "c"), .askForCode(notice: nil))
        let other = LampPresentationRemotePairing.generatePresenterSecret()
        XCTAssertEqual(flow.challenge(hint: hint("c", secret: other), challenge: "c"), .askForCode(notice: nil))
        XCTAssertEqual(flow.challenge(hint: hint("yesterday"), challenge: "today"), .askForCode(notice: nil))
        XCTAssertEqual(flow.challenge(hint: "not base64 at all", challenge: "c"), .askForCode(notice: nil))
    }

    func testASavedCodeTurnedAwayIsForgottenAndPairedAgain() {
        _ = pairedOnce()
        for refuse in [
            { (flow: inout PresentationRemotePairingFlow) in flow.savedCodeUnanswered() },
            { (flow: inout PresentationRemotePairingFlow) in flow.rejected("Not paired.") },
            { (flow: inout PresentationRemotePairingFlow) in flow.unreadableReply() },
            { (flow: inout PresentationRemotePairingFlow) in flow.closedBeforeAccepted(byPresenter: true, reason: nil) },
        ] {
            if memory.presenters.isEmpty { _ = pairedOnce() }
            var flow = PresentationRemotePairingFlow(memory: memory)
            guard case .offer = flow.challenge(hint: hint("again"), challenge: "again") else {
                return XCTFail("the presenter was not recognised")
            }
            XCTAssertEqual(refuse(&flow), .pairAgain(notice: PresentationRemotePairingFlow.refusedNotice))
            XCTAssertTrue(memory.presenters.isEmpty, "a refused code is forgotten")
            // So the next connection asks for the QR code, and says why,
            // rather than offering the refused code again.
            var next = PresentationRemotePairingFlow(memory: memory)
            XCTAssertEqual(
                next.challenge(hint: hint("next"), challenge: "next", notice: PresentationRemotePairingFlow.refusedNotice),
                .askForCode(notice: PresentationRemotePairingFlow.refusedNotice)
            )
        }
    }

    func testAConnectionLostKeepsTheSavedCode() {
        let presenter = pairedOnce()
        var flow = PresentationRemotePairingFlow(memory: memory)
        _ = flow.challenge(hint: hint("lost"), challenge: "lost")
        XCTAssertEqual(flow.closedBeforeAccepted(byPresenter: false, reason: "The network is down."), .failed("The network is down."))
        XCTAssertEqual(memory.presenters, [presenter])
    }

    func testARefusalOfAQRCodeForgetsNothing() {
        let presenter = pairedOnce()
        var flow = PresentationRemotePairingFlow(memory: memory)
        _ = flow.challenge(hint: nil, challenge: "qr")
        XCTAssertEqual(flow.rejected("That pairing code is not correct."), .askForCode(notice: "That pairing code is not correct."))
        XCTAssertEqual(flow.closedBeforeAccepted(byPresenter: true, reason: nil), .failed(PresentationRemotePairingFlow.pairingFailed))
        XCTAssertEqual(memory.presenters, [presenter])
    }

    func testPairingTheSameMacAgainReplacesWhatWasKept() {
        let first = pairedOnce()
        let newer = LampPresentationRemotePairing.generateCode()
        memory.remember(name: "Study Mac", deviceCode: newer, presenterSecret: secret)
        XCTAssertEqual(memory.presenters.map(\.id), [first.id])
        XCTAssertEqual(memory.presenters.first?.deviceCode, newer)
        // A Mac that has forgotten its remotes has a new secret: a second entry.
        memory.remember(name: "Study Mac", deviceCode: newer, presenterSecret: LampPresentationRemotePairing.generatePresenterSecret())
        XCTAssertEqual(memory.presenters.count, 2)
    }

    func testAnAcceptanceWithoutAProperCodeKeepsNothing() {
        var flow = PresentationRemotePairingFlow(memory: memory)
        _ = flow.challenge(hint: nil, challenge: "c")
        XCTAssertEqual(flow.accepted(deviceCode: "short", presenterSecret: secret, presenterName: "Mac"), .presenting)
        XCTAssertEqual(flow.accepted(deviceCode: deviceCode, presenterSecret: nil, presenterName: "Mac"), .presenting)
        XCTAssertTrue(memory.presenters.isEmpty)
    }

    func testTheKeychainKeepsAndForgetsOnThisDeviceOnly() throws {
        let keychain = KeychainPresenterSecrets(service: "com.neus.Lamp-Bible.tests.\(UUID().uuidString)")
        let memory = PresentationRemoteMemory(storage: keychain)
        let kept = memory.remember(name: "Mac", deviceCode: deviceCode, presenterSecret: secret)
        XCTAssertEqual(memory.presenters, [kept])
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: kept.id,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        memory.forget(kept.id)
        XCTAssertTrue(memory.presenters.isEmpty)
    }
}

/// A writing's kind is whatever its writer named it, by any device and through
/// any route: a kind that is not one of the suggestions is kept, shown and
/// offered like the rest.
final class DevotionalOpenCategoryTests: XCTestCase {
    private func stored(category: String?) -> DevotionalEntry {
        var meta = DevotionalMeta(id: "W1", title: "Kept", created: 1, lastModified: 2)
        meta.categoryValue = category
        return DevotionalEntry(
            from: Devotional(meta: meta, content: .blocks([.paragraph("Body")])),
            moduleId: WritingCollection.id
        )
    }

    func testAKindOffTheListIsKeptAndShown() throws {
        let reread = try XCTUnwrap(stored(category: "lament").toDevotional())
        XCTAssertEqual(reread.meta.category, "lament")
        XCTAssertEqual(reread.meta.categoryName, "Lament")
        XCTAssertEqual(reread.meta.kindColor, .gray, "only a suggestion has a hue of its own")

        var edited = reread
        edited.meta.title = "Edited here"
        XCTAssertEqual(DevotionalEntry(from: edited, moduleId: WritingCollection.id).category, "lament")
    }

    /// A kind keeps its writer's capitals, which could not be put back.
    func testAKindKeepsItsCapitals() throws {
        let reread = try XCTUnwrap(stored(category: "Q&A").toDevotional())
        XCTAssertEqual(reread.meta.category, "Q&A")
        XCTAssertEqual(reread.meta.categoryName, "Q&A")
    }

    func testASuggestionKeepsItsHueAndCanBeChanged() throws {
        let reread = try XCTUnwrap(stored(category: "prayer").toDevotional())
        XCTAssertEqual(reread.meta.category, "prayer")
        XCTAssertEqual(reread.meta.kindColor, .pink)

        var changed = reread
        changed.meta.category = "study"
        XCTAssertEqual(DevotionalEntry(from: changed, moduleId: WritingCollection.id).category, "study")
    }

    /// Shown as exhortation everywhere, as the Mac has it, without an edit
    /// elsewhere in the writing rewriting what it was stored as.
    func testALegacySermonReadsAsAnExhortation() throws {
        let reread = try XCTUnwrap(stored(category: "sermon").toDevotional())
        XCTAssertEqual(reread.meta.category, "exhortation")
        XCTAssertEqual(reread.meta.categoryName, "Exhortation")
        XCTAssertEqual(reread.meta.kindColor, .blue)

        var edited = reread
        edited.meta.title = "Edited here"
        XCTAssertEqual(DevotionalEntry(from: edited, moduleId: WritingCollection.id).category, "sermon")
    }

    /// Clearing the field in an editor leaves a writing with no kind.
    func testBlankIsNoKind() {
        var meta = DevotionalMeta(title: "Kept", category: "study")
        meta.category = "  "
        XCTAssertNil(meta.category)
        XCTAssertNil(meta.categoryValue)
        XCTAssertNil(meta.categoryName)
    }

    /// An editor shows `categoryName`, so a field left alone must not write
    /// that form over how the kind was written.
    func testAnEditorOnlyChangesAKindThatWasChanged() {
        var meta = DevotionalMeta(title: "Kept")
        meta.categoryValue = "lament"
        meta.setCategory(fromField: "Lament")
        XCTAssertEqual(meta.categoryValue, "lament")

        meta.categoryValue = "sermon"
        meta.setCategory(fromField: "Exhortation")
        XCTAssertEqual(meta.categoryValue, "sermon", "shown as an exhortation, not renamed one")

        meta.setCategory(fromField: " Q&A ")
        XCTAssertEqual(meta.categoryValue, "Q&A")
        meta.setCategory(fromField: "q&a")
        XCTAssertEqual(meta.categoryValue, "q&a", "a change of capitals alone is still a change")
        meta.setCategory(fromField: "Q&A")
        XCTAssertEqual(meta.categoryValue, "Q&A")
        meta.setCategory(fromField: "STUDY")
        XCTAssertEqual(meta.categoryValue, "study", "a suggestion has one spelling")
        meta.setCategory(fromField: "")
        XCTAssertNil(meta.categoryValue)
    }

    /// The writing list filters in memory, on any spelling of a kind.
    func testAFilterFindsAKindHoweverItWasWritten() {
        func meta(_ category: String?) -> DevotionalMeta {
            var meta = DevotionalMeta(title: "Kept")
            meta.categoryValue = category
            return meta
        }
        let handouts = DevotionalFilterOptions(categories: ["Handout"])
        XCTAssertTrue(handouts.matchesCategory(of: meta("handout")))
        XCTAssertFalse(handouts.matchesCategory(of: meta("study")))
        XCTAssertFalse(handouts.matchesCategory(of: meta(nil)))
        XCTAssertTrue(DevotionalFilterOptions(categories: ["exhortation"]).matchesCategory(of: meta("sermon")))
        XCTAssertFalse(DevotionalFilterOptions(categories: [" "]).matchesCategory(of: meta(nil)))
    }

    /// Both importers once discarded any kind they did not know.
    func testImportingMarkdownKeepsAKindOffTheList() throws {
        let markdown = """
        ---
        id: "W1"
        title: "Kept"
        category: "lament"
        ---

        Body.
        """
        XCTAssertEqual(MarkdownDevotionalConverter.parseMarkdown(markdown)?.meta.category, "lament")

        let database = ModuleDatabase.shared
        let moduleID = "open-kinds-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleID, type: .devotional, name: "Imported", filePath: "imported.lamp"
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleID)
            try? database.deleteModule(id: moduleID)
        }
        XCTAssertEqual(try MarkdownConverter.importDevotionalsFromMarkdown(markdown, moduleId: moduleID), 1)
        XCTAssertEqual(try DevotionalStorage.shared.getUsedCategories(moduleId: moduleID), ["lament"])
    }

    /// Filters and the offered list hold every kind in the library, each
    /// once however it was written, and filtering finds them all.
    func testUsedKindsAreEachOneAndCanBeFilteredOn() throws {
        let database = ModuleDatabase.shared
        let moduleID = "open-kinds-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleID, type: .devotional, name: "Kinds", filePath: "kinds.lamp"
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: moduleID)
            try? database.deleteModule(id: moduleID)
        }
        for (id, category) in [
            ("A", "Study"), ("B", "study"), ("C", "sermon"), ("D", "exhortation"),
            ("E", "lament"), ("F", nil), ("G", "Handout"), ("H", "handout"),
        ] {
            var meta = DevotionalMeta(id: "\(moduleID)-\(id)", title: id)
            meta.categoryValue = category
            try database.saveDevotionalEntry(DevotionalEntry(
                from: Devotional(meta: meta, content: .blocks([.paragraph("Body")])), moduleId: moduleID
            ))
        }
        let storage = DevotionalStorage.shared
        XCTAssertEqual(
            try storage.getUsedCategories(moduleId: moduleID),
            ["exhortation", "Handout", "lament", "study"]
        )
        XCTAssertTrue(try storage.getUsedCategories().contains("lament"), "and so does the library's list")

        func titles(_ categories: Set<String>) throws -> [String] {
            try storage.getDevotionals(
                moduleId: moduleID, filter: DevotionalFilterOptions(categories: categories), sort: .titleAZ
            ).map(\.meta.title)
        }
        XCTAssertEqual(try titles(["study"]), ["A", "B"])
        XCTAssertEqual(try titles(["exhortation"]), ["C", "D"])
        XCTAssertEqual(try titles(["lament"]), ["E"])
        XCTAssertEqual(try titles(["handout"]), ["G", "H"])
    }

    /// A shared or exported writing carries it too, under the same key.
    func testJSONKeepsAKindOffTheListUnderItsKey() throws {
        let json = #"{"schemaVersion":"1.0","id":"W1","type":"devotional","title":"Kept","category":"lament"}"#
        let meta = try JSONDecoder().decode(DevotionalMeta.self, from: Data(json.utf8))
        XCTAssertEqual(meta.categoryValue, "lament")

        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)) as? [String: Any]
        XCTAssertEqual(written?["category"] as? String, "lament")
        XCTAssertNil(written?["categoryValue"])
    }
}

/// The phone's half of the settings bundle's plan progress. These touch the
/// app's user database, so each uses a plan of its own that no other test
/// knows, and leaves nothing chosen or finished behind.
final class PlanProgressTests: XCTestCase {
    private let plan = "lamp_test_\(UUID().uuidString.prefix(8).lowercased())"
    private var reading: String { "\(plan)_45_0_2026" }

    func testAMillisecondSurvivesBeingStoredAsADate() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.create(table: "completed_readings") { t in
                t.column("id", .text).primaryKey()
                t.column("plan_id", .text).notNull()
                t.column("year", .integer).notNull()
                t.column("completed_at", .datetime).notNull()
            }
        }
        for step in 0..<2_000 {
            let at = Int64(1_761_600_000_000) + Int64(step) * 7_919
            let row = CompletedReading(id: "row_\(step)_0_2026", completedAt: UserDatabase.date(milliseconds: at))
            try queue.write { try row.insert($0) }
            let stored = try queue.read { try CompletedReading.fetchOne($0, key: row.id) }
            XCTAssertEqual(stored.map { UserDatabase.milliseconds($0.completedAt) }, at)
        }
    }

    @MainActor
    func testATickAndAnUntickHereAreRecorded() throws {
        let database = UserDatabase.shared
        try database.addCompletedReading(reading)
        let row = try XCTUnwrap(database.syncSnapshot().readings.first { $0.id == reading })
        let ticked = try XCTUnwrap(database.planProgress()?.readings[reading])
        XCTAssertTrue(LampSyncPlanProgress.isSet(ticked))
        XCTAssertEqual(ticked.presentSince, UserDatabase.milliseconds(row.completedAt))

        try database.removeCompletedReading(reading)
        let unticked = try XCTUnwrap(database.planProgress()?.readings[reading])
        XCTAssertFalse(LampSyncPlanProgress.isSet(unticked))
    }

    @MainActor
    func testAnotherDevicesProgressIsAppliedAsAnOlderPhoneWouldWriteIt() throws {
        let database = UserDatabase.shared
        let at = UserDatabase.milliseconds(Date())
        var mac = LampSyncPlanProgress()
        mac.recordCompletion(reading, at: at)
        mac.recordSelection(plan, at: at)

        XCTAssertTrue(try database.applyPlanProgress(joining: [mac]))
        // Every field as an older phone writes it, plan_id included, so the
        // two copies of one tick never meet as a conflict.
        let row = try XCTUnwrap(database.syncSnapshot().readings.first { $0.id == reading })
        let expected = CompletedReading(id: reading, completedAt: UserDatabase.date(milliseconds: at))
        XCTAssertEqual(row.planId, expected.planId)
        XCTAssertEqual(row.year, expected.year)
        // In milliseconds, as the ledger compares them: a date read back from
        // the database can differ in its last binary digit from one made from
        // the same milliseconds.
        XCTAssertEqual(UserDatabase.milliseconds(row.completedAt), at)
        XCTAssertTrue(database.getSettings().planIds.contains(plan))
        XCTAssertFalse(try database.applyPlanProgress(joining: [mac]))

        mac.recordUncompletion(reading, at: at + 1_000)
        mac.recordDeselection(plan, at: at + 1_000)
        XCTAssertTrue(try database.applyPlanProgress(joining: [mac]))
        XCTAssertFalse(try database.syncSnapshot().readings.contains { $0.id == reading })
        XCTAssertFalse(database.getSettings().planIds.contains(plan))
    }

    @MainActor
    func testAnUntickFromAPhoneWithoutPlanProgressStays() throws {
        let database = UserDatabase.shared
        try database.addCompletedReading(reading)

        // The settings database an older phone published, without the tick.
        let others = try database.syncSnapshot().readings.filter { $0.id != reading }
        XCTAssertTrue(try database.syncCompletedReadings(with: others))

        // The ledger still held the tick; unrecorded, the untick would be
        // undone here and sent on as a tick.
        try database.applyPlanProgress(joining: [])
        XCTAssertFalse(try database.syncSnapshot().readings.contains { $0.id == reading })
        let mark = try XCTUnwrap(database.planProgress()?.readings[reading])
        XCTAssertFalse(LampSyncPlanProgress.isSet(mark))
    }
}

final class DictionarySearchTextTests: XCTestCase {
    func testTheTextIsTheDefinitionsNotTheJSONTheyAreStoredIn() {
        let json = #"[{"definition":{"text":"love, benevolence"},"shortDefinition":"love","gloss":"charity"},{"definition":"a love feast"}]"#
        let text = DictionarySearchText.text(fromSensesJSON: json)
        XCTAssertEqual(text, "love, benevolence • love • charity • a love feast")
        XCTAssertFalse(text.contains("definition"))
        XCTAssertEqual(DictionarySearchText.text(fromSensesJSON: "not json"), "")
        XCTAssertEqual(DictionarySearchText.text(fromSensesJSON: nil), "")
    }

    func testAnIndexIsLeftAloneUntilEveryColumnItIndexesIsThere() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            // As a fresh install has it at v27, before v31 adds the column.
            try db.execute(sql: """
                CREATE TABLE dictionary_entries (id TEXT PRIMARY KEY, lemma TEXT NOT NULL, senses_json TEXT);
                CREATE VIRTUAL TABLE dictionary_fts USING fts5(
                    lemma, senses_json, content='dictionary_entries', content_rowid='rowid');
                """)
            XCTAssertFalse(try ExternalContentSearchIndex.dictionary.exists(in: db))
            XCTAssertNoThrow(try ExternalContentSearchIndex.installTriggers(in: db))
            try db.execute(sql: "ALTER TABLE dictionary_entries ADD COLUMN search_text TEXT")
            // Nor until the index is made again in it, as v31 does.
            XCTAssertFalse(try ExternalContentSearchIndex.dictionary.exists(in: db))
            try db.execute(sql: "DROP TABLE dictionary_fts")
            try db.execute(sql: ExternalContentSearchIndex.dictionary.createIndexSQL(named: "dictionary_fts"))
            XCTAssertTrue(try ExternalContentSearchIndex.dictionary.exists(in: db))
        }
    }

    func testEntriesWithoutTextAreFilledAndFoundByTheirDefinitions() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE dictionary_entries (
                    id TEXT PRIMARY KEY, module_id TEXT, lemma TEXT NOT NULL, senses_json TEXT, search_text TEXT);
                """)
            try db.execute(sql: ExternalContentSearchIndex.dictionary.createIndexSQL(named: "dictionary_fts"))
            try ExternalContentSearchIndex.dictionary.installTriggers(in: db)
            try db.execute(sql: """
                INSERT INTO dictionary_entries (id, module_id, lemma, senses_json) VALUES
                    ('a', 'm', 'agape', '[{"definition":"love, esteem"}]'),
                    ('b', 'm', 'logos', '[{"definition":"word, speech"}]'),
                    ('c', 'm', 'empty', '[]')
                """)
        }

        XCTAssertEqual(try DictionarySearchText.fillMissing(in: queue, batch: 2), 3)
        XCTAssertEqual(try DictionarySearchText.fillMissing(in: queue), 0)
        try queue.read { db in
            func hits(_ query: String) throws -> [String] {
                try String.fetchAll(db, sql: """
                    SELECT d.id FROM dictionary_fts f JOIN dictionary_entries d ON f.rowid = d.rowid
                    WHERE dictionary_fts MATCH ? ORDER BY d.id
                    """, arguments: [query])
            }
            XCTAssertEqual(try hits("esteem"), ["a"])
            XCTAssertEqual(try hits("speech"), ["b"])
            // The JSON's field names are no longer indexed.
            XCTAssertEqual(try hits("definition"), [])
        }
    }
}

final class CommentaryFootnoteSearchTests: XCTestCase {
    /// A note on John 1:1 whose Greek a module keeps in its font encoding,
    /// with the Unicode it reads as.
    private static let noteJSON = #"""
        [{"id":"97","content":{"text":"Zuntz reads oJ lo/gos here","annotations":[{"type":"greek","start":12,"end":21,"text":"oJ lo/gos","data":{"unicode":"ὁ λόγος","sourceEncoding":"accordance-greek"}}]}}]
        """#

    /// The units table as v4 made it, with v32's column, and the index in
    /// every column it has now.
    private func makeCurrentSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE modules (id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL);
            CREATE TABLE commentary_units (
                id TEXT PRIMARY KEY, module_id TEXT NOT NULL, book INTEGER NOT NULL, chapter INTEGER,
                sv INTEGER NOT NULL, ev INTEGER, unit_type TEXT NOT NULL, level INTEGER, parent_id TEXT,
                title TEXT, suffix TEXT, introduction_json TEXT, translation_json TEXT, commentary_json TEXT,
                footnotes_json TEXT, search_text TEXT NOT NULL, order_index INTEGER NOT NULL DEFAULT 0,
                footnotes_text TEXT);
            """)
        try db.execute(sql: ExternalContentSearchIndex.commentary.createIndexSQL(named: "commentary_units_fts"))
        try ExternalContentSearchIndex.commentary.installTriggers(in: db)
    }

    private func hits(_ db: Database, _ query: String) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT c.id FROM commentary_units_fts f JOIN commentary_units c ON f.rowid = c.rowid
            WHERE commentary_units_fts MATCH ? ORDER BY c.id
            """, arguments: [query])
    }

    private func assertExact(_ db: Database, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(
            try Int.fetchOne(db, sql: "SELECT count(*) FROM commentary_units_fts_docsize"),
            try Int.fetchOne(db, sql: "SELECT count(*) FROM commentary_units"),
            "each unit indexed once", file: file, line: line
        )
        // With rank 1 the check compares the index with the content table.
        XCTAssertNoThrow(try db.execute(sql: """
            INSERT INTO commentary_units_fts(commentary_units_fts, rank) VALUES ('integrity-check', 1)
            """), "the index agrees with its units", file: file, line: line)
    }

    func testTheTextIsTheNotesNotTheJSONTheyAreStoredIn() {
        let json = #"[{"id":"1","content":{"text":"See Zuntz, 91","annotations":[{"type":"greek","start":0,"end":3,"text":"See","data":{"unicode":"Σεε","sourceEncoding":"accordance-greek"}}]}},{"id":"2","content":{"title":"Note","children":[{"text":"a table"},{"rows":[["x"]]}]}}]"#
        let text = CommentaryFootnoteSearchText.text(fromFootnotesJSON: json)
        XCTAssertEqual(text, "See Zuntz, 91 Note a table x")
        XCTAssertFalse(text.contains("accordance"))
        XCTAssertEqual(CommentaryFootnoteSearchText.text(fromFootnotesJSON: "not json"), "")
        XCTAssertEqual(CommentaryFootnoteSearchText.text(fromFootnotesJSON: nil), "")
    }

    func testAnOldIndexIsMadeAgainWithTheFootnotesAndKeptExact() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("commentary-footnotes-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            // As v4 made them, triggers and all.
            try db.execute(sql: """
                CREATE TABLE commentary_units (
                    id TEXT PRIMARY KEY, module_id TEXT NOT NULL, title TEXT,
                    footnotes_json TEXT, search_text TEXT NOT NULL);
                CREATE VIRTUAL TABLE commentary_units_fts USING fts5(
                    title, search_text, content='commentary_units', content_rowid='rowid');
                CREATE TRIGGER commentary_units_fts_insert AFTER INSERT ON commentary_units BEGIN
                    INSERT INTO commentary_units_fts(rowid, title, search_text)
                    VALUES (new.rowid, new.title, new.search_text);
                END;
                CREATE TRIGGER commentary_units_fts_update AFTER UPDATE ON commentary_units BEGIN
                    UPDATE commentary_units_fts SET title = new.title, search_text = new.search_text
                    WHERE rowid = new.rowid;
                END;
                CREATE TRIGGER commentary_units_fts_delete AFTER DELETE ON commentary_units BEGIN
                    DELETE FROM commentary_units_fts WHERE rowid = old.rowid;
                END;
                """)
            for unit in 0..<30 {
                try db.execute(
                    sql: "INSERT INTO commentary_units (id, module_id, title, footnotes_json, search_text) VALUES (?, 'NIC', ?, ?, ?)",
                    arguments: [
                        String(format: "u%02d", unit), "Unit \(unit)",
                        unit % 2 == 0 ? Self.noteJSON : nil, "unit \(unit) on grace",
                    ]
                )
            }
            // v32.
            try db.execute(sql: "ALTER TABLE commentary_units ADD COLUMN footnotes_text TEXT")
            // v27 and the repair pass it by until it is made again.
            XCTAssertFalse(try ExternalContentSearchIndex.commentary.exists(in: db))
            try ExternalContentSearchIndex.installTriggers(in: db)
            XCTAssertEqual(try String.fetchOne(db, sql: """
                SELECT sql FROM sqlite_master WHERE name = 'commentary_units_fts_insert'
                """)?.contains("footnotes_text"), false)
        }

        var options = SearchIndexRepair.Options()
        options.batchRows = 7
        XCTAssertTrue(try CommentaryFootnoteSearch.upgrade(queue, options: options, batch: 4))
        XCTAssertFalse(try CommentaryFootnoteSearch.upgrade(queue))

        try queue.write { db in
            XCTAssertEqual(try db.columns(in: "commentary_units_fts").map(\.name), ["title", "search_text", "footnotes_text"])
            XCTAssertTrue(try ExternalContentSearchIndex.commentary.exists(in: db))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM commentary_units WHERE footnotes_text IS NULL"), 0)
            XCTAssertEqual(try hits(db, "Zuntz").count, 15)
            XCTAssertEqual(try hits(db, "grace").count, 30)
            try assertExact(db)

            // And its triggers keep it so.
            try db.execute(sql: "UPDATE commentary_units SET footnotes_text = 'Metzger agrees' WHERE id = 'u00'")
            try db.execute(sql: "UPDATE commentary_units SET search_text = 'unit 1 on mercy' WHERE id = 'u01'")
            try db.execute(sql: "DELETE FROM commentary_units WHERE id = 'u02'")
            try db.execute(sql: """
                INSERT INTO commentary_units (id, module_id, title, search_text, footnotes_text)
                VALUES ('u99', 'NIC', 'Unit 99', 'unit 99', 'Zuntz again')
                """)
            try assertExact(db)
            XCTAssertEqual(try hits(db, "Metzger"), ["u00"])
            XCTAssertEqual(try hits(db, "mercy"), ["u01"])
            XCTAssertEqual(try hits(db, "Zuntz").count, 14)
            XCTAssertEqual(try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE name LIKE '%_stale%' OR name LIKE '%_rebuild%'
                """), [])
        }
    }

    func testAnOldIndexLeftHalfDroppedIsClearedByTheNextLaunch() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try makeCurrentSchema(db)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE commentary_units_fts_stale USING fts5(
                    title, search_text, content='commentary_units', content_rowid='rowid')
                """)
        }
        XCTAssertFalse(try CommentaryFootnoteSearch.upgrade(queue))
        XCTAssertFalse(try queue.read { try $0.tableExists("commentary_units_fts_stale") })
    }

    /// A standalone module's units are named for it, and so are the parents
    /// they name, or a child would point at a unit no longer there.
    func testAStandaloneModulesUnitsKeepTheirParents() throws {
        let queue = try DatabaseQueue()
        try queue.writeWithoutTransaction { db in
            try makeCurrentSchema(db)
            try db.execute(sql: "ATTACH DATABASE ':memory:' AS today")
            try db.execute(sql: """
                CREATE TABLE today.commentary_units (
                    id TEXT, book INTEGER, chapter INTEGER, sv INTEGER, ev INTEGER, unit_type TEXT, level INTEGER,
                    parent_id TEXT, title TEXT, suffix TEXT, introduction_json TEXT, translation_json TEXT,
                    commentary_json TEXT, footnotes_json TEXT, search_text TEXT, order_index INTEGER,
                    footnotes_text TEXT NOT NULL DEFAULT '');
                INSERT INTO today.commentary_units (id, book, sv, unit_type, parent_id, search_text, order_index)
                VALUES ('43:section:1', 43, 43001001, 'section', NULL, 'In the beginning', 0),
                       ('43:pericope:1:2', 43, 43001001, 'pericope', '43:section:1', 'was the Word', 1);
                """)
            try ModuleSyncManager.copyCommentaryUnits(from: "today", standaloneModuleId: "NIC", in: db)

            let rows = try Row.fetchAll(db, sql: "SELECT id, parent_id FROM commentary_units ORDER BY id")
            XCTAssertEqual(rows.map { $0["id"] as String }, ["NIC:43:pericope:1:2", "NIC:43:section:1"])
            XCTAssertEqual(rows.map { $0["parent_id"] as String? }, ["NIC:43:section:1", nil])
        }
    }

    func testAnImportCarriesAModulesNoteTextAndWritesItForAnOlderOne() throws {
        let queue = try DatabaseQueue()
        try queue.writeWithoutTransaction { db in
            try makeCurrentSchema(db)
            // A standalone module of today: its units have no module of their own.
            try db.execute(sql: "ATTACH DATABASE ':memory:' AS today")
            try db.execute(sql: """
                CREATE TABLE today.commentary_units (
                    id TEXT, book INTEGER, chapter INTEGER, sv INTEGER, ev INTEGER, unit_type TEXT, level INTEGER,
                    parent_id TEXT, title TEXT, suffix TEXT, introduction_json TEXT, translation_json TEXT,
                    commentary_json TEXT, footnotes_json TEXT, search_text TEXT, order_index INTEGER,
                    footnotes_text TEXT NOT NULL DEFAULT '');
                INSERT INTO today.commentary_units (id, book, sv, unit_type, footnotes_json, search_text, order_index, footnotes_text)
                VALUES ('43:pericope:1:2', 43, 43001001, 'pericope', '[]', 'In the beginning', 0, 'as the module wrote it');
                """)
            try ModuleSyncManager.copyCommentaryUnits(from: "today", standaloneModuleId: "NIC", in: db)

            // One from before the column, in the traditional layout.
            try db.execute(sql: "ATTACH DATABASE ':memory:' AS older")
            try db.execute(sql: """
                CREATE TABLE older.commentary_units (
                    id TEXT, module_id TEXT, book INTEGER, chapter INTEGER, sv INTEGER, ev INTEGER, unit_type TEXT,
                    level INTEGER, parent_id TEXT, title TEXT, suffix TEXT, introduction_json TEXT,
                    translation_json TEXT, commentary_json TEXT, footnotes_json TEXT, search_text TEXT,
                    order_index INTEGER);
                """)
            try db.execute(sql: """
                INSERT INTO older.commentary_units (id, module_id, book, sv, unit_type, footnotes_json, search_text, order_index)
                VALUES ('OLD:1', 'OLD', 43, 43001001, 'pericope', ?, 'In the beginning', 0)
                """, arguments: [Self.noteJSON])
            try ModuleSyncManager.copyCommentaryUnits(from: "older", standaloneModuleId: nil, in: db)

            let rows = try Row.fetchAll(db, sql: "SELECT id, module_id, footnotes_text FROM commentary_units ORDER BY id")
            XCTAssertEqual(rows.map { $0["id"] as String }, ["NIC:43:pericope:1:2", "OLD:1"])
            XCTAssertEqual(rows.map { $0["module_id"] as String }, ["NIC", "OLD"])
            XCTAssertEqual(rows.map { $0["footnotes_text"] as String }, ["as the module wrote it", "Zuntz reads oJ lo/gos here"])
            XCTAssertEqual(try hits(db, "Zuntz"), ["OLD:1"])
            try assertExact(db)
        }
    }

    /// Core searches the phone's own database: a unit found only by its note
    /// shows the note, its Greek as read, and opens as the unit it is.
    func testCommentaryIsSearchedByCoreInThePhonesDatabase() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try makeCurrentSchema(db)
            try db.execute(sql: """
                INSERT INTO modules (id, type, name) VALUES
                    ('NIC', 'commentary', 'The Gospel of John'), ('OTHER', 'commentary', 'Another'),
                    ('NOTES', 'notes', 'My Notes')
                """)
            try db.execute(sql: """
                INSERT INTO commentary_units
                (id, module_id, book, chapter, sv, unit_type, title, commentary_json, footnotes_json, search_text, footnotes_text)
                VALUES ('NIC:43:pericope:1:2', 'NIC', 43, 1, 43001001, 'pericope', 'The Word',
                        '{"text":"In the beginning was the word of God"}', ?,
                        'The Word\nIn the beginning was the word of God', 'Zuntz reads oJ lo/gos here')
                """, arguments: [Self.noteJSON])
            try db.execute(sql: """
                INSERT INTO commentary_units (id, module_id, book, chapter, sv, unit_type, search_text, footnotes_text)
                VALUES ('OTHER:1', 'OTHER', 43, 1, 43001001, 'pericope', 'Zuntz again', '')
                """)
        }

        func search(_ text: String, in modules: Set<String>? = nil) throws -> [ModuleSearchResult] {
            var filter = ModuleSearchFilter()
            filter.moduleIds = modules
            return try queue.read { db in
                try ModuleSearch.commentaryResults(in: db, query: LampSearchQuery(text), filter: filter, limit: 10)
            }
        }
        let note = try XCTUnwrap(try search("Zuntz", in: ["NIC"]).first)
        XCTAssertEqual(try search("Zuntz", in: ["NIC"]).count, 1, "the other commentary isn't asked")
        XCTAssertEqual(note.id, "NIC:43:pericope:1:2")
        XCTAssertEqual(note.moduleId, "NIC")
        XCTAssertEqual(note.moduleName, "The Gospel of John")
        XCTAssertEqual(note.verseId, 43001001)
        XCTAssertTrue(note.snippet.contains("<mark>Zuntz</mark>"), note.snippet)
        XCTAssertTrue(note.snippet.contains("ὁ λόγος"), note.snippet)
        XCTAssertFalse(note.snippet.contains("lo/gos"), note.snippet)
        XCTAssertEqual(Set(try search("Zuntz").map(\.moduleId)), ["NIC", "OTHER"])

        // Where the text holds the words, it is what shows.
        let body = try XCTUnwrap(try search("beginning").first)
        XCTAssertTrue(body.snippet.contains("<mark>beginning</mark>"), body.snippet)
        XCTAssertFalse(body.snippet.contains("Zuntz"), body.snippet)
    }
}

/// The phone's databases searched by core, as the Mac searches its own.
final class CoreModuleSearchTests: XCTestCase {
    /// The user's dictionaries are searched by core, as the Mac's and the
    /// bundle's are: the entry keyed by what was typed first, a typed word
    /// where a word starts, `*` within one, Greek with its accents aside.
    func testDictionariesAreSearchedByCoreInThePhonesDatabase() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, file_path) VALUES
                    ('lex', 'dictionary', 'My Lexicon', 'lex.lamp'), ('other', 'dictionary', 'Other', 'other.lamp');
                INSERT INTO dictionary_entries
                    (id, module_id, key, lemma, transliteration, pronunciation, senses_json, search_text) VALUES
                    ('lex:G25', 'lex', 'G25', 'ἀγαπάω', 'agapaō', NULL, '[{"definition":"to love"}]', 'to love'),
                    ('lex:G27', 'lex', 'G27', 'ἀγαπητός', 'agapētos', NULL, '[{"definition":"beloved"}]', 'beloved'),
                    ('lex:G26', 'lex', 'G26', 'ἀγάπη', 'agapē', NULL, '[{"definition":"love, goodwill"}]', 'love, goodwill'),
                    ('other:1', 'other', 'love', 'love', NULL, NULL, '[{"definition":"affection"}]', 'affection');
                """)
        }
        func search(_ text: String, _ modules: Set<String>? = nil) throws -> [String] {
            var filter = ModuleSearchFilter()
            filter.moduleIds = modules
            return try store.dictionaries.searchEntries(query: LampSearchQuery(text), filter: filter, limit: 10).map(\.id)
        }
        XCTAssertEqual(try search("love", ["lex"]), ["lex:G25", "lex:G26"], "not beloved")
        XCTAssertEqual(try search("*love", ["lex"]), ["lex:G25", "lex:G26", "lex:G27"])
        XCTAssertEqual(try search("love", ["other"]), ["other:1"], "keyed by what was typed")
        XCTAssertEqual(try search("αγαπη", ["lex"]), ["lex:G26", "lex:G27"], "headwords it starts, accents set aside")
        XCTAssertEqual(Set(try search("love")), ["lex:G25", "lex:G26", "other:1"], "each dictionary heard from")
    }

    /// Verses are searched by core, each translation keeping its own best,
    /// and `*faith` finds "unfaithful" by reading the text until the phone
    /// has listed its index's words, and through them after.
    func testVersesAreSearchedByCoreEachTranslationKeepingItsBest() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translations (id TEXT PRIMARY KEY, name TEXT NOT NULL, abbreviation TEXT NOT NULL);
                CREATE TABLE translation_verses (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, translation_id TEXT NOT NULL, ref INTEGER NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, verse INTEGER NOT NULL, text TEXT NOT NULL);
                CREATE VIRTUAL TABLE translation_verses_fts USING fts5(
                    text, content='translation_verses', content_rowid='id', tokenize='unicode61 remove_diacritics 2');
                INSERT INTO translations VALUES ('KJV', 'King James Version', 'KJV'), ('WEB', 'World English Bible', 'WEB');
                INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text) VALUES
                    ('KJV', 58011001, 58, 11, 1, 'Now faith is the substance of things hoped for.'),
                    ('KJV', 58011006, 58, 11, 6, 'But without faith it is impossible to please him.'),
                    ('KJV', 40025021, 40, 25, 21, 'Well done, thou good and faithful servant.'),
                    ('KJV', 40017017, 40, 17, 17, 'O faithless and perverse generation.'),
                    ('WEB', 58011001, 58, 11, 1, 'Now faith is assurance of things hoped for.'),
                    ('WEB', 45001017, 45, 1, 17, 'The righteous shall live by faith.');
                INSERT INTO translation_verses_fts(translation_verses_fts) VALUES('rebuild');
                """)
        }
        let one = try queue.read { db in
            try TranslationVerseSearch.results(in: db, query: LampSearchQuery("faith"), translationIds: nil, bookRange: nil, limit: 1)
        }
        XCTAssertEqual(Set(one.map(\.translationId)), ["KJV", "WEB"], "each translation heard from")
        XCTAssertEqual(one.first { $0.translationId == "WEB" }?.translationName, "World English Bible")
        XCTAssertTrue(one.allSatisfy { $0.snippet.contains("<mark>faith</mark>") })

        func within() throws -> Set<Int> {
            Set(try queue.read { db in
                try TranslationVerseSearch.results(
                    in: db, query: LampSearchQuery("*faith"), translationIds: ["KJV"], bookRange: nil, limit: 10
                )
            }.map(\.ref))
        }
        XCTAssertEqual(try within(), [58_011_001, 58_011_006, 40_025_021, 40_017_017], "by reading the text")
        XCTAssertEqual(try SearchWordLists.refresh(queue), 1)
        XCTAssertEqual(try within(), [58_011_001, 58_011_006, 40_025_021, 40_017_017], "through the index's words")
        XCTAssertEqual(try SearchWordLists.refresh(queue), 0, "a list as its index now is is kept")

        let plain = try queue.read { db in
            try TranslationVerseSearch.results(
                in: db, query: LampSearchQuery("faith"), translationIds: ["KJV"], bookRange: 58...58, limit: 10
            )
        }
        XCTAssertEqual(Set(plain.map(\.ref)), [58_011_001, 58_011_006], "a typed word starts one, in the books asked")

        try queue.write { db in
            try db.execute(sql: "INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text) VALUES ('KJV', 62005004, 62, 5, 4, 'Even our faith.')")
            try db.execute(sql: "INSERT INTO translation_verses_fts(rowid, text) VALUES (last_insert_rowid(), 'Even our faith.')")
        }
        XCTAssertEqual(try within().count, 5, "an index written since is read as text")
        XCTAssertEqual(try SearchWordLists.refresh(queue), 1, "and listed again")
    }

    func testBooksAreSearchedByCoreInThePhonesDatabase() throws {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO modules (id, type, name, file_path) VALUES
                    ('mere', 'book', 'Mere Christianity', 'mere.lamp'), ('other', 'book', 'Another Book', 'other.lamp');
                INSERT INTO book_modules (id, title, language, schema_version) VALUES
                    ('mere', 'Mere Christianity', 'en', '1.0'), ('other', 'Another Book', 'en', '1.0');
                INSERT INTO book_sections (id, module_id, section_id, section_type, title, subtitle, depth,
                                           order_index, content_json, key_scriptures_json, search_text) VALUES
                    ('mere:hope', 'mere', 'hope', 'chapter', 'Hope', 'Book 3, Chapter 10', 0, 0, '[]',
                     '[{"sv":58011001,"label":"Heb 11:1"}]', 'Aim at Heaven.'),
                    ('other:1', 'other', '1', 'chapter', 'One', NULL, 0, 0, '[]', NULL, 'Hope elsewhere.');
                """)
        }
        let search = ModuleSearch(database: store)
        let filter = ModuleSearchFilter(types: [.book], moduleIds: ["mere"])
        let hits = try search.search(query: "hope", filter: filter, limit: 10)
        XCTAssertEqual(hits.map(\.id), ["mere:hope"], "the section, as the book opens at it; the other book isn't asked")
        XCTAssertEqual(hits.first?.title, "Hope: Book 3, Chapter 10")
        XCTAssertEqual(hits.first?.moduleName, "Mere Christianity")
        XCTAssertEqual(hits.first?.verseId, 58_011_001)
        XCTAssertEqual(hits.first?.moduleType, .book)

        // Whether a section holds the words together comes from core, for
        // the phone's merge to rank by.
        let together = try search.search(query: "aim at heaven", filter: filter, limit: 10)
        XCTAssertEqual(together.map(\.id), ["mere:hope"])
        XCTAssertEqual(together.first?.holdsPhrase, true)
        XCTAssertEqual(hits.first?.holdsPhrase, false, "one word is no phrase")

        XCTAssertTrue(try XCTUnwrap(together.first).snippet.contains("<mark>"))
        XCTAssertNil(together.first?.unsnipped)
    }

    func testNotesAreSearchedByCoreInThePhonesDatabase() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE modules (id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL);
                CREATE TABLE note_entries (
                    id TEXT PRIMARY KEY, module_id TEXT NOT NULL, verse_id INTEGER NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, verse INTEGER NOT NULL,
                    title TEXT, content TEXT NOT NULL, search_text TEXT);
                CREATE VIRTUAL TABLE note_fts USING fts5(
                    title, search_text, content='note_entries', content_rowid='rowid');
                INSERT INTO modules (id, type, name) VALUES ('mine', 'notes', 'Study Notes'), ('theirs', 'notes', 'Other');
                INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, title, content, search_text) VALUES
                    ('n1', 'mine', 43003016, 43, 3, 16, NULL, 'For God so loved.', 'For God so loved. Compare Zuntz.'),
                    ('n2', 'theirs', 43003017, 43, 3, 17, NULL, 'Zuntz again.', 'Zuntz again.');
                INSERT INTO note_fts(note_fts) VALUES('rebuild');
                """)
        }
        var filter = ModuleSearchFilter()
        filter.moduleIds = ["mine"]
        let hits = try queue.read { db in
            try ModuleSearch.noteResults(in: db, query: LampSearchQuery("zuntz"), filter: filter, limit: 10)
        }
        XCTAssertEqual(hits.map(\.id), ["n1"], "the note, as its sheet opens it; the other notes aren't asked")
        XCTAssertEqual(hits.first?.moduleName, "Study Notes")
        XCTAssertEqual(hits.first?.verseId, 43_003_016)
        XCTAssertEqual(hits.first?.title, "John 3:16")
        XCTAssertTrue(hits.first?.snippet.contains("<mark>Zuntz</mark>") == true, "found by its footnote, shown by it")
    }

    func testQuizzesAreSearchedByCoreInThePhonesDatabase() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE quiz_modules (id TEXT PRIMARY KEY, name TEXT NOT NULL);
                CREATE TABLE quiz_questions (
                    id INTEGER PRIMARY KEY, quiz_module_id TEXT NOT NULL, day INTEGER NOT NULL, sv INTEGER NOT NULL,
                    ev INTEGER NOT NULL, age_group TEXT NOT NULL, question_index INTEGER NOT NULL,
                    question_json TEXT NOT NULL, answer_json TEXT NOT NULL, theme TEXT);
                INSERT INTO quiz_modules (id, name) VALUES ('daily', 'Daily Quiz');
                INSERT INTO quiz_questions (id, quiz_module_id, day, sv, ev, age_group, question_index, question_json, answer_json) VALUES
                    (7, 'daily', 1, 1001001, 1001002, 'adult', 0, '{"text":"Who made the world?"}', '{"text":"God, our hope."}');
                """)
        }
        let hits = try queue.read { db in
            try ModuleSearch.quizResults(in: db, source: "user", query: LampSearchQuery("hope"), filter: ModuleSearchFilter(), limit: 10)
        }
        XCTAssertEqual(hits.map(\.id), ["quiz:user:daily:7"], "the question, in the database its sheet reads it from")
        XCTAssertEqual(hits.first?.title, "Who made the world?")
        XCTAssertEqual(hits.first?.moduleName, "Daily Quiz")
        XCTAssertEqual(hits.first?.verseId, 1_001_001)
    }

    func testWritingsAreSearchedByCoreWithTheirDateAndTags() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE modules (id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL);
                CREATE TABLE devotional_entries (
                    id TEXT PRIMARY KEY, module_id TEXT NOT NULL, title TEXT NOT NULL, subtitle TEXT, author TEXT,
                    date TEXT, tags TEXT, category TEXT, series_name TEXT, series_order INTEGER,
                    key_scriptures_json TEXT, summary_json TEXT, content_json TEXT NOT NULL, search_text TEXT);
                CREATE VIRTUAL TABLE devotional_entries_fts USING fts5(id UNINDEXED, title, search_text);
                INSERT INTO modules (id, type, name) VALUES ('mine', 'devotional', 'My Writing');
                INSERT INTO devotional_entries (id, module_id, title, subtitle, date, tags, category, content_json, search_text) VALUES
                    ('w1', 'mine', 'Abiding', 'John 15', '2026-02-01', 'Prayer, Fruit', 'Reflection',
                     '[{"type":"paragraph","content":{"text":"Abide in the vine."}}]', 'Abiding John 15 Abide in the vine.'),
                    ('w2', 'mine', 'Vines', NULL, '2026-02-02', 'Gardens', 'Study',
                     '[{"type":"paragraph","content":{"text":"The vine and its branches."}}]', 'Vines The vine and its branches.');
                INSERT INTO devotional_entries_fts(id, title, search_text) SELECT id, title, search_text FROM devotional_entries;
                """)
        }
        var filter = ModuleSearchFilter()
        filter.tags = ["prayer"]
        let hits = try queue.read { db in
            try ModuleSearch.devotionalResults(in: db, query: LampSearchQuery("vine"), filter: filter, limit: 10)
        }
        XCTAssertEqual(hits.map(\.id), ["w1"], "the writing, as its sheet opens it, by the tag asked for")
        XCTAssertEqual(hits.first?.title, "Abiding: John 15")
        XCTAssertEqual(hits.first?.monthDay, "2026-02-01")
        XCTAssertEqual(hits.first?.tags, ["Prayer", "Fruit"])
        XCTAssertTrue(hits.first?.snippet.contains("<mark>vine</mark>") == true, hits.first?.snippet ?? "")
    }
}

final class SearchAuditFixTests: XCTestCase {
    func testAKeyInACommaJoinedTagIsCountedAndListed() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translations (id TEXT PRIMARY KEY, name TEXT, abbreviation TEXT);
                CREATE TABLE translation_verses (
                    id INTEGER PRIMARY KEY, translation_id TEXT, ref INTEGER, book INTEGER,
                    chapter INTEGER, verse INTEGER, text TEXT, annotations_json TEXT);
                INSERT INTO translations VALUES ('KJVs', 'King James', 'KJV');
                """)
            let verses: [(Int, String, String)] = [
                (1_001_001, "between the light", #"[{"type":"strongs","start":0,"end":7,"data":{"strongs":"H996,H914"}}]"#),
                (1_001_002, "between them", #"[{"type":"strongs","start":0,"end":7,"data":{"strongs":"H996"}}]"#),
                (1_001_003, "and divided", #"[{"type":"strongs","start":4,"end":11,"data":{"strongs":"H9960"}}]"#),
            ]
            for (ref, text, annotations) in verses {
                try db.execute(
                    sql: """
                        INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text, annotations_json)
                        VALUES ('KJVs', ?, 1, 1, ?, ?, ?)
                        """,
                    arguments: [ref, ref % 1000, text, annotations]
                )
            }
        }

        try queue.read { db in
            // Both verses holding H996, the comma-joined tag's included; not
            // H9960, whose number only starts the same.
            XCTAssertEqual(try StrongsVerseQuery.count(in: db, translationId: "KJVs", key: "H996"), 2)
            let verses = try StrongsVerseQuery.verses(
                in: db, translationId: "KJVs", key: "H996", bookRange: nil, limit: 10
            )
            XCTAssertEqual(verses.map(\.ref), [1_001_001, 1_001_002])
            XCTAssertTrue(verses.first?.snippet.contains("<mark>between</mark>") == true)
            XCTAssertEqual(try StrongsVerseQuery.verses(
                in: db, translationId: "KJVs", key: "H996", bookRange: nil, limit: 1
            ).count, 1)
        }
    }

    func testABundledDictionaryIsFoundByItsDefinitionsNotItsFieldNames() throws {
        let bundled = BundledModuleDatabase.shared
        try XCTSkipUnless(bundled.available, "No bundled database in this build")
        let love = try bundled.searchDictionaryEntries(query: "love", moduleId: "strongs_greek", limit: 500)
        XCTAssertTrue(love.contains { $0.key == "G26" }, "G26 is found through its definition")
        XCTAssertTrue(try bundled.searchDictionaryEntries(query: "definition", moduleId: "strongs_greek").isEmpty)
        let accentless = try bundled.searchDictionaryEntries(query: "αγαπη", moduleId: "strongs_greek")
        XCTAssertTrue(accentless.contains { $0.key == "G26" }, "Greek is matched with its accents set aside")
    }

    func testTheBundledCommentariesAreSearched() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.commentary]
        let results = try ModuleSearch.shared.search(query: "love", filter: filter, limit: 20)
        XCTAssertTrue(results.contains { $0.moduleId == "tske" || $0.moduleId == "crossrefs" })
        // Found without their snippets, the kept ones have them cut from the
        // database they came from, not the stand-in they were ranked by.
        let standIn = LampModuleSearch.rankingSnippet(for: LampSearchQuery("love"))
        XCTAssertTrue(results.allSatisfy { $0.unsnipped == nil && $0.snippet != standIn })
        XCTAssertTrue(ModuleSearch.shared.getSearchableModules().contains { $0.id == "tske" && $0.type == .commentary })
    }

    func testAPageIsSharedAmongTheKindsThatMatched() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.translation, .commentary]
        let page = try ModuleSearch.shared.searchByKind(query: "love", filter: filter, limit: 4)
        XCTAssertEqual(page.results.count, 4)
        XCTAssertEqual(Set(page.results.map(\.moduleType)), [.translation, .commentary], "a common word's verses can't take every place")
        XCTAssertEqual(page.moreIn, [.translation, .commentary])

        // One type alone has the page to itself, and still says it has more.
        filter.types = [.commentary]
        let alone = try ModuleSearch.shared.searchByKind(query: "love", filter: filter, limit: 4)
        XCTAssertEqual(alone.results.count, 4)
        XCTAssertEqual(alone.moreIn, [.commentary])
    }

    /// A search by key alone has no words to rank by: the translations take
    /// turns, each in its own order, as the Mac's do, rather than one's
    /// verses coming in a block before the next's.
    func testTheTranslationsOfAKeySearchTakeTurns() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.translation]
        filter.strongsKey = "G26"
        let page = try ModuleSearch.shared.searchByKind(query: "", filter: filter, limit: 30)
        let translations = Set(page.results.map(\.moduleId))
        XCTAssertGreaterThan(translations.count, 1)
        XCTAssertEqual(
            Set(page.results.prefix(translations.count).map(\.moduleId)), translations,
            "a verse from each before a second from any"
        )
    }

    /// What core is asked: the translations named ahead of the modules
    /// chosen for words, and colours alone only where the filter says so.
    func testTheRequestKeepsThePhonesFilterRules() {
        var filter = ModuleSearchFilter()
        filter.translationIds = ["KJVs"]
        filter.moduleIds = ["tske"]
        XCTAssertEqual(ModuleSearch.request(query: "love", filter: filter).moduleIDs, ["tske", "KJVs"])
        XCTAssertEqual(ModuleSearch.request(query: "", filter: filter).moduleIDs, ["tske"], "a key search never took them")
        filter.moduleIds = nil
        XCTAssertNil(ModuleSearch.request(query: "love", filter: filter).moduleIDs)

        filter.highlightColors = ["#FFEB3B"]
        XCTAssertNil(ModuleSearch.request(query: "", filter: filter).highlightColors)
        filter.highlightColorOnly = true
        XCTAssertEqual(ModuleSearch.request(query: "", filter: filter).highlightColors, ["#FFEB3B"])
    }

    /// Translations the filter names are searched for words even where the
    /// modules chosen leave them out, as before core gathered the search.
    func testNamedTranslationsAreSearchedAheadOfTheModulesChosen() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.translation]
        filter.translationIds = [bundledID("KJVs"), bundledID("ASVs")]
        filter.moduleIds = [bundledID("KJVs")]
        let overlapping = try ModuleSearch.shared.searchByKind(query: "lovingkindness", filter: filter, limit: 50)
        XCTAssertEqual(Set(overlapping.results.map(\.moduleId)), [bundledID("KJVs"), bundledID("ASVs")])
        filter.moduleIds = ["tske"]
        let apart = try ModuleSearch.shared.searchByKind(query: "lovingkindness", filter: filter, limit: 50)
        XCTAssertEqual(Set(apart.results.map(\.moduleId)), [bundledID("KJVs"), bundledID("ASVs")])
    }

    func testABibleRowMarksEveryWordTheSearchMatched() {
        let marked = LampSearchQuery("faith works").markedSnippet("Faith without works is dead", limit: 120)
        XCTAssertEqual(marked, "<mark>Faith</mark> without <mark>works</mark> is dead")
        // Cut around the first mark, with an ellipsis where text is left out.
        let long = String(repeating: "word ", count: 60) + "<mark>faith</mark> at last"
        let text = SearchResultRow.snippetText(fromMarked: long, limit: 40)
        XCTAssertNotNil(text)
    }
}

final class SearchFeatureTests: XCTestCase {
    func testTheTwoOldHistoriesBecomeOneWithTheirFilters() throws {
        let bible = try JSONEncoder().encode([
            SearchHistoryEntry(query: "faith", mode: .text, translationId: "KJVs"),
            SearchHistoryEntry(query: "g26", mode: .strongs, translationId: "KJVs"),
        ])
        let module = try JSONEncoder().encode([
            ModuleSearchHistoryEntry(query: "grace", searchMode: .text, moduleIds: ["strongs-greek"], tags: ["Prayer"]),
            ModuleSearchHistoryEntry(query: "H430", searchMode: .strongsKey, moduleIds: nil, tags: []),
        ])
        let entries = SearchHistoryStore.legacyEntries(bible: bible, module: module)

        // Taken in turn, the newest of each first.
        XCTAssertEqual(entries.map { $0.strongsKey ?? $0.query }, ["faith", "grace", "G26", "H430"])
        XCTAssertTrue(entries[0].searchedAt > entries[1].searchedAt)
        XCTAssertEqual(entries[0].kinds, [.translation])
        XCTAssertEqual(entries[0].translationID, "KJVs")
        XCTAssertNil(entries[1].kinds)
        XCTAssertEqual(entries[1].moduleIDs, ["strongs-greek"])
        XCTAssertEqual(entries[1].devotionalCriteria?.tags, ["Prayer"])
        XCTAssertTrue(SearchHistoryStore.isBibleSearch(entries[2]))
        XCTAssertEqual(entries[2].query, "")
        XCTAssertFalse(SearchHistoryStore.isBibleSearch(entries[3]))
        XCTAssertEqual(entries[3].kinds, [.dictionary, .translation])
    }

    func testTheOldHistoriesMoveOnceAndAClearedHistoryStaysCleared() throws {
        let suite = "SearchFeatureTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        // The first format of all, plain strings; "a" says too little to keep.
        defaults.set(try JSONEncoder().encode(["love", "a", "hope"]), forKey: SearchHistoryStore.legacyBibleKey)
        SearchHistoryStore.migrateLegacy(in: defaults)
        let moved = LampSearchHistory.decoded(from: try XCTUnwrap(defaults.data(forKey: SearchHistoryStore.key)))
        XCTAssertEqual(moved.entries.map(\.query), ["love", "hope"])
        XCTAssertNil(defaults.data(forKey: SearchHistoryStore.legacyBibleKey))

        defaults.set(LampSearchHistory().encoded(), forKey: SearchHistoryStore.key)
        SearchHistoryStore.migrateLegacy(in: defaults)
        let cleared = LampSearchHistory.decoded(from: try XCTUnwrap(defaults.data(forKey: SearchHistoryStore.key)))
        XCTAssertTrue(cleared.entries.isEmpty)
    }

    func testBookRangesAreNamedForTheMenuAndTheTitle() {
        XCTAssertEqual(SearchBookRange.name(of: nil), "All Books")
        XCTAssertEqual(SearchBookRange.name(of: 1...39), "Old Testament")
        XCTAssertEqual(SearchBookRange.name(of: 40...66), "New Testament")
        XCTAssertNil(SearchBookRange.shortName(of: nil))
        XCTAssertEqual(SearchBookRange.shortName(of: 40...66), "NT")
    }

    func testReadingPlansAreSearchedByTheirDescriptions() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.plan]
        let results = try ModuleSearch.shared.search(query: "assimilation", filter: filter, limit: 20)
        XCTAssertTrue(results.contains { $0.moduleId == "the_bible_companion" && $0.moduleType == .plan })
        XCTAssertTrue(ModuleSearch.shared.getSearchableModules().contains { $0.type == .plan })
    }

    func testQuizQuestionsAreFoundByTheirWordsNotTheirFieldNames() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.quiz]
        let found = try ModuleSearch.shared.search(query: "Abraham", filter: filter, limit: 20)
        let first = try XCTUnwrap(found.first)
        XCTAssertTrue(first.id.hasPrefix("quiz:bundled:"))
        XCTAssertFalse(first.title.contains("{"), "The question's words, not its JSON")
        XCTAssertNotNil(first.verseId)
        XCTAssertTrue(try ModuleSearch.shared.search(query: "annotations", filter: filter, limit: 20).isEmpty)
    }
}

/// Scripture from one translation, or from the one with the most matches
/// where it has none, by core's `LampScriptureChoice`. "Lovingkindness" is
/// the bundled ASV's (165 verses) and KJV's (26), not BSB's.
final class ScriptureFallbackTests: XCTestCase {
    func testTheBibleSearchFallsBackToTheTranslationWithTheMostMatches() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let found = try BibleSearch.run(query: "LOVINGKINDNESS", strongs: false, translationId: bundledID("BSBs"), bookRange: nil, shown: 10)
        let scripture = try XCTUnwrap(found.scripture)
        XCTAssertEqual(scripture.choice.translationID, bundledID("ASVs"))
        XCTAssertTrue(scripture.fellBack)
        XCTAssertTrue(scripture.choice.alsoIn.contains(bundledID("KJVs")))
        XCTAssertFalse(scripture.choice.alsoIn.contains(bundledID("BSBs")))
        XCTAssertEqual(found.results.count, 10)
        XCTAssertTrue(found.results.allSatisfy { $0.text.localizedCaseInsensitiveContains("lovingkindness") })

        // Its own verses where the translation has the word, and nothing said.
        let own = try BibleSearch.run(query: "LOVINGKINDNESS", strongs: false, translationId: bundledID("KJVs"), bookRange: nil, shown: 100)
        XCTAssertNil(own.scripture)
        XCTAssertGreaterThan(own.total, 0)
        XCTAssertLessThan(own.total, found.total, "KJV's own, not ASV's")

        // Where no translation has it, nothing, and none named.
        let none = try BibleSearch.run(query: "QZXWVJ", strongs: false, translationId: bundledID("BSBs"), bookRange: nil, shown: 10)
        XCTAssertNil(none.scripture)
        XCTAssertEqual(none.total, 0)
    }

    func testAKeySearchFallsBackAmongTheTaggedTranslations() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        // The Hebrew Old Testament has no G26: a tagged translation's verses.
        let found = try BibleSearch.run(query: "G26", strongs: true, translationId: "TAHOT", bookRange: nil, shown: 5)
        let scripture = try XCTUnwrap(found.scripture)
        XCTAssertTrue([bundledID("BSBs"), bundledID("KJVs"), "TAGNT"].contains(scripture.choice.translationID))
        XCTAssertFalse(scripture.choice.alsoIn.contains(bundledID("ASVs")), "only tagged translations are searched by key")
        XCTAssertGreaterThan(found.total, 0)
        XCTAssertEqual(found.results.count, 5)
    }

    func testThePageOfEveryKindTakesScriptureFromTheReadingTranslation() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.translation, .commentary]
        filter.preferredTranslationId = bundledID("KJVs")
        let page = try ModuleSearch.shared.searchByKind(query: "lovingkindness", filter: filter, limit: 10)
        let verses = page.results.filter { $0.moduleType == .translation }
        XCTAssertFalse(verses.isEmpty)
        XCTAssertTrue(verses.allSatisfy { $0.moduleId == bundledID("KJVs") }, "each verse once, from the reading translation")
        let scripture = try XCTUnwrap(page.scripture)
        XCTAssertFalse(scripture.fellBack)
        XCTAssertTrue(scripture.choice.alsoIn.contains(bundledID("ASVs")))

        // BSB has none: ASV's verses, and the heading says so.
        filter.preferredTranslationId = bundledID("BSBs")
        let fallen = try ModuleSearch.shared.searchByKind(query: "lovingkindness", filter: filter, limit: 10)
        let fallenVerses = fallen.results.filter { $0.moduleType == .translation }
        XCTAssertFalse(fallenVerses.isEmpty)
        XCTAssertTrue(fallenVerses.allSatisfy { $0.moduleId == bundledID("ASVs") })
        let note = try XCTUnwrap(fallen.scripture?.note(shortName: SearchScripture.shortName(of:)))
        XCTAssertTrue(note.hasPrefix("None in BSB · also in "), note)

        // Scripture's own page, from its More: every translation's verses.
        filter.types = [.translation]
        filter.preferredTranslationId = nil
        let all = try ModuleSearch.shared.searchByKind(query: "lovingkindness", filter: filter, limit: 300)
        XCTAssertNil(all.scripture)
        XCTAssertTrue(Set(all.results.map(\.moduleId)).isSuperset(of: [bundledID("ASVs"), bundledID("KJVs")]))
    }

    func testTheHeadingSaysWhereScriptureCameFrom() {
        let names = ["BSBs": "BSB", "KJVs": "KJV", "ASVs": "ASV", "WEBs": "WEB"]
        let short = { (id: String) in names[id] ?? id }
        func note(_ preferred: String?, _ shown: String, _ alsoIn: [String], alsoInToo: Bool = true) -> String? {
            SearchScripture(preferred: preferred, choice: LampScriptureChoice(translationID: shown, alsoIn: alsoIn))
                .note(shortName: short, includingAlsoIn: alsoInToo)
        }
        XCTAssertNil(note("BSBs", "BSBs", []))
        XCTAssertEqual(note("BSBs", "BSBs", ["KJVs"]), "Also in KJV")
        XCTAssertEqual(note("BSBs", "BSBs", ["KJVs", "WEBs"]), "Also in 2 other translations")
        XCTAssertEqual(note("BSBs", "ASVs", ["KJVs"]), "None in BSB · also in KJV")
        XCTAssertEqual(note("BSBs", "ASVs", ["KJVs"], alsoInToo: false), "None in BSB")
        // A preferred translation the filter left out was not searched, and
        // so is not said to have none.
        XCTAssertNil(note(nil, "KJVs", []))
    }
}

final class SearchSpeedTests: XCTestCase {
    func testAKeyIsFoundPaddedOrNotButNotThroughItsDigitsElsewhere() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translations (id TEXT PRIMARY KEY, name TEXT, abbreviation TEXT);
                CREATE TABLE translation_verses (
                    id INTEGER PRIMARY KEY, translation_id TEXT, ref INTEGER, book INTEGER,
                    chapter INTEGER, verse INTEGER, text TEXT, annotations_json TEXT);
                INSERT INTO translations VALUES ('T', 'Test', 'T');
                """)
            let verses: [(Int, String)] = [
                (40_001_001, #"[{"type":"strongs","start":0,"end":4,"data":{"strongs":"G26"}}]"#),
                (40_001_002, #"[{"type":"strongs","start":0,"end":4,"data":{"strongs":"G0026"}}]"#),
                // 26 only as an offset and inside other keys.
                (40_001_003, #"[{"type":"strongs","start":26,"end":126,"data":{"strongs":"G2600,H26"}}]"#),
                (1_001_001, #"[{"type":"strongs","start":0,"end":4,"data":{"strongs":"G26"}}]"#),
            ]
            for (ref, annotations) in verses {
                try db.execute(
                    sql: """
                        INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text, annotations_json)
                        VALUES ('T', ?, ?, 1, 1, 'love one another', ?)
                        """,
                    arguments: [ref, ref / 1_000_000, annotations]
                )
            }
        }
        try queue.read { db in
            XCTAssertEqual(try StrongsVerseQuery.count(in: db, translationId: "T", key: "G26"), 3)
            XCTAssertEqual(try StrongsVerseQuery.count(in: db, translationId: "T", key: "G26", bookRange: 40...66), 2)
            let shown = try StrongsVerseQuery.verses(in: db, translationId: "T", key: "G26", bookRange: nil, limit: 1)
            XCTAssertEqual(shown.map(\.ref), [1_001_001])
        }
    }

    func testABDBEntryLeadsBackToItsStrongsNumbers() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        XCTAssertEqual(try BundledModuleDatabase.shared.getReverseLexiconMappings(targetKey: "BDB-4"), ["H3"])
        // The Aramaic אֵב's entry: H4 alone, as Open Scriptures' Lexical
        // Index maps it, not H3, the Hebrew word the entry refers back to.
        XCTAssertEqual(try BundledModuleDatabase.shared.getReverseLexiconMappings(targetKey: "BDB-10679"), ["H4"])
        XCTAssertEqual(try BundledModuleDatabase.shared.getReverseLexiconMappings(targetKey: "BDB-none"), [])
    }

    func testALongEntryIsCutAroundItsMatchBeforeItIsMarked() {
        let text = String(repeating: "word ", count: 2000) + "the love of God " + String(repeating: "more ", count: 2000)
        let query = LampSearchQuery("love")
        let source = ModuleSearch.snippetSource(text, for: query)
        XCTAssertLessThan(source.count, 1000)
        XCTAssertTrue(source.contains("love"))
        let snippet = query.markedSnippet(source, limit: 200)
        XCTAssertTrue(snippet.contains("<mark>love</mark>"))
        XCTAssertTrue(snippet.hasPrefix("…") && snippet.hasSuffix("…"))
    }
}

final class StrongsIndexTests: XCTestCase {
    private struct QueueSource: TranslationVerseSource {
        let queue: DatabaseQueue
        var verseStamp = "test"
        func read<T>(_ block: (Database) throws -> T) throws -> T { try queue.read(block) }
        func openIndexReader() throws -> DatabaseQueue { queue }
    }

    private func source(_ verses: [(Int, String)]) throws -> QueueSource {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE translations (id TEXT PRIMARY KEY, name TEXT, abbreviation TEXT);
                CREATE TABLE translation_verses (
                    id INTEGER PRIMARY KEY, translation_id TEXT, ref INTEGER, book INTEGER,
                    chapter INTEGER, verse INTEGER, text TEXT, annotations_json TEXT);
                INSERT INTO translations VALUES ('T', 'Test', 'T');
                """)
            for (ref, annotations) in verses {
                try db.execute(
                    sql: """
                        INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text, annotations_json)
                        VALUES ('T', ?, ?, 1, 1, 'love one another', ?)
                        """,
                    arguments: [ref, ref / 1_000_000, annotations]
                )
            }
        }
        return QueueSource(queue: queue)
    }

    private func tag(_ strongs: String, start: Int = 0) -> String {
        #"[{"type":"strongs","start":\#(start),"end":\#(start + 4),"data":{"strongs":"\#(strongs)"}}]"#
    }

    func testAKeyIsFoundAsCoreReadsATag() throws {
        let source = try source([
            (40_001_001, tag("G26")),
            (40_001_002, tag("G0026")),
            (40_001_003, tag("H996,G26")),
            (40_001_004, tag("26")),
            (40_001_005, tag("G2600,H26", start: 26)),
            (40_001_006, tag("G25")),
            (1_001_001, tag("G26")),
        ])
        let index = try StrongsIndex.inMemory()
        XCTAssertNil(index.refs(translationId: "T", key: "G26", source: source), "Not indexed yet")
        try index.buildAndWait("T", from: source)

        XCTAssertEqual(index.refs(translationId: "T", key: "G26", source: source),
                       [1_001_001, 40_001_001, 40_001_002, 40_001_003, 40_001_004])
        XCTAssertEqual(index.refs(translationId: "T", key: "G26", bookRange: 40...66, source: source),
                       [40_001_001, 40_001_002, 40_001_003, 40_001_004])
        XCTAssertEqual(index.refs(translationId: "T", key: "g0025", source: source), [40_001_006])
        XCTAssertEqual(index.refs(translationId: "T", key: "G9999", source: source), [])
    }

    func testAChangedTranslationIsIndexedAgain() throws {
        let source = try source([(40_001_001, tag("G26"))])
        let index = try StrongsIndex.inMemory()
        try index.buildAndWait("T", from: source)
        XCTAssertEqual(index.refs(translationId: "T", key: "G26", source: source), [40_001_001])

        try source.queue.write { db in
            try db.execute(sql: """
                INSERT INTO translation_verses (translation_id, ref, book, chapter, verse, text, annotations_json)
                VALUES ('T', 40001002, 40, 1, 2, 'love', ?)
                """, arguments: [tag("G26")])
        }
        XCTAssertNil(index.refs(translationId: "T", key: "G26", source: source), "Stale, so not trusted")
        try index.buildAndWait("T", from: source)
        XCTAssertEqual(index.refs(translationId: "T", key: "G26", source: source), [40_001_001, 40_001_002])
    }

    func testTheAppsIndexIsBuiltAtLaunchAndMakesASearchALookup() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let source = BundledModuleDatabase.shared
        // The launch queued every tagged translation; wait for the KJV.
        StrongsIndex.shared.prepare(readerTranslationId: bundledID("KJVs"))
        let deadline = Date().addingTimeInterval(180)
        while StrongsIndex.shared.refs(translationId: bundledID("KJVs"), key: "G25", source: source) == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
        }
        let started = Date()
        let total = try TranslationDatabase.shared.countStrongsOccurrences(translationId: bundledID("KJVs"), strongsNum: "G25")
        let verses = try TranslationDatabase.shared.searchVersesByStrongs(translationId: bundledID("KJVs"), strongsNum: "G25", limit: 100)
        let elapsed = Date().timeIntervalSince(started)
        print("[StrongsIndex] G25 in the KJV: \(total) verses, \(verses.count) shown, in \(Int(elapsed * 1000)) ms")
        XCTAssertEqual(total, 109)
        XCTAssertEqual(verses.count, 100)
        XCTAssertTrue(verses.allSatisfy { $0.snippet.contains("<mark>") })
        XCTAssertLessThan(elapsed, 0.2)
    }

    func testATagCorrectedInPlaceIsSeenByTheFingerprint() throws {
        let source = try source([(40_001_001, tag("G26"))])
        let index = try StrongsIndex.inMemory()
        try index.buildAndWait("T", from: source)
        let before = try index.fingerprint(of: "T", source: source)
        try source.queue.write { db in
            try db.execute(sql: "UPDATE translation_verses SET annotations_json = ?", arguments: [tag("G25")])
        }
        // The quick stamp hasn't moved, so a fresh launch reads it afresh.
        let afresh = try StrongsIndex.inMemory()
        XCTAssertNotEqual(try afresh.fingerprint(of: "T", source: source), before)
    }

    func testTheIndexOfTheKJVCountsAsTheScanDoes() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let source = BundledModuleDatabase.shared
        let index = try StrongsIndex.inMemory()
        try index.buildAndWait(bundledID("KJVs"), from: source)
        for key in ["G25", "G26", "G2532", "H430", "H1", "G1", "H996"] {
            let scanned = try source.read { try StrongsVerseQuery.count(in: $0, translationId: bundledID("KJVs"), key: key) }
            XCTAssertEqual(index.refs(translationId: bundledID("KJVs"), key: key, source: source)?.count, scanned, key)
            XCTAssertEqual(index.count(translationId: bundledID("KJVs"), key: key, source: source), scanned, key)
        }

        // An analysis from the index is the analysis of every verse, over the
        // whole and over a range.
        let kjv = try XCTUnwrap(TranslationDatabase.shared.getTranslation(id: bundledID("KJVs")))
        for key in ["G26", "H430"] {
            for range in [nil, 1...5, 43...43] as [ClosedRange<Int>?] {
                let indexed = try index.analysis(
                    key: key, translation: kjv, bookRange: range, includingVerseText: true, source: source
                )
                let read = try TranslationDatabase.shared.analyzeStrongsByReadingEveryVerse(
                    key: key, translationId: bundledID("KJVs"), bookRange: range
                )
                XCTAssertEqual(indexed, read, "\(key) \(String(describing: range))")
            }
        }
    }
}

final class NewPlanTests: XCTestCase {
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        LampPlanCalendar.calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testTheFormAsksForWhatItShows() throws {
        var form = NewPlanForm()
        form.tracks = [PlanFormTrack(passages: "Matthew–John; Acts"), PlanFormTrack(passages: "Psalms", chaptersPerDay: 1)]
        form.readingDays = 30
        form.start = date(2026, 11, 1)
        form.restDays = [.saturday, .sunday]
        let request = try form.request()
        XCTAssertEqual(request.name, "Matthew–John; Acts in 30 Days")
        XCTAssertEqual(request.tracks.count, 2)
        XCTAssertEqual(request.tracks[0].passages.count, 2)
        XCTAssertEqual(request.tracks[1].chaptersPerDay, 1)
        XCTAssertEqual(request.readingDays, 30)
        XCTAssertEqual(request.restDays, [.saturday, .sunday])

        let draft = try request.draft(id: "test")
        XCTAssertEqual(draft.days.count, 30)
        // 1 November 2026 is a Sunday, a rest day here: the first reading is
        // on Monday the 2nd, day 307.
        XCTAssertEqual(draft.days.first?.number, 307)
        // Every day has a portion of each track, and none falls on a weekend.
        XCTAssertTrue(draft.days.allSatisfy { $0.readings.count >= 2 })
        XCTAssertTrue(draft.days.allSatisfy {
            ![1, 7].contains(LampPlanCalendar.calendar.component(.weekday, from: $0.date))
        })
    }

    func testPacedTracksCanRunUntilReadThrough() throws {
        var form = NewPlanForm()
        form.tracks = [PlanFormTrack(passages: "John", chaptersPerDay: 1)]
        form.untilReadThrough = true
        form.start = date(2026, 11, 1)
        XCTAssertNil(try form.request().readingDays)
        XCTAssertEqual(try form.request().draft(id: "test").days.count, 21)
        XCTAssertEqual(form.suggestedName, "John, a Chapter a Day")
    }

    func testAPassageCoreCantReadIsShownItsMessage() {
        var form = NewPlanForm()
        form.tracks = [PlanFormTrack(passages: "Hezekiah 3")]
        XCTAssertThrowsError(try form.request()) { error in
            XCTAssertTrue(error.localizedDescription.contains("Hezekiah 3"))
        }
    }

    func testWhatTheModelAskedForFillsTheForm() throws {
        let agent = LampAgentReadingPlanRequest(
            name: "The Gospels in a Month",
            description: "Matthew to John over 30 days.",
            tracks: [.init(passages: ["Matthew–John"])],
            readingDays: 30,
            startDate: "2026-11-02",
            restDays: ["weekends"]
        )
        let form = try NewPlanForm(agent: agent, today: date(2026, 10, 31))
        XCTAssertEqual(form.name, "The Gospels in a Month")
        XCTAssertEqual(form.tracks.map(\.passages), ["Matthew–John"])
        XCTAssertEqual(form.readingDays, 30)
        XCTAssertFalse(form.untilReadThrough)
        XCTAssertEqual(form.start, date(2026, 11, 2))
        XCTAssertEqual(form.restDays, [.saturday, .sunday])
    }

    func testAPassageTheModelGotWrongIsLeftInTheFormToPutRight() throws {
        // As the model on the phone once asked: Mark has 16 chapters.
        let agent = LampAgentReadingPlanRequest(
            name: "The Gospels in a Month",
            tracks: [.init(passages: ["Matthew 1–Matthew 28", "Mark 1–Mark 20"])],
            readingDays: 22,
            restDays: ["weekends"]
        )
        var form = try NewPlanForm(agent: agent, today: date(2026, 10, 31))
        XCTAssertEqual(form.tracks.map(\.passages), ["Matthew 1–Matthew 28; Mark 1–Mark 20"])
        XCTAssertEqual(form.restDays, [.saturday, .sunday])
        XCTAssertThrowsError(try form.request()) { error in
            XCTAssertTrue(error.localizedDescription.contains("Mark 1–Mark 20"))
        }
        form.tracks[0].passages = "Matthew 1–Matthew 28; Mark"
        XCTAssertFalse(try form.request().draft(id: "put-right").days.isEmpty)
    }

    /// The on-device model itself, where this machine has it ready: what it
    /// makes of a plain request must draft without an error.
    func testTheModelMakesAPlanFromADescription() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Apple Intelligence needs iOS 26") }
        if let reason = LampReadingPlanAssistant.unavailableReason {
            throw XCTSkip("Apple Intelligence isn't ready here: \(reason)")
        }
        let agent: LampAgentReadingPlanRequest
        do {
            agent = try await LampReadingPlanAssistant().request(for: "The Gospels in a month, weekdays only")
        } catch let error as LampReadingPlanAssistantError {
            // The simulator says the model is available, then fails in its
            // safety layer for want of the device's assets, which core reads
            // as a plain failure.
            throw XCTSkip("The model couldn't run here: \(error.localizedDescription)")
        }
        print("[NewPlan] the model asked for \(agent)")
        let form = try NewPlanForm(agent: agent)
        let draft = try form.request().draft(id: "model-test")
        XCTAssertFalse(draft.days.isEmpty)
        XCTAssertEqual(form.restDays, [.saturday, .sunday])
    }

    func testAMadePlanIsInstalledAndReadLikeAnyOther() async throws {
        var form = NewPlanForm()
        form.name = "Test Plan \(UUID().uuidString.prefix(6))"
        form.tracks = [PlanFormTrack(passages: "Romans 1–8")]
        form.readingDays = 8
        form.start = date(2026, 11, 1)
        let id = UUID().uuidString
        let draft = try form.request().draft(id: id)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plan-test-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(id).appendingPathExtension("lamp")
        _ = try LampModuleCompiler().compile(data: try draft.moduleJSON(), sourceFilename: "\(id).json", destinationURL: url)
        try await ModuleSyncManager.shared.importModuleFromFile(url: url, moduleType: .plan)
        defer { try? ModuleDatabase.shared.deletePlan(id: id) }

        XCTAssertTrue(ReadingPlanLibrary.allPlans().contains { $0.id == id && $0.name == form.name })
        XCTAssertTrue(ReadingPlanLibrary.isUserPlan(id: id))
        let bySource = ReadingPlanLibrary.plansBySource()
        XCTAssertTrue(bySource.user.contains { $0.id == id })
        XCTAssertFalse(bySource.bundled.contains { $0.id == id })
        let day = try XCTUnwrap(ReadingPlanLibrary.planDay(planId: id, day: 306))
        XCTAssertFalse(day.readings.isEmpty)
        XCTAssertEqual(day.readings.first?.sv, 45_001_001, "Romans 1")

        // Deleted, it is no longer followed, nor its readings ticked.
        try UserDatabase.shared.updateSettings { $0.addPlan(id) }
        try UserDatabase.shared.addCompletedReading("\(id)_306_r0_2026")
        XCTAssertEqual(UserDatabase.shared.getCompletedReadings(forPlan: id).count, 1)
        try await ReadingPlanLibrary.delete(planId: id)
        XCTAssertFalse(ReadingPlanLibrary.allPlans().contains { $0.id == id })
        XCTAssertFalse(UserDatabase.shared.getSettings().isPlanSelected(id))
        XCTAssertTrue(UserDatabase.shared.getCompletedReadings(forPlan: id).isEmpty)
    }

    func testThePreviewSaysWhatIsReadAndOnWhichDays() {
        var form = NewPlanForm()
        form.tracks = [PlanFormTrack(passages: "Matthew–John"), PlanFormTrack(passages: "Psalms", chaptersPerDay: 1)]
        XCTAssertEqual(form.trackSummaries, ["Matthew–John, spread over the plan", "Psalms, a chapter a day"])
        XCTAssertEqual(form.readingWeek, "every day")
        form.restDays = [.saturday, .sunday]
        XCTAssertEqual(form.readingWeek, "on weekdays")
        // What the model on the phone once asked for "weekdays only".
        form.restDays = [.sunday, .monday, .tuesday, .wednesday, .thursday, .friday]
        XCTAssertEqual(form.readingWeek, "on Saturdays")
    }
}

/// A module keeps text in a legacy font encoding as its source has it and
/// gives each span its Unicode. Offsets count Unicode scalars, as the module's
/// builder counts them, which is why these texts carry an emoji and a
/// combining accent ahead of their spans.
final class CommentaryEncodedSpanTests: XCTestCase {
    private func span(_ type: String, _ start: Int, _ end: Int, _ text: String, reads unicode: String) -> [String: Any] {
        ["type": type, "start": start, "end": end, "text": text,
         "data": ["unicode": unicode, "sourceEncoding": "accordance-\(type)"]]
    }

    private func scripture(_ start: Int, _ end: Int) -> [String: Any] {
        ["type": "scripture", "start": start, "end": end, "data": ["sv": 43_001_001]]
    }

    /// A phrase the renderer's footnote marker splits is still marked in
    /// the dictionary entry opened from a search, marker and all, for a
    /// footnote of any id.
    func testASearchedPhraseIsMarkedAcrossADrawnFootnote() throws {
        let text = try decoded("the Holy Spirit came", [], footnoteRefs: [["id": "note-2", "offset": 8]])
        let drawn = CommentaryRenderer.renderUIKit(text)
        XCTAssertEqual(drawn.string, "the Holy[note-2] Spirit came")
        let marked = LexiconSearchMarks.ranges(["\"Holy Spirit\" \"Spirit came\""], in: drawn)
        XCTAssertEqual(marked.map { (drawn.string as NSString).substring(with: $0) }, ["Holy[note-2] Spirit came"])
        XCTAssertTrue(LexiconSearchMarks.ranges(["\"Holy Spirit\""], in: drawn.string).isEmpty, "Unrendered, a marker is text")

        // A footnote link written in the text is the text, and searched.
        let linked = try decoded("see note for details", [["type": "footnote", "start": 4, "end": 8, "data": ["id": "1"]]])
        let drawnLink = CommentaryRenderer.renderUIKit(linked)
        XCTAssertEqual(LexiconSearchMarks.ranges(["note"], in: drawnLink).map { (drawnLink.string as NSString).substring(with: $0) }, ["note"])
    }

    private func decoded(
        _ text: String, _ annotations: [[String: Any]], footnoteRefs: [[String: Any]] = []
    ) throws -> AnnotatedText {
        let object: [String: Any] = ["text": text, "annotations": annotations, "footnote_refs": footnoteRefs]
        return try JSONDecoder().decode(AnnotatedText.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func marked(_ annotation: CommentaryAnnotation, in text: AnnotatedText) -> String {
        let scalars = Array(text.text.unicodeScalars)[annotation.start..<annotation.end]
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    func testAnEncodedSpanReadsAsItsUnicode() throws {
        let text = try decoded("see oJ lo/gos here", [span("greek", 4, 13, "oJ lo/gos", reads: "ὁ λόγος")])

        XCTAssertEqual(text.text, "see ὁ λόγος here")
        let greek = try XCTUnwrap(text.annotations?.first)
        XCTAssertEqual(marked(greek, in: text), "ὁ λόγος")
        XCTAssertEqual(greek.text, "ὁ λόγος")
    }

    func testOffsetsCountScalarsNotCharacters() throws {
        // 🌿, space, c a f e, combining acute, space: 8 scalars, 7 characters.
        let text = try decoded("🌿 cafe\u{301} oJ lo/gos", [span("greek", 8, 17, "oJ lo/gos", reads: "ὁ λόγος")])

        XCTAssertEqual(text.text, "🌿 cafe\u{301} ὁ λόγος")
    }

    func testWhatFollowsASpanMovesWithItWhicheverWayItsLengthChanges() throws {
        // A shorter reading, and then a longer one, ahead of what they move.
        let longer = "\u{5E9}\u{5C1}\u{5B8}\u{5DC}\u{5D5}\u{5B9}\u{5DD}"
        let text = try decoded(
            "abc John 1:1 oJ lo/gos John 1:2 vDlUwM John 1:3.",
            [scripture(4, 12), span("greek", 13, 22, "oJ lo/gos", reads: "ὁ λόγος"),
             scripture(23, 31), span("hebrew", 32, 38, "vDlUwM", reads: longer), scripture(39, 47)],
            footnoteRefs: [["id": "1", "offset": 3], ["id": "2", "offset": 22], ["id": "3", "offset": 38], ["id": "4", "offset": 48]]
        )

        XCTAssertEqual(text.text, "abc John 1:1 ὁ λόγος John 1:2 \(longer) John 1:3.")
        let annotations = try XCTUnwrap(text.annotations)
        XCTAssertEqual(annotations.map { marked($0, in: text) },
                       ["John 1:1", "ὁ λόγος", "John 1:2", longer, "John 1:3"])

        // Each marker stays against the text it followed.
        let scalars = Array(text.text.unicodeScalars)
        let refs = try XCTUnwrap(text.footnoteRefs)
        XCTAssertEqual(refs.map(\.offset), [3, 20, 30 + longer.unicodeScalars.count, scalars.count])
        XCTAssertEqual(scalars[refs[1].offset - 1], "ς")
        XCTAssertEqual(scalars[refs[2].offset - 1], longer.unicodeScalars.last)
    }

    func testAnAnnotationCrossingASpanTakesInAllOfIt() throws {
        // A reference that ends inside one, and a note marker inside one.
        let text = try decoded(
            "in 4:6a/10b, and to/te here",
            [scripture(3, 7), span("greek", 6, 8, "a/", reads: "ά"), span("greek", 17, 22, "to/te", reads: "τότε")],
            footnoteRefs: [["id": "1", "offset": 19]]
        )

        XCTAssertEqual(text.text, "in 4:6ά10b, and τότε here")
        XCTAssertEqual(text.annotations.map { $0.map { marked($0, in: text) } }, ["4:6ά", "ά", "τότε"])
        XCTAssertEqual(text.footnoteRefs?.first?.offset, Array("in 4:6ά10b, and τότε".unicodeScalars).count)
    }

    func testASpanNotLandingOnItsOwnTextIsLeftAsWritten() throws {
        let text = try decoded(
            "xx oJ yy qeou/ zz",
            [span("greek", 3, 5, "ou", reads: "ΟΥ"),                // its offsets hold something else
             span("greek", 9, 14, "qeou/", reads: "θεού"),          // this one is good
             span("greek", 15, 99, "zz", reads: "ΖΖ"),              // past the end of the text
             span("greek", 12, 14, "u/", reads: "ύ"),               // overlaps the good one
             ["type": "greek", "start": 0, "end": 2, "text": "xx", "data": ["sourceEncoding": "accordance-greek"]]]
        )

        XCTAssertEqual(text.text, "xx oJ yy θεού zz")
    }

    func testAnOffsetFarPastTheTextDoesNotTrapWhenAReadingIsLonger() throws {
        let longer = "\u{5E9}\u{5C1}\u{5B8}\u{5DC}\u{5D5}\u{5B9}\u{5DD}"
        let text = try decoded(
            "see vDlUwM here",
            [span("hebrew", 4, 10, "vDlUwM", reads: longer),
             ["type": "scripture", "start": Int.max - 1, "end": Int.max, "data": ["sv": 43_001_001]]],
            footnoteRefs: [["id": "1", "offset": Int.max]]
        )

        XCTAssertEqual(text.text, "see \(longer) here")
        XCTAssertEqual(text.annotations?.last?.end, Int.max)
        XCTAssertEqual(text.footnoteRefs?.first?.offset, Int.max)
        // Nor does drawing it, or setting it after another paragraph.
        XCTAssertEqual(CommentaryRenderer.renderUIKit(text).string.hasPrefix("see \(longer) here"), true)
        let list = AnnotatedText.joined([try decoded("first", []), text])
        XCTAssertEqual(list.text, "first\n\nsee \(longer) here")
        XCTAssertEqual(list.annotations?.first?.start, 11)
        XCTAssertEqual(list.annotations?.last?.end, Int.max)
        XCTAssertEqual(list.footnoteRefs?.first?.offset, Int.max)
    }

    func testTextWithNoEncodedSpansIsUntouched() throws {
        // Greek already in Unicode has no sourceEncoding, even with a reading.
        let text = try decoded(
            "see λόγος in John 1:1",
            [["type": "greek", "start": 4, "end": 9, "text": "λόγος", "data": ["unicode": "ΛΟΓΟΣ"]], scripture(13, 21)],
            footnoteRefs: [["id": "1", "offset": 9]]
        )

        XCTAssertEqual(text.text, "see λόγος in John 1:1")
        XCTAssertEqual(text.annotations?.map(\.start), [4, 13])
        XCTAssertEqual(text.footnoteRefs?.first?.offset, 9)
    }

    func testReadingWhatWasReadChangesNothing() throws {
        let text = try decoded(
            "see oJ lo/gos in John 1:1",
            [span("greek", 4, 13, "oJ lo/gos", reads: "ὁ λόγος"), scripture(17, 25)]
        )

        let again = try JSONDecoder().decode(AnnotatedText.self, from: JSONEncoder().encode(text))

        XCTAssertEqual(again.text, text.text)
        XCTAssertEqual(again.annotations?.map(\.start), text.annotations?.map(\.start))
        XCTAssertEqual(again.annotations?.map(\.end), text.annotations?.map(\.end))
    }

    /// Every renderer has to draw the same text, with its note marker and its
    /// styling on what they marked. The markers go in after the annotations.
    func testEveryRendererDrawsTheTextAsRead() throws {
        let text = try decoded(
            "see oJ lo/gos in John 1:1",
            [span("greek", 4, 13, "oJ lo/gos", reads: "ὁ λόγος"), scripture(17, 25)],
            footnoteRefs: [["id": "1", "offset": 13]]
        )
        let expected = "see ὁ λόγος[1] in John 1:1"

        XCTAssertEqual(String(CommentaryRenderer.render(text).characters), expected)
        let withItems = CommentaryRenderer.renderUIKitWithItems(text)
        XCTAssertEqual(withItems.attributedString.string, expected)
        XCTAssertEqual(withItems.tappableItems.map(\.displayText), ["John 1:1", "1"])

        let drawn = CommentaryRenderer.renderUIKit(text)
        XCTAssertEqual(drawn.string, expected)
        func isItalic(_ location: Int) -> Bool {
            (drawn.attribute(.font, at: location, effectiveRange: nil) as? UIFont)?
                .fontDescriptor.symbolicTraits.contains(.traitItalic) ?? false
        }
        let nsExpected = expected as NSString
        XCTAssertFalse(isItalic(nsExpected.range(of: "see").location))
        XCTAssertTrue(isItalic(nsExpected.range(of: "ὁ").location))
        XCTAssertTrue(isItalic(nsExpected.range(of: "ς").location))
        XCTAssertFalse(isItalic(nsExpected.range(of: " in").location))
    }

    /// With Latin letters as its code, a paragraph opening on Hebrew never
    /// took its direction from it. "2 Sam. 22:1" would come out "Sam. 22:1 2".
    func testAParagraphOpeningOnHebrewStillReadsLeftToRight() throws {
        let text = try decoded("aOtUw (2 Sam. 22:1)", [span("hebrew", 0, 5, "aOtUw", reads: "\u{5D0}\u{5B9}\u{5EA}\u{5D5}\u{5B9}")])

        for drawn in [CommentaryRenderer.renderUIKit(text), CommentaryRenderer.renderUIKitWithItems(text).attributedString] {
            let style = drawn.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(style?.baseWritingDirection, .leftToRight)
        }
    }

    /// A kind of annotation a later module brings cost the whole sense, and
    /// the dictionary entry showed none.
    func testAnUnknownAnnotationIsPassedOverNotTheSense() throws {
        let json = #"""
            [{"definition":{"text":"gold, a talent","annotations":[{"type":"smallcaps","start":0,"end":4},{"type":"strongs","start":6,"end":14,"id":"H3603"}]}}]
            """#
        let senses = try JSONDecoder().decode([DictionarySense].self, from: Data(json.utf8))

        XCTAssertEqual(senses.first?.definitionText, "gold, a talent")
        guard case .annotated(let text)? = senses.first?.definition else {
            return XCTFail("The definition should keep its annotations")
        }
        XCTAssertEqual(text.annotations?.map(\.type), [.strongs])
    }

    func testAUnitsCommentaryAndFootnotesAreRead() throws {
        var unit = CommentaryUnit(moduleId: "NIC", book: 43, sv: 43_001_001, unitType: .pericope)
        unit.commentaryJson = #"""
            {"text":"see qeou/ here","annotations":[{"type":"greek","start":4,"end":9,"text":"qeou/","data":{"unicode":"θεού","sourceEncoding":"accordance-greek"}}]}
            """#
        unit.footnotesJson = #"""
            [{"id":"97","content":{"text":"oJ lo/gos","annotations":[{"type":"greek","start":0,"end":9,"text":"oJ lo/gos","data":{"unicode":"ὁ λόγος","sourceEncoding":"accordance-greek"}}]}}]
            """#

        XCTAssertEqual(unit.commentary?.text, "see θεού here")
        XCTAssertEqual(unit.footnotes?.first?.content.text, "ὁ λόγος")
    }
}

/// Dictionary entries styled as core and the Mac draw them: emphasis set bold
/// or italic, a field given as a list, and stretches placed by their text.
final class DictionaryStylingTests: XCTestCase {

    private func traits(_ drawn: NSAttributedString, at location: Int) -> UIFontDescriptor.SymbolicTraits {
        (drawn.attribute(.font, at: location, effectiveRange: nil) as? UIFont)?.fontDescriptor.symbolicTraits ?? []
    }

    func testEmphasisIsBoldOrItalicAsItsStyleSays() throws {
        let json = #"""
            {"text":"one two three","annotations":[{"type":"emphasis","start":0,"end":3,"text":"one","data":{"style":"bold"}},{"type":"emphasis","start":4,"end":7,"text":"two","data":{"style":"italic"}},{"type":"emphasis","start":8,"end":13,"text":"three"}]}
            """#
        let drawn = CommentaryRenderer.renderUIKit(try JSONDecoder().decode(AnnotatedText.self, from: Data(json.utf8)))

        XCTAssertTrue(traits(drawn, at: 0).contains(.traitBold))
        XCTAssertTrue(traits(drawn, at: 4).contains(.traitItalic))
        XCTAssertFalse(traits(drawn, at: 4).contains(.traitBold))
        // An emphasis that names no style is italic.
        XCTAssertTrue(traits(drawn, at: 8).contains(.traitItalic))
    }

    func testAFieldGivenAsAListIsSetAsOneWithABlankLineBetween() throws {
        let json = #"""
            [{"text":"a round loaf","annotations":[{"type":"emphasis","start":2,"end":7,"text":"round"}]},{"text":"land of כְּנַעַן, see Gen 13:10","annotations":[{"type":"scripture","start":22,"end":31,"text":"Gen 13:10","data":{"sv":1013010}}]}]
            """#
        let field = try JSONDecoder().decode(FlexibleTextField.self, from: Data(json.utf8))
        guard case .annotated(let text) = field else {
            return XCTFail("A list should read as one annotated text")
        }

        XCTAssertEqual(text.text, "a round loaf\n\nland of כְּנַעַן, see Gen 13:10")
        let string = text.text as NSString
        XCTAssertEqual((text.annotations ?? []).compactMap { text.nsRange(of: $0) }.map(string.substring(with:)), ["round", "Gen 13:10"])
    }

    /// Offsets counted in characters, where the pointed Hebrew is four and
    /// not eight, still find the reference by its words.
    func testAStretchThatMissesItsTextIsFoundByIt() throws {
        let json = #"""
            {"text":"land of כְּנַעַן, see Gen 13:10","annotations":[{"type":"scripture","start":18,"end":27,"text":"Gen 13:10","data":{"sv":1013010}}]}
            """#
        let text = try JSONDecoder().decode(AnnotatedText.self, from: Data(json.utf8))
        let annotation = try XCTUnwrap(text.annotations?.first)
        let string = text.text as NSString

        XCTAssertNotEqual(text.nsRange(of: annotation).map(string.substring(with:)), "Gen 13:10")
        XCTAssertEqual(text.nsRange(of: annotation, byText: true).map(string.substring(with:)), "Gen 13:10")
    }
}

/// The bundle's dictionaries, found from its own lexicons table rather than a
/// list in the app, so one newly bundled (TBESG) is offered everywhere.
/// The rename of the translation IDs ending in "s" (BSBs → BSB, …), read
/// through core's `LampTranslationID`: a stored ID of either spelling reaches
/// the installed translation. This bundle still says "BSBs", so the new ID is
/// the one that must resolve; after the switch the old one will.
final class TranslationIDRenameTests: XCTestCase {
    /// Against the bundle as it is, before the switch or after: the
    /// spelling it doesn't carry reaches the one it does.
    func testEitherSpellingReachesTheInstalledTranslation() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let database = TranslationDatabase.shared
        let installed = database.installedTranslationIDs()
        let bsb = try XCTUnwrap(["BSBs", "BSB"].first(where: installed.contains), "BSB under either spelling")
        try XCTSkipIf(installed.contains("BSBs") && installed.contains("BSB"), "Both installed: covered by the fixtures")
        let other = bsb == "BSBs" ? "BSB" : "BSBs"
        XCTAssertEqual(database.held(other), bsb)
        XCTAssertEqual(database.held(bsb), bsb)
        XCTAssertEqual(database.held("NotATranslation"), "NotATranslation", "Unknown IDs pass through")
        XCTAssertEqual(database.held([other, bsb, "Gone"]), [bsb])

        // Read under the other spelling, the same chapter.
        let byOther = try database.getChapter(translationId: other, book: 43, chapter: 3)
        let byOwn = try database.getChapter(translationId: bsb, book: 43, chapter: 3)
        XCTAssertFalse(byOther.verses.isEmpty)
        XCTAssertEqual(byOther.verses.map(\.text), byOwn.verses.map(\.text))
        XCTAssertEqual(try database.getTranslation(id: other)?.id, bsb)

        // Settings keep what was stored and read it as installed.
        var settings = UserSettings()
        settings.readerTranslationId = other
        XCTAssertEqual(settings.readerTranslation, bsb)
        XCTAssertEqual(settings.readerTranslationId, other, "Nothing stored is rewritten")
    }

    /// The hidden list under each state of the rename: only the old ID
    /// installed, only the new, and both, which stay apart.
    func testTheHiddenListHidesByEitherSpellingButKeepsBothApart() throws {
        func hidden(_ list: String, _ installed: [String]) throws -> Set<String> {
            let store = try UserModulesFixture.empty(in: self)
            try store.write { db in
                for id in installed { try UserModulesFixture.addTranslation(id, in: db) }
            }
            return TranslationDatabase(userDb: store).hiddenTranslationIDs(in: list)
        }
        // Neither spelling of ESV is bundled. Exercise each on its own and together.
        XCTAssertEqual(try hidden("ESVs", ["ESVs"]), ["ESVs"])
        XCTAssertEqual(try hidden("ESVs", ["ESV"]), ["ESV"])
        XCTAssertEqual(try hidden("ESV", ["ESVs"]), ["ESVs"])
        XCTAssertEqual(try hidden("ESVs", ["ESVs", "ESV"]), ["ESVs"])
        XCTAssertEqual(try hidden("ESV,Gone", ["ESVs", "ESV"]), ["ESV"])
        XCTAssertEqual(try hidden("", []), [])
    }

    func testALegacySelectionSurvivesTheRename() throws {
        let store = try UserModulesFixture.empty(in: self)
        let api = TranslationDatabase(userDb: store)
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("BSBs", in: api), "BSB")
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("KJVs", in: api), "KJV")
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("BBE", in: api), "BSB")
        try store.write { db in
            for id in ["BSBs", "ESVs", "ESV"] { try UserModulesFixture.addTranslation(id, in: db) }
        }
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("BBE", in: api), "BSBs")
        XCTAssertEqual(try RealmMigrator.resolveMigratedTranslationId("ESVs", in: api), "ESVs")
    }

    /// A highlight set records its translation's first ID and is found under
    /// either spelling.
    func testAHighlightSetIsFoundUnderEitherSpelling() throws {
        let database = ModuleDatabase.shared
        let moduleID = "rename-test-\(UUID().uuidString)"
        try database.saveModule(Module(id: moduleID, type: .highlights, name: "Rename", filePath: "\(moduleID).lamp", isEditable: true))
        defer { try? database.deleteModule(id: moduleID) }
        let setID = UUID().uuidString
        try database.saveHighlightSet(HighlightSet(id: setID, moduleId: moduleID, name: "Mine", translationId: LampTranslationID.original("BSB")))
        defer { try? database.deleteHighlightSet(id: setID) }

        XCTAssertTrue(try database.getHighlightSets(forTranslation: "BSB").contains { $0.id == setID })
        XCTAssertTrue(try database.getHighlightSets(forTranslation: "BSBs").contains { $0.id == setID })
        XCTAssertFalse(try database.getHighlightSets(forTranslation: "KJVs").contains { $0.id == setID })
        XCTAssertEqual(try database.getHighlightSets(forModule: moduleID).first?.translationId, "BSBs")
    }
}

/// A saved order naming a lexicon the bundle no longer has (Dodson, dropped
/// for the UBS Greek dictionary) passes over it: the rest keep their order.
final class SavedLexiconOrderTests: XCTestCase {
    func testAnOrderNamingAMissingLexiconPassesOverIt() {
        let installed = ["strongs", "tbesg", "ubs_greek"]
        XCTAssertEqual(
            LampModuleSelection.ordered(installed, preferredIDs: LexiconLookup.preferredKeys(in: "dodson,strongs"), id: \.self),
            ["strongs", "tbesg", "ubs_greek"]
        )
        XCTAssertEqual(
            LampModuleSelection.ordered(installed, preferredIDs: LexiconLookup.preferredKeys(in: "dodson,tbesg,strongs"), id: \.self),
            ["tbesg", "strongs", "ubs_greek"]
        )
    }
}

final class BundledLexiconTests: XCTestCase {

    override func setUpWithError() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
    }

    func testTheBundleListsItsLexiconsByTheKeysSavedOrdersUse() throws {
        let lexicons = BundledModuleDatabase.shared.lexicons()
        XCTAssertEqual(
            Array(lexicons.prefix(4).map(\.lexiconKey)), ["strongs", "strongs", "dodson", "bdb"],
            "The four the app first shipped keep their keys and their order"
        )
        let tbesg = try XCTUnwrap(lexicons.first { $0.moduleId == "tbesg" })
        XCTAssertEqual(tbesg.lexiconKey, "tbesg")
        XCTAssertEqual(tbesg.language, "greek")
        XCTAssertTrue(tbesg.isKeyedByStrongs)
        XCTAssertFalse(try XCTUnwrap(lexicons.first { $0.moduleId == "bdb" }).isKeyedByStrongs)
    }

    func testAWordHasAnEntryFromEveryBundledLexiconInItsLanguage() {
        let greek = LexiconLookup.allEntries(for: "G26")
        XCTAssertEqual(Set(greek.map(\.lexiconKey)), ["strongs", "dodson", "tbesg"])
        XCTAssertEqual(greek.first { $0.lexiconKey == "tbesg" }?.gloss, "love")

        let hebrew = LexiconLookup.allEntries(for: "H3")
        // The Hebrew word's own entry, and not the Aramaic one (BDB-10679,
        // H4's) that only mentions it.
        XCTAssertEqual(hebrew.filter { $0.lexiconKey == "bdb" }.compactMap(\.bdbId), ["BDB-4"],
                       "BDB is still reached through the bundle's mappings")
        XCTAssertFalse(hebrew.contains { $0.lexiconKey == "tbesg" })
    }

    func testBundledLexiconsKeepPaddedGreekAndHebrewNumbersApart() throws {
        let database = try UserModulesFixture.empty(in: self)
        let greek = LexiconLookup.allEntries(for: "g0026", database: database)
        XCTAssertEqual(greek.map(\.strongsId), ["G26", "G26", "G26"])
        XCTAssertEqual(greek.first { $0.lexiconKey == "strongs" }?.lemma, "ἀγάπη")
        let hebrew = LexiconLookup.allEntries(for: "H0026", database: database)
        XCTAssertEqual(hebrew.first { $0.lexiconKey == "strongs" }?.lemma, "אֲבִיגַיִל")
        XCTAssertFalse(hebrew.contains { $0.lexiconKey == "tbesg" })
        XCTAssertEqual(LexiconLookup.allEntries(for: "h0003", database: database).compactMap(\.bdbId), ["BDB-4"])
    }

    @MainActor
    func testAPaddedLinkKeepsItsHitCountUnderTheDisplayedNumber() async throws {
        let loader = LexiconLoader()
        loader.load(strongs: ["G0026"], restrictToLexicon: "strongs",
                    hebrewLexiconOrder: "", greekLexiconOrder: "", translationId: bundledID("KJV"))
        for await counts in loader.$strongsHitCounts.values where !counts.isEmpty {
            let entry = try XCTUnwrap(loader.cachedParsedData[LampExactID("strongs")]?.first?.entry)
            XCTAssertEqual(entry.strongsId, "G26")
            XCTAssertGreaterThan(try XCTUnwrap(counts[entry.strongsId]), 0)
            return
        }
        XCTFail("The loader finished without a count")
    }

    func testAnExtendedNumberOnlyTBESGHasIsLookedUpAndAnalysed() {
        XCTAssertEqual(LexiconLookup.allEntries(for: "G20001").map(\.lexiconKey), ["tbesg"])
        XCTAssertEqual(StrongsHeadword.lookUp("G20001").gloss, "be made desert")
    }

    /// The card names a word as the Mac does, and still says something where
    /// no lexicon has a gloss, as Hebrew's don't.
    func testTheCardNamesAWordByCoresRuleAndFallsBackToADefinition() {
        let faith = StrongsHeadword.lookUp("G4102")
        XCTAssertEqual(faith.lemma, "πίστις", "Strong's bare word, not Dodson's with its endings")
        XCTAssertEqual(faith.gloss, "faith", "TBESG's senses of one word read as their head")
        XCTAssertEqual(StrongsHeadword.lookUp("G86").gloss, "hell: Hades", "A single sense stays whole")
        // Strong's own definition, without the braces its Hebrew entries were
        // written in: the bundle strips that markup when it is built.
        XCTAssertEqual(StrongsHeadword.lookUp("H160").gloss, "affection (in a good or a bad sense)")
    }

    func testAUserWhoNeverChoseGetsStrongsThenTBESG() {
        // "strongs,dodson" is what every install held before TBESG.
        for order in ["strongs,dodson", LexiconLookup.defaultGreekOrder] {
            XCTAssertEqual(
                LexiconLookup.sortedEntries(for: "G26", orderString: order).map(\.lexiconKey),
                ["strongs", "tbesg", "dodson"]
            )
        }
        XCTAssertEqual(UserSettings().greekLexiconOrder, "strongs,tbesg")
    }

    func testAChosenOrderStillWins() {
        XCTAssertEqual(
            LexiconLookup.sortedEntries(for: "G26", orderString: "dodson,strongs").map(\.lexiconKey),
            ["dodson", "strongs", "tbesg"]
        )
        XCTAssertEqual(
            LexiconLookup.sortedEntries(for: "G26", orderString: "tbesg,dodson,strongs").map(\.lexiconKey),
            ["tbesg", "dodson", "strongs"]
        )
    }

    /// Greek from a headword and Hebrew from Strong's respelling, as the Mac
    /// says them; a key no dictionary has says nothing, so shows no button.
    func testAWordCanBeSaidFromItsEntries() {
        XCTAssertNotNil(PronounceButton.ipa(forKey: "G26"))
        XCTAssertNotNil(PronounceButton.ipa(forKey: "H3722"))
        XCTAssertNil(PronounceButton.ipa(forKey: "G99999"))
    }

    /// Modern Greek hands the Greek voice the word itself, the bare word
    /// rather than a lexicon's headword with its endings; Hebrew has the one
    /// reading whatever is chosen.
    func testAGreekWordCanBeSaidTheModernWay() {
        let modern = LampPronunciation.utterance(
            forKey: "G26", entries: PronounceButton.entries(forKey: "G26"), greekReading: .modern
        )
        XCTAssertEqual(modern?.word, "ἀγάπη")
        XCTAssertNil(modern?.ipa)
        XCTAssertEqual(modern?.voiceLanguage, LampPronunciation.greekVoiceLanguage)
        XCTAssertEqual(modern?.greekReading, .modern)

        let hebrew = LampPronunciation.utterance(
            forKey: "H160", entries: PronounceButton.entries(forKey: "H160"), greekReading: .modern
        )
        XCTAssertNotNil(hebrew?.ipa)
        XCTAssertNil(hebrew?.greekReading)
    }

    /// An entry glossed with the word leads every one that only says it in
    /// passing: before core's `LampModuleSearch.glossNames`, BDB's וְ ("so,
    /// then, and") led "grace", as on the Mac.
    func testADictionaryEntryGlossedWithTheWordLeads() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.dictionary]
        let results = try ModuleSearch.shared.search(query: "grace", filter: filter, limit: 50)
        let glossed = results.map { $0.glosses.contains { $0.lowercased() == "grace" } }
        XCTAssertEqual(glossed.first, true, "\(results.first?.title ?? "none"): \(results.first?.glosses ?? [])")
        let lastGlossed = try XCTUnwrap(glossed.lastIndex(of: true))
        let firstUnglossed = glossed.firstIndex(of: false) ?? glossed.count
        XCTAssertLessThan(lastGlossed, firstUnglossed, "\(results.prefix(12).map { "\($0.title) \($0.glosses)" })")
    }

    /// An entry opened from a hit marks what the search matched, by the
    /// rule its snippet was marked by: where a word starts with it, quoted
    /// whole, and at the right place after characters UTF-16 counts twice.
    func testAnEntryMarksWhatTheSearchMatched() {
        let text = "disgraceful, grace upon grace"
        let marked = LexiconSearchMarks.ranges(["grace"], in: text).map { (text as NSString).substring(with: $0) }
        XCTAssertEqual(marked, ["grace", "grace"])
        XCTAssertEqual(LexiconSearchMarks.ranges(["grace"], in: text).map(\.location), [13, 24])

        // Nothing starts with it: anywhere, as the snippet does.
        XCTAssertEqual(LexiconSearchMarks.ranges(["grac"], in: "disgraceful").count, 1)

        let quoted = "gracious grace"
        XCTAssertEqual(LexiconSearchMarks.ranges(["\"grace\""], in: quoted).map(\.location), [9])

        let wide = "𝔊 χάρις, grace"
        let found = LexiconSearchMarks.ranges(["grace"], in: wide)
        XCTAssertEqual(found.map { (wide as NSString).substring(with: $0) }, ["grace"])
        XCTAssertTrue(LexiconSearchMarks.matches(["χάρις"], wide))
        XCTAssertFalse(LexiconSearchMarks.matches([], wide))

        // Brackets in the text are the text: "[the]" keeps "Lord God" from
        // matching there, as the snippet and the search agree.
        let bracketed = "Lord [the] God; Lord God"
        XCTAssertEqual(LexiconSearchMarks.ranges(["\"Lord God\""], in: bracketed).map(\.location), [16])
        let cited = "see Mrk.16:[18] and Acts 28:5"
        XCTAssertEqual(
            LexiconSearchMarks.ranges(["\"Mrk.16:[18]\""], in: cited).map { (cited as NSString).substring(with: $0) },
            ["Mrk.16:[18]"]
        )

        // The direction marks drawn beside Hebrew are never searched.
        let hebrew = "גֵּבִים \u{200E}1Kgs 7:3"
        XCTAssertEqual(LexiconSearchMarks.ranges(["\"גֵּבִים 1Kgs\""], in: hebrew).count, 1)

        // A phrase across a line break matches, as the snippet reads it.
        let broken = "see\nQal, and see Qal"
        XCTAssertEqual(LexiconSearchMarks.ranges(["\"see Qal\""], in: broken).map(\.location), [0, 13])
    }

    /// A transliteration typed into Search names its entry, as on the Mac
    /// (owner, Nov 2026): "charis" opens on χάρις.
    func testATransliterationNamesItsEntry() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var filter = ModuleSearchFilter()
        filter.types = [.dictionary]
        let results = try ModuleSearch.shared.search(query: "charis", filter: filter, limit: 50)
        let first = try XCTUnwrap(results.first)
        XCTAssertEqual(first.strongsKey, "G5485", "\(results.prefix(5).map { "\($0.title) \($0.transliteration ?? "-")" })")
    }

    func testTBESGIsSearchedOnItsOwnAndListedForTheFilter() throws {
        var filter = ModuleSearchFilter()
        filter.types = [.dictionary]
        filter.moduleIds = ["tbesg"]
        let results = try ModuleSearch.shared.search(query: "love", filter: filter, limit: 50)
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.moduleId == "tbesg" }, "No user dictionary or other lexicon answers")
        XCTAssertTrue(results.contains { $0.strongsKey == "G26" })
        XCTAssertTrue(ModuleSearch.shared.getSearchableModules().contains {
            $0.id == "tbesg" && $0.type == .dictionary && $0.seriesAbbrev == "Greek"
        })
    }
}

// MARK: - The Septuagint section

/// The Hebrew a Greek word renders in the Septuagint, read from a lexicon's
/// notes, and the Hebrew word's verses with the Septuagint's Greek beside them.
final class StrongsSeptuagintTests: XCTestCase {

    /// A row is a psalm's title by its English counterpart, so a Hebrew
    /// text numbering the superscription as verse 1 still names it the
    /// title, and its first verse isn't one.
    func testARowIsATitleByItsEnglishCounterpart() {
        XCTAssertTrue(SeptuagintLoader.Verse.isTitle(19_003_000, hebrewNumbering: .standard(.english)))
        XCTAssertTrue(SeptuagintLoader.Verse.isTitle(19_003_001, hebrewNumbering: .standard(.original)))
        XCTAssertFalse(SeptuagintLoader.Verse.isTitle(19_003_002, hebrewNumbering: .standard(.original)))
        XCTAssertFalse(SeptuagintLoader.Verse.isTitle(19_003_001, hebrewNumbering: .standard(.english)))
    }

    /// A row in the Hebrew text's numbering opens where core says the
    /// reader's Bible shows it: a psalm's title as its title where that
    /// Bible holds one, else at verse 1 under the heading, and a verse the
    /// Hebrew numbers differently at its counterpart.
    func testARowOpensWhereCoreSaysTheReadersBibleShowsIt() {
        let english = LampVersification.standard(.english)
        XCTAssertEqual(
            SeptuagintLoader.Verse.readerVerse(19_003_000, hebrewNumbering: english, readerNumbering: english, holds: { _ in true }),
            19_003_000, "a Bible with a title row opens the title"
        )
        XCTAssertEqual(
            SeptuagintLoader.Verse.readerVerse(19_003_000, hebrewNumbering: english, readerNumbering: english, holds: { _ in false }),
            19_003_001, "one printing titles as headings opens verse 1"
        )
        XCTAssertEqual(
            SeptuagintLoader.Verse.readerVerse(
                19_051_003, hebrewNumbering: .standard(.original), readerNumbering: english, holds: { _ in false }
            ),
            19_051_001, "the Hebrew's 51:3 is the English 51:1"
        )
    }

    /// From the bundle: love's Hebrew, where that Hebrew stands in TAHOT, and
    /// the Septuagint's Greek for a psalm the two number differently.
    func testLovesHebrewIsFoundWithItsVersesAndTheGreekBesideThem() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let words = StrongsSeptuagint.words(forGreekKey: "G26")
        XCTAssertTrue(words.contains(LampSeptuagintHebrew(text: "אַהֲבָה", strongs: "H160")))
        XCTAssertEqual(StrongsSeptuagint.words(forGreekKey: "H160"), [], "Only a Greek word has the note")

        let translations = try TranslationDatabase.shared.getAllTranslations()
        let hebrew = try XCTUnwrap(StrongsSeptuagint.hebrewText(in: translations))
        let septuagint = try XCTUnwrap(StrongsSeptuagint.septuagintText(in: translations))
        XCTAssertEqual(hebrew.id, "TAHOT")
        XCTAssertEqual(septuagint.id, "LXX")

        let references = try TranslationDatabase.shared.strongsReferences(translationId: hebrew.id, key: "H160")
        XCTAssertTrue(references.contains(1_029_020), "Genesis 29:20, Jacob's love for Rachel")
        XCTAssertGreaterThan(references.count, 30)

        // Psalm 51:1 in TAHOT's English numbering is the Septuagint's 50:3,
        // its title taking two verses there.
        let greek = try await StrongsSeptuagint.greek(for: [19_051_001], hebrew: hebrew, septuagint: septuagint)
        XCTAssertTrue(greek[19_051_001]?.hasPrefix("Ἐλέησον") == true, greek[19_051_001] ?? "no verse")
    }

    /// For a reader with no Hebrew: love's Hebrew by its transliteration and
    /// the BSB's rendering, and Jacob's love for Rachel in the BSB's English,
    /// "love" marked where the BSB tags it, with the Greek under it.
    @MainActor
    func testLovesHebrewIsReadInTheEnglishBeingRead() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let loader = SeptuagintLoader()
        await loader.loadWords(key: "G26")
        let love = try XCTUnwrap(loader.words.first { $0.hebrew.strongs == "H160" })
        XCTAssertEqual(love.transliteration, "ʼahăbâh")

        await loader.loadCounts(key: "G26", translationId: bundledID("BSBs"))
        XCTAssertEqual(loader.renderings[love.id], "love")
        let counted = try XCTUnwrap(loader.words.first { $0.id == love.id })
        XCTAssertEqual(counted.references?.first, 1_029_020, "Genesis 29:20 comes first")

        await loader.loadVerses(for: counted, translationId: bundledID("BSBs"))
        guard case .rows(let rows) = loader.verses[love.id] else {
            return XCTFail("No verses: \(String(describing: loader.verses[love.id]))")
        }
        let genesis = try XCTUnwrap(rows.first { $0.reference == 1_029_020 })
        guard case .read(let english) = genesis.english else {
            return XCTFail("No English: \(genesis.english)")
        }
        XCTAssertEqual(english.reference, 1_029_020)
        XCTAssertEqual(genesis.shownReference, 1_029_020, "named and opened at the BSB's own number")
        let text = try XCTUnwrap(english.text, "the BSB tags love here")
        let scalars = Array(text.unicodeScalars)
        let first = try XCTUnwrap(english.marks.first)
        XCTAssertTrue(String(String.UnicodeScalarView(scalars[first.start..<first.end])).lowercased().contains("love"), text)
        guard case .text = genesis.greek else {
            return XCTFail("No Greek: \(genesis.greek)")
        }
    }

    /// Read in a text that tags none of the Hebrew, as the Septuagint itself
    /// doesn't, the verses still go by that text's numbers, which a tap
    /// opens at: Psalm 109:4 is its 108:4. Nothing is marked.
    @MainActor
    func testAVerseIsNumberedAsTheTextBeingReadNumbersItWithNothingToMark() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let loader = SeptuagintLoader()
        await loader.loadWords(key: "G26")
        await loader.loadCounts(key: "G26", translationId: "LXX")
        let love = try XCTUnwrap(loader.words.first { $0.hebrew.strongs == "H160" })
        XCTAssertTrue(love.references?.prefix(StrongsSeptuagint.shownVerses).contains(19_109_004) == true)

        await loader.loadVerses(for: love, translationId: "LXX")
        guard case .rows(let rows) = loader.verses[love.id] else {
            return XCTFail("No verses: \(String(describing: loader.verses[love.id]))")
        }
        let psalm = try XCTUnwrap(rows.first { $0.reference == 19_109_004 })
        guard case .read(let english) = psalm.english else {
            return XCTFail("No English: \(psalm.english)")
        }
        XCTAssertEqual(english.reference, 19_108_004)
        XCTAssertEqual(psalm.shownReference, 19_108_004)
        XCTAssertNil(english.text)
    }

    /// A tag's offsets count code points, which a word written with its
    /// accent as a separate mark has more of than Characters: sliced by
    /// Character, the mark would land a letter early.
    func testTheGreekIsMarkedByCodePoint() {
        let line = "e\u{0301}ν λόγος"
        XCTAssertEqual(
            StrongsSeptuagint.marked(line, at: [LampSeptuagintSection.Span(start: 4, end: 9)]),
            "e\u{0301}ν <mark>λόγος</mark>"
        )
        // A span past the end leaves the verse unmarked rather than cut.
        XCTAssertEqual(StrongsSeptuagint.marked(line, at: [LampSeptuagintSection.Span(start: 4, end: 40)]), line)
    }

    /// The Apostolic Bible Polyglot's word-order numerals are pieces of
    /// their own, set raised, even at the edge of the marked word; in an
    /// ordinary Bible the same digits are text, and a free number never is.
    func testAnInterlinearsWordOrderNumeralsAreSetApart() {
        let line = "than [2the 3love 1which] he had in 40 days"
        let love = [LampSeptuagintSection.Span(start: 12, end: 16)]
        XCTAssertEqual(StrongsSeptuagint.englishPieces(line, marks: love, isInterlinear: true), [
            .plain("than ["), .marker("2"), .plain("the "), .marker("3"),
            .match("love"),
            .plain(" "), .marker("1"), .plain("which] he had in 40 days"),
        ])
        XCTAssertEqual(StrongsSeptuagint.englishPieces(line, marks: love, isInterlinear: false), [
            .plain("than [2the 3"), .match("love"), .plain(" 1which] he had in 40 days"),
        ])
    }

    /// Every place the word is tagged is marked in the English, as every
    /// place the Greek word stands is marked in the Greek: "light" twice in
    /// Genesis 1:3, and a word-order numeral before the second still raised.
    func testEveryTaggedPlaceInTheEnglishIsMarked() {
        let line = "Let there be light! And 2there was 1light."
        XCTAssertEqual(
            StrongsSeptuagint.englishPieces(
                line,
                marks: [LampSeptuagintSection.Span(start: 13, end: 19), LampSeptuagintSection.Span(start: 35, end: 41)],
                isInterlinear: true
            ),
            [.plain("Let there be "), .match("light!"), .plain(" And "), .marker("2"),
             .plain("there was "), .marker("1"), .match("light"), .plain(".")]
        )
    }

    /// A word's own numeral stands just before it, where its mark begins:
    /// ABP Song of Songs 8:6, "[3is strong 4as 5death 1the 2love]", with
    /// "love" marked. Split on the whole line, the 2 is still raised.
    func testANumeralAtAMarksEdgeIsStillRaised() {
        let line = "for [3is strong 4as 5death 1the 2love];"
        XCTAssertEqual(
            StrongsSeptuagint.englishPieces(
                line, marks: [LampSeptuagintSection.Span(start: 33, end: 37)], isInterlinear: true
            ),
            [.plain("for ["), .marker("3"), .plain("is strong "), .marker("4"), .plain("as "),
             .marker("5"), .plain("death "), .marker("1"), .plain("the "), .marker("2"),
             .match("love"), .plain("];")]
        )
    }

    /// From the bundle: the BSB tags אוֹר twice in Genesis 1:3, and the row's
    /// English carries both places.
    @MainActor
    func testARowsEnglishCarriesEveryPlaceTheWordIsTagged() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let loader = SeptuagintLoader()
        await loader.loadWords(key: "G5457")
        await loader.loadCounts(key: "G5457", translationId: bundledID("BSBs"))
        let light = try XCTUnwrap(loader.words.first { $0.hebrew.strongs == "H216" })
        await loader.loadVerses(for: light, translationId: bundledID("BSBs"), references: [1_001_003])
        guard case .rows(let rows) = loader.verses[light.id], let row = rows.first else {
            return XCTFail("No verses: \(String(describing: loader.verses[light.id]))")
        }
        guard case .read(let english) = row.english else { return XCTFail("No English: \(row.english)") }
        XCTAssertEqual(english.marks.count, 2, english.text ?? "untagged")
    }

    /// The tagged Septuagint counts ἀγάπη itself, and love's Hebrew is
    /// narrowed to the verses where the Septuagint uses it, with the Greek
    /// word marked where it stands in each one.
    @MainActor
    func testLovesHebrewIsNarrowedToTheVersesTheSeptuagintRendersWithIt() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let loader = SeptuagintLoader()
        await loader.loadWords(key: "G26")
        let own = try XCTUnwrap(loader.own, "the Septuagint tags ἀγάπη")
        XCTAssertEqual(loader.tagging, .tagged(own.translationName))
        XCTAssertNotNil(LampSeptuagintSection.contrast(newTestament: loader.newTestament, septuagint: own))

        await loader.loadCounts(key: "G26", translationId: "BSBs")
        XCTAssertTrue(loader.hasCrossed)
        let love = try XCTUnwrap(loader.words.first { $0.hebrew.strongs == "H160" })
        let all = try XCTUnwrap(love.references)
        let rendered = try XCTUnwrap(loader.renderedVerses[love.id])
        XCTAssertFalse(rendered.isEmpty)
        XCTAssertTrue(Set(rendered).isSubset(of: Set(all)))

        await loader.loadVerses(for: love, translationId: "BSBs", references: rendered)
        guard case .rows(let rows) = loader.verses[love.id] else {
            return XCTFail("No verses: \(String(describing: loader.verses[love.id]))")
        }
        XCTAssertEqual(rows.map(\.reference), Array(rendered.prefix(StrongsSeptuagint.shownVerses)))
        var marked = 0
        for row in rows {
            guard case .text(let greek) = row.greek, let spans = loader.greekMarks[row.reference] else { continue }
            let line = StrongsSeptuagint.marked(greek, at: spans)
            if let open = line.range(of: "<mark>") {
                marked += 1
                XCTAssertTrue(line[open.upperBound...].hasPrefix("ἀγάπ"), line)
            }
        }
        XCTAssertGreaterThan(marked, 0, "the Greek word is marked in the verses it stands in")
    }
}

// MARK: - A note's pictures

extension LibrarySyncPassTests {
    private var picture: DevotionalMediaReference {
        DevotionalMediaReference(id: "pic", type: .image, filename: "pic.jpg", mimeType: "image/jpeg")
    }

    /// A notes module's picture, kept once for the module.
    private var picturePath: String { "NoteMedia/\(moduleId!)/pic.jpg" }

    /// The notes file as another device would publish it: note "a" as given,
    /// exported from here, then this device's own copy put back as it was.
    private func publishNoteElsewhere(_ change: (inout NoteEntry) throws -> Void) async throws {
        let original = try XCTUnwrap(database.getNoteEntry(id: "a"))
        var note = original
        try change(&note)
        try database.write { db in try note.update(db) }
        let module = try XCTUnwrap(database.registry.getModule(id: moduleId))
        let theirs = try ModuleSyncManager.shared.exportNoteModuleToSQLite(module)
        try database.write { db in try original.update(db) }
        try await publishElsewhere(notesPath, theirs)
    }

    private func publishElsewhere(_ path: String, _ data: Data) async throws {
        let previous = await server.file(path)?.revision
        let revision = await server.seed(path, data)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.recordingWrite(
                path, revision: revision, replacing: previous, at: ModuleDatabase.nowMilliseconds()
            )
        }
    }

    func testAPictureAttachedElsewhereArrivesWithItsNote() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()

        let bytes = Data("a picture".utf8)
        try await publishElsewhere(picturePath, bytes)
        try await publishNoteElsewhere { note in
            note.content = "Note a ![](media/pic)"
            note.mediaJson = try NoteMedia.appending(picture, to: nil)
            note.lastModified = 1_788_132_400
        }

        _ = try await pass().run()

        let note = try XCTUnwrap(database.getNoteEntry(id: "a"))
        XCTAssertEqual(note.media.map(\.id), ["pic"], "the note names its picture")
        let file = try XCTUnwrap(NoteMedia.url(for: picture, moduleId: moduleId, verseId: 43_001_001))
        XCTAssertEqual(try Data(contentsOf: file), bytes, "and the picture is here")
    }

    /// Changed on both devices at the same moment, a note is set aside for
    /// the reader to choose, and the other device's copy keeps its pictures:
    /// choosing it must not write its text with an empty list of what its
    /// `media/` links name.
    func testANoteSetAsideAsAConflictKeepsTheOtherCopysPictures() async throws {
        try saveNotesModule(notes: ["a"])
        _ = try await pass().run()
        defer {
            try? database.write { db in
                try db.execute(sql: "DELETE FROM sync_pending_module_conflicts WHERE module_id = ?", arguments: [self.moduleId])
            }
        }
        try await publishNoteElsewhere { note in
            note.content = "There ![](media/pic)"
            note.mediaJson = try NoteMedia.appending(picture, to: nil)
            note.lastModified = 1_788_132_400
        }
        // Edited here at the same moment, so neither copy is newer.
        try database.write { db in
            try db.execute(sql: """
                UPDATE note_entries SET content = 'Here', last_modified = 1788132400 WHERE id = 'a' AND module_id = ?
                """, arguments: [moduleId])
        }

        _ = try? await pass().run()

        let payloads = try database.read { db in
            try Data.fetchAll(db, sql: """
                SELECT payload FROM sync_pending_module_conflicts WHERE module_id = ? AND type = 'notes'
                """, arguments: [self.moduleId])
        }
        let conflict = try JSONDecoder().decode(NoteConflict.self, from: XCTUnwrap(payloads.first))
        XCTAssertEqual(conflict.cloudEntry.content, "There ![](media/pic)")
        XCTAssertEqual(conflict.cloudEntry.media.map(\.id), ["pic"])
    }

    /// A file from a device that can't hold pictures says nothing about them.
    func testANotesFileWrittenBeforePicturesLeavesThemHere() async throws {
        try saveNotesModule(notes: ["a"])
        var note = try XCTUnwrap(database.getNoteEntry(id: "a"))
        note.mediaJson = try NoteMedia.appending(picture, to: nil)
        try database.saveImportedNoteEntry(note)
        try attachHere(picture, verseId: note.verseId)
        _ = try await pass().run()

        note.content = "Edited where pictures are unknown"
        note.lastModified = 1_788_132_400
        try await publishElsewhere(notesPath, try notesFileWithoutMedia([note]))

        _ = try await pass().run()

        let stored = try XCTUnwrap(database.getNoteEntry(id: "a"))
        XCTAssertEqual(stored.content, "Edited where pictures are unknown")
        XCTAssertEqual(stored.media.map(\.id), ["pic"], "the picture is kept")
    }

    /// One that can hold them is believed, including when it says there are none.
    func testAPictureRemovedElsewhereIsRemovedHere() async throws {
        try saveNotesModule(notes: ["a"])
        var note = try XCTUnwrap(database.getNoteEntry(id: "a"))
        note.mediaJson = try NoteMedia.appending(picture, to: nil)
        try database.saveImportedNoteEntry(note)
        _ = try await pass().run()

        try await publishNoteElsewhere { note in
            note.mediaJson = "[]"
            note.lastModified = 1_788_132_400
        }

        _ = try await pass().run()

        XCTAssertEqual(try XCTUnwrap(database.getNoteEntry(id: "a")).media.count, 0)
    }

    /// A picture's file, as attaching it here leaves it.
    private func attachHere(_ ref: DevotionalMediaReference, verseId: Int) throws {
        try FileManager.default.createDirectory(
            at: NoteMedia.folder(moduleId: moduleId, verseId: verseId), withIntermediateDirectories: true
        )
        try Data("a picture".utf8).write(to: NoteMedia.expectedURL(for: ref, moduleId: moduleId, verseId: verseId))
    }

    /// The notes file as a Lamp from before notes carried pictures wrote it.
    private func notesFileWithoutMedia(_ notes: [NoteEntry]) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE module_meta (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT,
                    author TEXT, version TEXT, is_editable INTEGER DEFAULT 1
                );
                CREATE TABLE note_entries (
                    id TEXT PRIMARY KEY, module_id TEXT NOT NULL, verse_id INTEGER NOT NULL,
                    book INTEGER NOT NULL, chapter INTEGER NOT NULL, verse INTEGER NOT NULL,
                    title TEXT, content TEXT NOT NULL, verse_refs_json TEXT,
                    last_modified INTEGER, footnotes_json TEXT, search_text TEXT,
                    record_change_tag TEXT
                );
                """)
            try db.execute(
                sql: "INSERT INTO module_meta (id, name, is_editable) VALUES (?, 'My Notes', 1)",
                arguments: [moduleId]
            )
            for note in notes {
                try db.execute(sql: """
                    INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, content, last_modified)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        note.id, note.moduleId, note.verseId, note.book, note.chapter, note.verse,
                        note.content, note.lastModified,
                    ])
            }
        }
        try queue.close()
        return try XCTUnwrap((try Data(contentsOf: url) as NSData).compressed(using: .zlib) as Data)
    }
}

extension LibrarySyncPassTests {
    /// A picture's file in the module media cache, where a book's import or
    /// a sync leaves it.
    private func cachePicture(_ path: String, of moduleId: String, _ bytes: Data) throws {
        let url = ModuleMediaStorage.shared.mediaDirectory(for: moduleId).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    /// A book installed here: a module with a file, read-only.
    private func saveBook(_ id: String) throws {
        try database.saveModule(Module(
            id: id, type: .book, name: "A Book", filePath: "\(id).lamp", isEditable: false
        ))
    }

    /// The cache a book's pictures are kept in also holds commentaries',
    /// dictionaries' and notes' pictures. Only a book's go up as a book's:
    /// those of the books here, and of any the library already holds
    /// pictures for.
    func testOnlyABooksPicturesGoUpFromTheCacheTheyShare() async throws {
        let book = "\(moduleId!)-book", named = "\(moduleId!)-named", commentary = "\(moduleId!)-commentary"
        defer {
            for id in [book, named, commentary] { try? ModuleMediaStorage.shared.deleteAllMedia(for: id) }
            try? database.deleteModule(id: book)
        }
        try saveBook(book)
        try cachePicture("figures/map.png", of: book, Data("the book's map".utf8))
        try cachePicture("cover.png", of: named, Data("a cover".utf8))
        try cachePicture("plate.png", of: commentary, Data("a commentary's plate".utf8))
        try await publishElsewhere("BookMedia/\(named)/title.png", Data("already there".utf8))

        _ = try await pass().run()

        let map = await server.file("BookMedia/\(book)/figures/map.png")
        XCTAssertEqual(map?.data, Data("the book's map".utf8), "a book here sends its pictures")
        let cover = await server.file("BookMedia/\(named)/cover.png")
        XCTAssertEqual(cover?.data, Data("a cover".utf8), "as does one whose pictures the library holds")
        let plate = await server.file("BookMedia/\(commentary)/plate.png")
        XCTAssertNil(plate, "a commentary's picture never goes up as a book's")
    }

    /// A book deleted elsewhere can leave its pictures named on the server.
    /// A commentary here under the same ID keeps its own pictures here.
    func testACommentaryUnderADeletedBooksIDKeepsItsPictures() async throws {
        let study = "\(moduleId!)-study"
        defer {
            try? ModuleMediaStorage.shared.deleteAllMedia(for: study)
            try? database.deleteModule(id: study)
        }
        try database.saveModule(Module(
            id: study, type: .commentary, name: "A Study", filePath: "\(study).lamp", isEditable: false
        ))
        try cachePicture("plate.png", of: study, Data("the commentary's plate".utf8))
        try await publishElsewhere("BookMedia/\(study)/left.png", Data("the deleted book's".utf8))

        _ = try await pass().run()

        let plate = await server.file("BookMedia/\(study)/plate.png")
        XCTAssertNil(plate, "the commentary's picture doesn't go up as the book's")
    }

    /// A book imported here naming two pictures by escaped names,
    /// `plates/Figure%201.png` and `plates/Figure%202.png`, with neither
    /// file beside it. Removed, with its pictures, by the defer it returns.
    private func importPlatesBook(_ book: String) async throws -> () -> Void {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(book, isDirectory: true)
        let cleanUp = { [database] in
            try? FileManager.default.removeItem(at: folder)
            try? database.deleteAllEntriesForModule(moduleId: book)
            try? database.deleteModule(id: book)
            try? ModuleMediaStorage.shared.deleteAllMedia(for: book)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = folder.appendingPathComponent("book.json")
        try Data("""
        {
          "meta": {"schemaVersion": "1.0", "id": "\(book)", "type": "book", "title": "Plates", "language": "en"},
          "sections": [{"id": "one", "type": "chapter", "title": "One",
                        "content": [{"type": "paragraph", "content": {"text": "Plates."}}]}],
          "media": [
            {"id": "one", "type": "image", "filename": "plates/Figure%201.png", "mimeType": "image/png"},
            {"id": "two", "type": "image", "filename": "plates/Figure%202.png", "mimeType": "image/png"}
          ]
        }
        """.utf8).write(to: json)
        try await ModuleSyncManager.shared.importDocument(ModuleSyncManager.readDocument(at: json))
        return cleanUp
    }

    /// A picture the library holds for a book deleted elsewhere, whose ID is
    /// a commentary's here, would be written over the commentary's own in
    /// the folder they'd share. It is kept off this device, and the pass
    /// neither fails for it nor fetches it again.
    func testABooksPictureUnderACommentarysIDIsKeptOffThisDevice() async throws {
        let study = "\(moduleId!)-study"
        defer {
            try? ModuleMediaStorage.shared.deleteAllMedia(for: study)
            try? database.deleteModule(id: study)
        }
        try database.saveModule(Module(
            id: study, type: .commentary, name: "A Study", filePath: "\(study).lamp", isEditable: false
        ))
        let own = Data("the commentary's map".utf8)
        try cachePicture("map.png", of: study, own)
        let path = "BookMedia/\(study)/map.png"
        try await publishElsewhere(path, Data("the deleted book's map".utf8))

        guard case .synced(_, let first) = try await pass().run() else { return XCTFail("the first pass syncs") }
        guard case .synced(_, let second) = try await pass().run() else { return XCTFail("the second pass syncs") }

        let kept = ModuleMediaStorage.shared.mediaDirectory(for: study).appendingPathComponent("map.png")
        XCTAssertEqual(try Data(contentsOf: kept), own, "the commentary's picture is its own")
        XCTAssertTrue(first.broughtDown.contains(path), "taken once, as here")
        XCTAssertFalse(second.broughtDown.contains(path), "and not fetched again")

        // Deleted elsewhere: the pass still syncs, reports no deletion left
        // undone, and the commentary's picture stays.
        let stored = await server.file(path)
        let revision = try XCTUnwrap(stored?.revision)
        _ = try await LampSyncSettingsStore.update(in: storage) { bundle in
            bundle.manifest = try bundle.manifest.removing(
                path, at: ModuleDatabase.nowMilliseconds() + 1_000, revision: revision
            )
        }
        try await server.delete(path, condition: .ifRevision(revision))
        guard case .synced(_, let third) = try await pass().run() else { return XCTFail("the third pass syncs") }

        XCTAssertFalse(third.deletionsNotCarriedOut.contains(path), "nothing reported as left undone")
        XCTAssertTrue(third.sent.isEmpty, "and nothing sent back")
        XCTAssertEqual(try Data(contentsOf: kept), own, "the commentary's picture is still its own")
    }

    /// A book brought in by the older module sync fetches each picture where
    /// a pass publishes it, by the name decoded, and one sent before that at
    /// the name as the book writes it.
    func testAnOlderDownloadFindsAPictureUnderEitherName() async throws {
        let book = "\(moduleId!)-book"
        let cleanUp = try await importPlatesBook(book)
        defer { cleanUp() }

        let earlier = Data("sent by its written name".utf8), published = Data("published decoded".utf8)
        _ = await server.seed("BookMedia/\(book)/plates/Figure%201.png", earlier)
        _ = await server.seed(
            try LampSyncFolderLayout.bookMediaPath(moduleID: book, path: "plates/Figure 2.png"), published
        )

        try await ModuleSyncManager.shared.downloadBookMedia(moduleId: book, from: storage)

        for (name, bytes) in [("plates/Figure%201.png", earlier), ("plates/Figure%202.png", published)] {
            let ref = MediaReference(type: .image, filename: name, mimeType: "image/png")
            let found = try XCTUnwrap(ModuleMediaStorage.shared.bookMediaURL(for: ref, moduleId: book), name)
            XCTAssertEqual(found.lastPathComponent, name == "plates/Figure%201.png" ? "Figure 1.png" : "Figure 2.png")
            XCTAssertEqual(try Data(contentsOf: found), bytes, name)
        }
    }

    /// Only a server that says there is no picture by the name decoded is
    /// asked for it by the name as written. One that fails to send it may
    /// still have it, and the other name may be another picture, which
    /// would be kept under this one's name for good.
    func testAnOlderDownloadTriesTheWrittenNameOnlyForOneThatIsntThere() async throws {
        let book = "\(moduleId!)-book"
        let cleanUp = try await importPlatesBook(book)
        defer { cleanUp() }
        let decoded = try LampSyncFolderLayout.bookMediaPath(moduleID: book, path: "plates/Figure 1.png")
        let failing = FailingPictureStorage(
            failing: decoded,
            files: ["BookMedia/\(book)/plates/Figure%201.png": Data("another picture".utf8)]
        )

        do {
            try await ModuleSyncManager.shared.downloadBookMedia(moduleId: book, from: failing)
            XCTFail("the server's failure is the download's")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }

        let ref = MediaReference(type: .image, filename: "plates/Figure%201.png", mimeType: "image/png")
        XCTAssertNil(ModuleMediaStorage.shared.bookMediaURL(for: ref, moduleId: book), "nothing kept under its name")
    }

    /// A picture that arrives where core won't let it be kept, through a
    /// link, fails the pass rather than being recorded as taken, so it is
    /// neither written through the link nor taken as here.
    func testAPictureThatCantBeKeptHereIsntRecordedAsTaken() async throws {
        let book = "\(moduleId!)-book"
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("elsewhere-\(book)", isDirectory: true)
        let cache = ModuleMediaStorage.shared.mediaDirectory(for: book)
        defer {
            try? FileManager.default.removeItem(at: cache)
            try? FileManager.default.removeItem(at: elsewhere)
            try? database.deleteModule(id: book)
        }
        try saveBook(book)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: elsewhere)
        let path = "BookMedia/\(book)/map.png"
        try await publishElsewhere(path, Data("the map".utf8))

        _ = try? await pass().run()

        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("map.png").path))
        XCTAssertNil(try database.syncFileRecord(source: source, path: path))
    }

    // MARK: - Dictionary pictures

    private func dictionaryFolder(_ id: String) -> URL {
        ModuleMediaStorage.shared.dictionaryFolders(for: id, among: [id]).install
    }

    func testAbsentDictionaryWithholdsRemoteAndLeftoverPictures() async throws {
        try XCTSkipIf(ModuleSyncManager.shared.getStorage() != nil, "Sync is on")
        let id = moduleId!
        try saveCommentary(id)
        let folder = dictionaryFolder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("left".utf8).write(to: folder.appendingPathComponent("left.png"))
        let path = "DictionaryMedia/\(id)/map.png"
        try await publishElsewhere(path, Data("map".utf8))

        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("Expected a sync") }

        XCTAssertFalse(report.broughtDown.contains(path))
        XCTAssertNil(try database.syncFileRecord(source: source, path: path))
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true)
        let sent = await server.writes
        XCTAssertFalse(sent.contains { $0.hasSuffix("/left.png") })
        let fetches = await server.fetches
        XCTAssertFalse(fetches.contains(path))
    }

    func testHeldDictionarySendsAndReceivesPicturesOnce() async throws {
        try XCTSkipIf(ModuleSyncManager.shared.getStorage() != nil, "Sync is on")
        let id = moduleId!
        try database.saveModule(Module(id: id, type: .dictionary, name: "Sample", filePath: "\(id).lamp", isEditable: false))
        let folder = dictionaryFolder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("plan".utf8).write(to: folder.appendingPathComponent("plan.png"))
        let map = "DictionaryMedia/\(id)/map.png", plan = "DictionaryMedia/\(id)/plan.png"
        try await publishElsewhere(map, Data("map".utf8))

        guard case .synced(_, let first) = try await pass().run() else { return XCTFail("Expected a sync") }

        XCTAssertEqual(LibrarySyncPass.modulePath(forMedia: map), "Dictionaries/\(id).lamp")
        XCTAssertTrue(LibrarySyncPass.confirmsByReading(.dictionaryMedia))
        XCTAssertTrue(first.broughtDown.contains(map))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("map.png")), Data("map".utf8))
        let uploaded = await server.file(plan)
        XCTAssertEqual(uploaded?.data, Data("plan".utf8))
        guard case .synced(_, let next) = try await pass().run() else { return XCTFail("Expected a sync") }
        XCTAssertFalse(next.broughtDown.contains(map))
        XCTAssertFalse(next.sent.contains(plan))
    }

    func testCollidingDictionaryKeepsItsMemberPictureOffDevice() async throws {
        try XCTSkipIf(ModuleSyncManager.shared.getStorage() != nil, "Sync is on")
        let id = moduleId!
        try database.saveModule(Module(id: id, type: .dictionary, name: "Sample", filePath: "\(id).lamp", isEditable: false))
        let folder = dictionaryFolder(id)
        let path = "DictionaryMedia/\(id)/map.png"
        let manifest = try LampSyncLibraryManifest()
            .recordingWrite(path, revision: "1", replacing: nil, at: 100)
            .recordingWrite("DictionaryMedia/\(id.uppercased())/other.png", revision: "2", replacing: nil, at: 101)
        let library = PhonePassLibrary(storage: storage, source: source, deviceName: "Phone", database: database)
        addTeardownBlock {
            await library.cleanUp()
            try? FileManager.default.removeItem(at: folder)
        }
        await library.open(LampSyncSettingsBundle(manifest: manifest))
        let gathered = try await library.gather()
        XCTAssertTrue(gathered.heldWithoutAFile.contains(path))

        let result = try await LampSyncScratchFile.with { file in
            try Data("map".utf8).write(to: file)
            return try await library.install(path, from: file)
        }
        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("map.png").path))
    }

    func testInstallingDictionaryFetchesSharedPictureByNameAndSkipsOtherSpellings() async throws {
        try XCTSkipIf(ModuleSyncManager.shared.getStorage() != nil, "Sync is on")
        let id = moduleId!
        let folder = dictionaryFolder(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = #"""
            {"meta":{"schemaVersion":"3.1","id":"\#(id)","type":"dictionary","name":"Sample",
                     "keyType":"headword","language":"english"},
             "media":[{"id":"map","type":"image","filename":"map.png","mimeType":"image/png"},
                      {"id":"later","type":"image","filename":"later.png","mimeType":"image/png"},
                      {"id":"plan","type":"image","filename":"plan.png","mimeType":"image/png"}],
             "entries":[
               {"key":"one","lemma":"One","blocks":[{"type":"figure","caption":"A map.",
                   "children":[{"type":"image","mediaId":"map"}]},{"type":"image","mediaId":"later"}]},
               {"key":"two","lemma":"Two","blocks":[{"type":"image","mediaId":"map"},{"type":"image","mediaId":"plan"}]}]}
            """#
        let file = try LampModuleCompiler().compile(
            data: Data(source.utf8), sourceFilename: "\(id).json",
            destinationURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(id).lamp")
        ).outputURL
        defer { try? FileManager.default.removeItem(at: file) }
        let path = "DictionaryMedia/\(id)/map.png"
        await server.seed(path, Data("map".utf8))
        try await publishElsewhere("DictionaryMedia/\(id)/Plan.png", Data("other".utf8))
        try await publishElsewhere("Dictionaries/\(id).lamp", Data(contentsOf: file))

        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("Expected a sync") }

        let fetches = await server.fetches.filter { $0.hasPrefix("DictionaryMedia/\(id)/") }
        XCTAssertEqual(fetches.sorted(), ["DictionaryMedia/\(id)/later.png", path])
        XCTAssertFalse(report.broughtDown.contains(path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("map.png")), Data("map".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("later.png").path))
    }

    // MARK: - A commentary's pictures

    /// A commentary held here: a module with a file, read-only.
    private func saveCommentary(_ id: String) throws {
        try database.saveModule(Module(
            id: id, type: .commentary, name: "A Study", filePath: "\(id).lamp", isEditable: false
        ))
    }

    /// Where core keeps `id`'s pictures here, told apart from `among`.
    private func commentaryFolder(_ id: String, among: [String]? = nil) -> URL {
        ModuleMediaStorage.shared.commentaryFolders(for: id, among: among ?? [id]).install
    }

    private func cacheCommentaryPicture(_ name: String, of id: String, _ bytes: Data) throws {
        let url = commentaryFolder(id).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    /// Removes the commentary `id`, its rows and its pictures, in both caches.
    private func removeCommentary(_ id: String) {
        try? FileManager.default.removeItem(at: commentaryFolder(id))
        try? ModuleMediaStorage.shared.deleteAllMedia(for: id)
        try? database.deleteAllEntriesForModule(moduleId: id)
        try? database.deleteModule(id: id)
    }

    /// A commentary volume on Genesis compiled by core, its `media_json`
    /// naming `pictures` (as the 2.3 fixture above writes it), as the
    /// server holds it.
    private func commentaryFile(_ id: String, pictures: [String]) throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let volume = #"""
            {"meta": {"schemaVersion": "2.2", "id": "\#(id)", "type": "commentary", "seriesAbbrev": "ST", "seriesFull": "A Study", "title": "Genesis"},
             "book": "Gen", "bookNumber": 1,
             "chapters": [{"chapter": 1, "sections": [{"title": "C", "sv": 1001001, "ev": 1001002,
               "pericopae": [{"title": "B", "sv": 1001001, "ev": 1001002,
                 "verses": [{"sv": 1001001, "commentary": [{"type": "paragraph", "text": "A note"}]}]}]}]}]}
            """#
        let compiled = folder.appendingPathComponent("\(id).lamp")
        _ = try LampModuleCompiler().compile(data: Data(volume.utf8), sourceFilename: "\(id).json", destinationURL: compiled)
        let sqlite = folder.appendingPathComponent("module.sqlite")
        try LampZlib.decompress(Data(contentsOf: compiled), to: sqlite)
        let queue = try DatabaseQueue(path: sqlite.path)
        let media = pictures.enumerated().map {
            ["id": "m\($0.offset)", "type": "image", "filename": $0.element, "mimeType": "image/jpeg"]
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: media), as: UTF8.self)
        try queue.write { db in
            try db.execute(sql: "UPDATE commentary_books SET media_json = ?", arguments: [json])
        }
        try queue.close()
        let file = folder.appendingPathComponent("given.lamp")
        try LampZlib.compress(fileAt: sqlite, to: file)
        return try Data(contentsOf: file)
    }

    /// One published elsewhere for a commentary held here arrives where its
    /// reader looks, under `CommentaryMediaCache`, and is recorded taken: a
    /// second pass brings nothing and sends nothing.
    func testACommentarysPictureFromElsewhereArrivesWhereTheReaderLooks() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study)
        let path = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        let bytes = Data("the plate".utf8)
        try await publishElsewhere(path, bytes)

        guard case .synced(_, let first) = try await pass().run() else { return XCTFail("the first pass syncs") }

        XCTAssertTrue(first.broughtDown.contains(path))
        let found = try XCTUnwrap(
            ModuleMediaStorage.shared.commentaryMediaURL(filename: "plate.jpg", moduleId: study, among: [study])
        )
        XCTAssertEqual(try Data(contentsOf: found), bytes)
        XCTAssertEqual(found.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "CommentaryMediaCache")
        XCTAssertNotNil(try database.syncFileRecord(source: source, path: path))

        guard case .synced(_, let second) = try await pass().run() else { return XCTFail("the second pass syncs") }
        XCTAssertEqual(second.broughtDown, [], "nothing brought down again")
        XCTAssertEqual(second.sent, [], "nor sent back")
    }

    /// A commentary's own pictures go up under `CommentaryMedia`; a removed
    /// book's left in the module cache under the commentary's ID never do,
    /// as the commentary's or as the book's. A second pass sends nothing.
    func testABooksLeftoverBesideASameIDCommentaryNeverReachesItsPictures() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study)
        try cacheCommentaryPicture("plate.jpg", of: study, Data("the commentary's plate".utf8))
        try cachePicture("left.png", of: study, Data("a removed book's".utf8))

        guard case .synced(_, let first) = try await pass().run() else { return XCTFail("the first pass syncs") }

        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        let sent = await server.file(plate)
        XCTAssertEqual(sent?.data, Data("the commentary's plate".utf8))
        XCTAssertEqual(first.sent.filter { $0.contains(study) }, [plate], "only the commentary's own picture")
        let left = await server.file("CommentaryMedia/\(study)/left.png")
        XCTAssertNil(left)
        let asBook = await server.file("BookMedia/\(study)/left.png")
        XCTAssertNil(asBook)

        guard case .synced(_, let second) = try await pass().run() else { return XCTFail("the second pass syncs") }
        XCTAssertEqual(second.sent, [])
        XCTAssertEqual(second.broughtDown, [])
    }

    /// The pictures of a commentary not held here are withheld: not
    /// fetched, not recorded, still the library's; and what such a
    /// commentary left in its folder here doesn't go up.
    func testThePicturesOfACommentaryNotHeldHereAreWithheld() async throws {
        let gone = "\(moduleId!)-gone"
        defer { removeCommentary(gone) }
        let path = try LampSyncFolderLayout.commentaryMediaPath(moduleID: gone, filename: "plate.jpg")
        try await publishElsewhere(path, Data("the plate".utf8))
        try cacheCommentaryPicture("left.jpg", of: gone, Data("left behind".utf8))

        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("the pass syncs") }

        XCTAssertFalse(report.broughtDown.contains(path), "not fetched")
        XCTAssertNil(try database.syncFileRecord(source: source, path: path), "not recorded")
        XCTAssertFalse(FileManager.default.fileExists(atPath: commentaryFolder(gone).appendingPathComponent("plate.jpg").path))
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: path)?.isMember, true, "still the library's")
        let left = await server.file("CommentaryMedia/\(gone)/left.jpg")
        XCTAssertNil(left, "a leftover of a commentary not here doesn't go up")
        XCTAssertEqual(report.sent.filter { $0.contains(gone) }, [])
    }

    /// Removed here, a commentary's pictures stay the library's: none is
    /// deleted on the server or here, and one another device adds after is
    /// not fetched.
    func testRemovingACommentaryLeavesItsPicturesInTheLibrary() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study)
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        try await publishElsewhere(plate, Data("the plate".utf8))
        guard case .synced(_, let first) = try await pass().run() else { return XCTFail("the first pass syncs") }
        XCTAssertTrue(first.broughtDown.contains(plate))

        try database.deleteModule(id: study)
        let later = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "later.jpg")
        try await publishElsewhere(later, Data("added elsewhere".utf8))
        guard case .synced(_, let second) = try await pass().run() else { return XCTFail("the second pass syncs") }

        let kept = await server.file(plate)
        XCTAssertEqual(kept?.data, Data("the plate".utf8), "the server keeps it")
        let deletes = await server.deletes
        XCTAssertFalse(deletes.contains(plate))
        let written = try await bundle()
        XCTAssertEqual(written.manifest.entry(at: plate)?.isMember, true, "and so does the library")
        XCTAssertEqual(written.manifest.entry(at: later)?.isMember, true)
        XCTAssertFalse(second.broughtDown.contains(later), "one added since isn't fetched")
        XCTAssertNil(try database.syncFileRecord(source: source, path: later))
        XCTAssertTrue(FileManager.default.fileExists(atPath: commentaryFolder(study).appendingPathComponent("plate.jpg").path))
    }

    /// A commentary held here whose ID shares its folder, as the volume
    /// compares names, with another the library names has no folder here:
    /// its picture is kept off this device, taken as here with nothing
    /// written, so the pass neither fails for it nor fetches it again.
    func testACommentarysPictureWithNoFolderHereIsKeptOff() async throws {
        let study = "\(moduleId!)-study", other = "\(moduleId!)-study".uppercased()
        defer { removeCommentary(study) }
        try saveCommentary(study)
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        try await publishElsewhere(plate, Data("the plate".utf8))
        try await publishElsewhere(
            try LampSyncFolderLayout.commentaryMediaPath(moduleID: other, filename: "map.jpg"), Data("another's".utf8)
        )

        guard case .synced(_, let first) = try await pass().run() else { return XCTFail("the first pass syncs") }
        guard case .synced(_, let second) = try await pass().run() else { return XCTFail("the second pass syncs") }

        XCTAssertTrue(first.broughtDown.contains(plate), "taken once, as here")
        XCTAssertFalse(second.broughtDown.contains(plate), "and not fetched again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: commentaryFolder(study).appendingPathComponent("plate.jpg").path))
    }

    /// A folder where a picture would go, made in Files, is never removed
    /// to make way for it, with what is in it: the picture isn't taken, and
    /// the pass says why.
    func testAPicturesPlaceHoldingAFolderKeepsTheFolder() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study)
        let folder = commentaryFolder(study).appendingPathComponent("plate.jpg", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("mine.txt")
        try Data("the reader's".utf8).write(to: kept)
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        try await publishElsewhere(plate, Data("the plate".utf8))

        do {
            _ = try await pass().run()
            XCTFail("the pass says it left one out")
        } catch LibrarySyncError.incomplete(let failures) {
            XCTAssertTrue(failures.contains { $0.contains("a folder on this device") }, "\(failures)")
        }
        XCTAssertEqual(try Data(contentsOf: kept), Data("the reader's".utf8), "the folder and what is in it stay")
        XCTAssertNil(try database.syncFileRecord(source: source, path: plate), "not taken")
    }

    /// A picture whose name differs only in case from one kept here is the
    /// same file to the phone's volume: it isn't taken, so neither replaces
    /// the other, pass after pass.
    func testACommentarysPictureDifferingOnlyInCaseDoesntReplaceOneHere() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study)
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        try await publishElsewhere(plate, Data("the plate".utf8))
        guard case .synced = try await pass().run() else { return XCTFail("the first pass syncs") }

        let upper = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "Plate.jpg")
        try await publishElsewhere(upper, Data("another plate".utf8))
        // Refused, and said so, rather than left to the volume: the copy
        // here and the one arriving are one file to it.
        do {
            _ = try await pass().run()
            XCTFail("the pass says it left one out")
        } catch LibrarySyncError.incomplete(let failures) {
            XCTAssertTrue(failures.contains { $0.contains("differs only in case from plate.jpg") }, "\(failures)")
        }
        _ = try? await pass().run()

        let folder = commentaryFolder(study)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["plate.jpg"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("plate.jpg")), Data("the plate".utf8))
        XCTAssertNil(try database.syncFileRecord(source: source, path: upper), "not taken")
        let lower = await server.file(plate), other = await server.file(upper)
        XCTAssertEqual(lower?.data, Data("the plate".utf8), "both stay on the server")
        XCTAssertEqual(other?.data, Data("another plate".utf8))
    }

    /// The fetch a commentary's install makes in a pass tells its folder
    /// apart from the commentaries the library names too: one whose ID
    /// differs only in case, removed from this device or never here, shares
    /// its folder, so nothing is fetched.
    func testACommentaryInstalledByAPassFetchesNothingBesideACaseTwinTheLibraryNames() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try await publishElsewhere(
            try LampSyncFolderLayout.commentaryMediaPath(moduleID: study.uppercased(), filename: "map.jpg"),
            Data("a removed commentary's".utf8)
        )
        try await publishElsewhere("Commentaries/\(study).lamp", try commentaryFile(study, pictures: ["plate.jpg"]))
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        _ = await server.seed(plate, Data("the plate".utf8))

        _ = try await pass().run()

        XCTAssertEqual(try database.registry.getModule(id: study)?.type, .commentary, "installed")
        let fetches = await server.fetches.filter { $0 == plate }
        XCTAssertEqual(fetches, [], "no picture fetched into a folder it would share")
    }

    /// A commentary the pass installs fetches its pictures by name as it is
    /// installed, once, beside the commentary: the pass itself withholds
    /// them, its commentary not held here when it gathered.
    func testACommentaryInstalledByAPassFetchesItsPicturesOnce() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try await publishElsewhere("Commentaries/\(study).lamp", try commentaryFile(study, pictures: ["plate.jpg"]))
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        try await publishElsewhere(plate, Data("the plate".utf8))

        guard case .synced(_, let report) = try await pass().run() else { return XCTFail("the pass syncs") }

        XCTAssertEqual(try database.registry.getModule(id: study)?.type, .commentary, "installed")
        let found = ModuleMediaStorage.shared.commentaryMediaURL(filename: "plate.jpg", moduleId: study, among: [study])
        XCTAssertEqual(try found.map { try Data(contentsOf: $0) }, Data("the plate".utf8))
        let fetches = await server.fetches.filter { $0 == plate }
        XCTAssertEqual(fetches.count, 1, "fetched once, by the install")
        XCTAssertFalse(report.broughtDown.contains(plate))
    }

    /// A commentary whose ID is no plain name syncs no pictures: installed,
    /// it fetches none, and its install stands.
    func testACommentaryWhoseIDIsntPlainInstallsWithoutFetchingPictures() async throws {
        let etude = "Étude-\(UUID().uuidString.prefix(8))"
        defer { removeCommentary(etude) }
        let picture = "CommentaryMedia/\(etude)/plate.jpg"
        _ = await server.seed(picture, Data("the plate".utf8))

        try await ModuleSyncManager.shared.importRemoteModuleSnapshot(
            fileInfo: ModuleFileInfo(id: etude, type: .commentary, filePath: "\(etude).lamp", fileHash: nil, modificationDate: nil),
            type: .commentary,
            snapshot: LampSyncRemoteFile(data: try commentaryFile(etude, pictures: ["plate.jpg"]), revision: "1"),
            storage: storage
        )

        XCTAssertEqual(try database.registry.getModule(id: etude)?.type, .commentary, "installed")
        let fetches = await server.fetches
        XCTAssertEqual(fetches, [], "no picture asked for")
    }

    /// A commentary saved here whose volumes' `media_json` name `pictures`,
    /// one list per volume.
    private func saveCommentary(_ id: String, volumes: [[String]]) throws {
        try saveCommentary(id)
        try database.write { db in
            for (index, pictures) in volumes.enumerated() {
                try CommentaryBook(moduleId: id, bookNumber: 40 + index, title: "Volume \(index)").insert(db)
                let media = pictures.enumerated().map {
                    ["id": "v\(index)-\($0.offset)", "type": "image", "filename": $0.element, "mimeType": "image/jpeg"]
                }
                try db.execute(
                    sql: "UPDATE commentary_books SET media_json = ? WHERE module_id = ? AND book_number = ?",
                    arguments: [
                        String(decoding: try JSONSerialization.data(withJSONObject: media), as: UTF8.self), id, 40 + index,
                    ]
                )
            }
        }
    }

    /// Two volumes naming one file fetch it once, by name, from the server,
    /// whether or not the library names it yet; one the server hasn't got
    /// is not there yet, and the rest still arrive.
    func testACommentarysVolumesFetchAFileTheyShareOnce() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study, volumes: [["plate.jpg", "absent.jpg"], ["plate.jpg"]])
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        _ = await server.seed(plate, Data("the plate".utf8))

        try await ModuleSyncManager.shared.downloadCommentaryMedia(moduleId: study, from: storage)

        let fetches = await server.fetches.filter { $0 == plate }
        XCTAssertEqual(fetches.count, 1)
        let found = ModuleMediaStorage.shared.commentaryMediaURL(filename: "plate.jpg", moduleId: study, among: [study])
        XCTAssertEqual(try found.map { try Data(contentsOf: $0) }, Data("the plate".utf8))
        XCTAssertNil(ModuleMediaStorage.shared.commentaryMediaURL(filename: "absent.jpg", moduleId: study, among: [study]))
    }

    /// A server that fails to send a picture fails the download, after the
    /// rest are tried, and nothing is kept under the failed one's name.
    func testAFailedCommentaryPictureFailsTheDownloadAndKeepsNothing() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study, volumes: [["broken.jpg", "plate.jpg"]])
        let broken = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "broken.jpg")
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        let failing = FailingPictureStorage(failing: broken, files: [plate: Data("the plate".utf8)])

        do {
            try await ModuleSyncManager.shared.downloadCommentaryMedia(moduleId: study, from: failing)
            XCTFail("the server's failure is the download's")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }

        XCTAssertNil(ModuleMediaStorage.shared.commentaryMediaURL(filename: "broken.jpg", moduleId: study, among: [study]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: commentaryFolder(study).appendingPathComponent("broken.jpg").path))
        XCTAssertNotNil(ModuleMediaStorage.shared.commentaryMediaURL(filename: "plate.jpg", moduleId: study, among: [study]))
    }

    /// A folder where a picture goes, made in Files, is left as it is: that
    /// picture isn't fetched, the rest arrive, and the install's fetch
    /// stands, as for one the server hasn't got.
    func testACommentaryPicturesPlaceHoldingAFolderIsLeftAndTheRestArrive() async throws {
        let study = "\(moduleId!)-study"
        defer { removeCommentary(study) }
        try saveCommentary(study, volumes: [["chart.jpg", "plate.jpg"]])
        let chart = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "chart.jpg")
        let plate = try LampSyncFolderLayout.commentaryMediaPath(moduleID: study, filename: "plate.jpg")
        _ = await server.seed(chart, Data("the chart".utf8))
        _ = await server.seed(plate, Data("the plate".utf8))
        let folder = commentaryFolder(study).appendingPathComponent("chart.jpg", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("mine.txt")
        try Data("the reader's".utf8).write(to: kept)

        try await ModuleSyncManager.shared.downloadCommentaryMedia(moduleId: study, from: storage)

        XCTAssertEqual(try Data(contentsOf: kept), Data("the reader's".utf8), "the folder and what is in it stay")
        let fetches = await server.fetches
        XCTAssertFalse(fetches.contains(chart), "not fetched")
        let found = ModuleMediaStorage.shared.commentaryMediaURL(filename: "plate.jpg", moduleId: study, among: [study])
        XCTAssertEqual(try found.map { try Data(contentsOf: $0) }, Data("the plate".utf8))
    }

    /// One published elsewhere arrives where the book's reader looks.
    func testABooksPictureFromElsewhereArrivesWhereTheReaderLooks() async throws {
        let book = "\(moduleId!)-book"
        defer {
            try? ModuleMediaStorage.shared.deleteAllMedia(for: book)
            try? database.deleteModule(id: book)
        }
        try saveBook(book)
        let bytes = Data("the map".utf8)
        try await publishElsewhere("BookMedia/\(book)/figures/map.png", bytes)

        _ = try await pass().run()

        let map = MediaReference(type: .image, filename: "figures/map.png", mimeType: "image/png")
        let found = try XCTUnwrap(ModuleMediaStorage.shared.bookMediaURL(for: map, moduleId: book))
        XCTAssertEqual(try Data(contentsOf: found), bytes)
    }
}

extension LibrarySyncPassTests {
    /// A note's picture keeps its path within the folder when the folder is
    /// reached through a link, as Documents is on a device: /var is a link
    /// to /private/var, and the walk names each file under the latter. Here
    /// /tmp stands for /var: a link to /private/tmp.
    func testAPictureKeepsItsPathThroughALinkedFolder() throws {
        let documents = URL(fileURLWithPath: "/tmp/lamp-media-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: documents) }
        let picture = documents.appendingPathComponent("NoteMedia/notes-1/pic.jpg")
        try FileManager.default.createDirectory(at: picture.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a picture".utf8).write(to: picture)

        let found = LibrarySyncPass.mediaFiles(in: documents, directory: "NoteMedia")

        XCTAssertEqual(Array(found.keys), ["NoteMedia/notes-1/pic.jpg"])
    }
}

/// A server that fails to send one path, and holds `files`.
private struct FailingPictureStorage: ModuleStorage {
    let failing: String
    let files: [String: Data]

    func isAvailable() async -> Bool { true }
    func directoryURL(for type: ModuleType) -> URL? { nil }
    func getSyncStatus(type: ModuleType, fileName: String) async -> ModuleSyncStatus { .synced }
    func readFile(path: String) async throws -> Data {
        if path == failing { throw URLError(.badServerResponse) }
        guard let data = files[path] else { throw ModuleStorageError.fileNotFound(path) }
        return data
    }
}

/// A book's pictures, found by core's rules (`LampBookMediaFiles`) in the
/// book's own folder of the module media cache.
final class BookMediaTests: XCTestCase {
    func testReusedRowHidesPreviousPictureBeforeItsNewTaskStarts() {
        let id = [LampExactID("study"), LampExactID("map.png")]
        let image = UIImage()
        let state = ModuleMediaView.ImageState.loaded(id, image)

        XCTAssertTrue(state.image(for: id) === image)
        XCTAssertNil(state.image(for: [LampExactID("study"), LampExactID("chart.png")]))
        XCTAssertNil(state.image(for: [LampExactID("other"), LampExactID("map.png")]))
    }

    func testFailedReloadKeepsOnlyTheSamePicture() {
        let id = [LampExactID("study"), LampExactID("map.png")]
        let image = UIImage()
        var state = ModuleMediaView.ImageState.loaded(id, image)
        state.begin(for: id)
        state.finish(for: id, image: nil)
        XCTAssertTrue(state.image(for: id) === image)

        let replacement = UIImage()
        state.finish(for: id, image: replacement)
        XCTAssertTrue(state.image(for: id) === replacement)
        state.finish(for: [LampExactID("study"), LampExactID("chart.png")], image: nil)
        guard case .failed = state else { return XCTFail("A different picture inherited the old one") }
    }

    @MainActor
    func testPendingPlayShowsPauseAndCanBeCancelledBeforePlayback() {
        var loading = ModuleAudioPlayerView.LoadState()
        let preload = Task { @MainActor in }
        loading.start(play: false, task: preload)
        XCTAssertFalse(loading.showsPause(isPlaying: false))

        let play = Task { @MainActor in }
        loading.start(play: true, task: play)
        XCTAssertTrue(preload.isCancelled)
        XCTAssertTrue(loading.showsPause(isPlaying: false))
        loading.cancel()
        XCTAssertTrue(play.isCancelled)
        XCTAssertFalse(loading.showsPause(isPlaying: false))
        XCTAssertTrue(loading.showsPause(isPlaying: true))
    }

    func testRebuiltMediaLookupComparesByKindAndFolders() {
        func commentary(_ id: String) -> ModuleMediaLookup {
            let url = URL(fileURLWithPath: "/Commentaries/\(id)", isDirectory: true)
            return .commentary(.init(read: [url], install: url, kind: .commentary))
        }

        XCTAssertEqual(commentary("study"), commentary("study"))
        XCTAssertNotEqual(commentary("study"), commentary("other"))
        XCTAssertNotEqual(commentary("study"), .commentary(nil))
        XCTAssertNotEqual(ModuleMediaLookup.commentary(nil), .dictionary(nil))
    }

    func testReappearingPictureStaysVisibleUntilItsTaskIDChanges() {
        let id = [LampExactID("study"), LampExactID("map.png")]
        let image = UIImage()
        var state = ModuleMediaView.ImageState.loaded(id, image)
        state.begin(for: id)
        guard case .loaded(_, let visible) = state else { return XCTFail("The picture disappeared on return") }
        XCTAssertTrue(visible === image)

        state.begin(for: [LampExactID("other"), LampExactID("map.png")])
        guard case .loading = state else { return XCTFail("A different module kept the old picture") }
    }

    func testOnlyBookBlocksMatchCanonicallyEquivalentMediaIDs() {
        let picture = MediaReference(id: "K", type: .image, filename: "map.png", mimeType: "image/png")
        let audio = MediaReference(id: "café", type: .audio, filename: "voice.mp3", mimeType: "audio/mpeg")
        let media = [picture.id: picture, audio.id: audio]
        // The Kelvin sign is canonically equivalent to ASCII K.
        XCTAssertEqual(ModuleMediaLookup.book.reference(for: "\u{212A}", in: media), picture)
        XCTAssertEqual(ModuleMediaLookup.book.reference(for: "cafe\u{301}", in: media), audio)
        for lookup in [ModuleMediaLookup.commentary(nil), .dictionary(nil)] {
            XCTAssertNil(lookup.reference(for: "\u{212A}", in: media))
            XCTAssertEqual(lookup.reference(for: "K", in: media), picture)
        }
    }

    /// Kept here under the name it is put by, one written escaped included;
    /// a web address is its own answer; nothing outside the book's folder is.
    func testABooksPictureIsFoundWhereItIsPut() throws {
        let book = "book-media-\(UUID().uuidString.lowercased())"
        let storage = ModuleMediaStorage.shared
        defer { try? storage.deleteAllMedia(for: book) }

        let escaped = MediaReference(type: .image, filename: "plates/Figure%201.png", mimeType: "image/png")
        let put = try XCTUnwrap(storage.bookMediaInstallURL(for: escaped, moduleId: book))
        XCTAssertEqual(put.lastPathComponent, "Figure 1.png")
        XCTAssertNil(storage.bookMediaURL(for: escaped, moduleId: book), "not here yet")
        try FileManager.default.createDirectory(at: put.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a plate".utf8).write(to: put)
        XCTAssertEqual(storage.bookMediaURL(for: escaped, moduleId: book), put)

        let web = MediaReference(type: .image, filename: "https://example.org/map.png", mimeType: "image/png")
        XCTAssertEqual(storage.bookMediaURL(for: web, moduleId: book), URL(string: "https://example.org/map.png"))

        let climbing = MediaReference(type: .image, filename: "../other/plate.png", mimeType: "image/png")
        XCTAssertNil(storage.bookMediaURL(for: climbing, moduleId: book))
        XCTAssertNil(storage.bookMediaInstallURL(for: climbing, moduleId: book))
    }

    /// An imported book's pictures are found beside it under the name
    /// decoded, or as its metadata writes it, and kept decoded; a name that
    /// decodes to one sync can't carry is left behind.
    func testAnImportFindsAPictureBesideTheBookUnderEitherName() throws {
        let book = "book-media-\(UUID().uuidString.lowercased())"
        let storage = ModuleMediaStorage.shared
        let beside = FileManager.default.temporaryDirectory.appendingPathComponent(book, isDirectory: true)
        defer {
            try? storage.deleteAllMedia(for: book)
            try? FileManager.default.removeItem(at: beside)
        }
        let files = ["plates/Figure 1.png": "decoded", "plates/Figure%202.png": "as written", ".cover.png": "hidden"]
        for (path, text) in files {
            let url = beside.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let refs = ["plates/Figure%201.png", "plates/Figure%202.png", "%2Ecover.png"].map {
            MediaReference(type: .image, filename: $0, mimeType: "image/png")
        }

        try storage.importMediaFromBundle(bundleMediaDir: beside, mediaRefs: refs, moduleId: book)

        let one = try XCTUnwrap(storage.bookMediaURL(for: refs[0], moduleId: book))
        XCTAssertEqual(try String(contentsOf: one, encoding: .utf8), "decoded")
        let two = try XCTUnwrap(storage.bookMediaURL(for: refs[1], moduleId: book))
        XCTAssertEqual(two.lastPathComponent, "Figure 2.png")
        XCTAssertEqual(try String(contentsOf: two, encoding: .utf8), "as written")
        XCTAssertNil(storage.bookMediaInstallURL(for: refs[2], moduleId: book))
        XCTAssertNil(storage.bookMediaURL(for: refs[2], moduleId: book))
    }

    /// A picture beside the book that is a link isn't brought in: copied, it
    /// would be the link, which core neither shows nor publishes.
    func testAnImportLeavesALinkedPictureBehind() throws {
        let book = "book-media-\(UUID().uuidString.lowercased())"
        let storage = ModuleMediaStorage.shared
        let beside = FileManager.default.temporaryDirectory.appendingPathComponent(book, isDirectory: true)
        defer {
            try? storage.deleteAllMedia(for: book)
            try? FileManager.default.removeItem(at: beside)
        }
        try FileManager.default.createDirectory(at: beside, withIntermediateDirectories: true)
        let real = beside.appendingPathComponent("real.png")
        try Data("a picture".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(
            at: beside.appendingPathComponent("linked.png"), withDestinationURL: real
        )
        let refs = ["real.png", "linked.png"].map { MediaReference(type: .image, filename: $0, mimeType: "image/png") }

        try storage.importMediaFromBundle(bundleMediaDir: beside, mediaRefs: refs, moduleId: book)

        XCTAssertNotNil(storage.bookMediaURL(for: refs[0], moduleId: book))
        XCTAssertNil(storage.bookMediaURL(for: refs[1], moduleId: book))
        let kept = storage.mediaDirectory(for: book).appendingPathComponent("linked.png")
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: kept.path), "no link kept")
    }
}

/// A commentary's pictures, found by core's rules in its own folder of
/// `CommentaryMediaCache`, beside the module media cache.
final class CommentaryMediaTests: XCTestCase {
    private let storage = ModuleMediaStorage.shared

    /// Found under `CommentaryMediaCache/<id>/`, and not in the module
    /// cache's folder of that ID, which a book of that ID shares; a name in
    /// a folder, or a web address, is no commentary's picture.
    func testACommentarysPictureIsFoundInItsOwnCache() throws {
        let id = "commentary-media-\(UUID().uuidString.lowercased())"
        let folders = storage.commentaryFolders(for: id, among: [id])
        defer {
            try? FileManager.default.removeItem(at: folders.install)
            try? storage.deleteAllMedia(for: id)
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        XCTAssertEqual(
            folders.install.standardizedFileURL.path,
            documents.appendingPathComponent("CommentaryMediaCache/\(id)").standardizedFileURL.path
        )

        XCTAssertNil(storage.commentaryMediaURL(filename: "plate.jpg", moduleId: id, among: [id]), "not here yet")
        let plate = folders.install.appendingPathComponent("plate.jpg")
        try FileManager.default.createDirectory(at: folders.install, withIntermediateDirectories: true)
        try Data("a plate".utf8).write(to: plate)
        XCTAssertEqual(storage.commentaryMediaURL(filename: "plate.jpg", moduleId: id, among: [id])?.standardizedFileURL, plate.standardizedFileURL)

        let book = storage.mediaDirectory(for: id).appendingPathComponent("left.jpg")
        try FileManager.default.createDirectory(at: book.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a book's".utf8).write(to: book)
        XCTAssertNil(storage.commentaryMediaURL(filename: "left.jpg", moduleId: id, among: [id]), "a book's folder isn't read")

        let nested = folders.install.appendingPathComponent("figures/map.jpg")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a map".utf8).write(to: nested)
        XCTAssertNil(storage.commentaryMediaURL(filename: "figures/map.jpg", moduleId: id, among: [id]), "nested")
        XCTAssertNil(storage.commentaryMediaURL(filename: "https://example.org/plate.jpg", moduleId: id, among: [id]), "web")
    }

    /// Built against the commentaries it must be told apart from: two whose
    /// IDs differ only in case share a folder on the phone's volume, so
    /// neither has one.
    func testACommentarySharingItsFolderWithAnotherHasNone() throws {
        let id = "commentary-media-\(UUID().uuidString.lowercased())"
        let folder = storage.commentaryFolders(for: id, among: [id]).install
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a plate".utf8).write(to: folder.appendingPathComponent("plate.jpg"))

        XCTAssertNotNil(storage.commentaryMediaURL(filename: "plate.jpg", moduleId: id, among: [id]))
        XCTAssertTrue(storage.commentaryFolders(for: id, among: [id, id.uppercased()]).read.isEmpty)
        XCTAssertNil(storage.commentaryMediaURL(filename: "plate.jpg", moduleId: id, among: [id, id.uppercased()]))
    }

    /// A book's folders are core's too: an ID that is no folder's name has
    /// none, so nothing is put under it.
    func testABookWhoseIDIsNoFolderNameHasNoFolder() {
        let ref = MediaReference(type: .image, filename: "map.png", mimeType: "image/png")
        XCTAssertNil(storage.bookMediaInstallURL(for: ref, moduleId: "nested/\(UUID().uuidString)"))
        XCTAssertTrue(storage.bookFolders(for: "a/b").read.isEmpty)
    }
}

final class NoteMediaTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private var moduleId: String!

    private let picture = DevotionalMediaReference(id: "pic", type: .image, filename: "pic.jpg", mimeType: "image/jpeg")

    override func setUp() async throws {
        moduleId = "note-media-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleId, type: .notes, name: "My Notes", filePath: "\(moduleId!).lamp", isEditable: true
        ))
    }

    override func tearDown() async throws {
        try? DevotionalMediaStorage.notes.deleteAllMedia(moduleId: moduleId)
        try? database.deleteAllEntriesForModule(moduleId: moduleId)
        try? database.deleteModule(id: moduleId)
        try? database.write { db in try db.execute(sql: "DELETE FROM personal_sync_ledger") }
    }

    /// Text saved without a word about pictures, as an import of Markdown
    /// saves it, keeps the note's pictures — under its own id or, from the
    /// Mac, another one for the same verse.
    func testANoteSavedWithoutMediaKeepsItsPictures() throws {
        let media = try NoteMedia.appending(picture, to: nil)
        try database.saveImportedNoteEntry(NoteEntry(
            id: "personal-notes:43001001", moduleId: moduleId, verseId: 43_001_001,
            content: "From the Mac", mediaJson: media
        ))

        try database.saveImportedNoteEntry(NoteEntry(
            id: "personal-notes:43001001", moduleId: moduleId, verseId: 43_001_001, content: "Edited"
        ))
        try database.saveImportedNoteEntry(NoteEntry(
            id: "\(moduleId!):43001001", moduleId: moduleId, verseId: 43_001_001, content: "Imported"
        ))

        XCTAssertEqual(try database.getNoteEntry(id: "personal-notes:43001001")?.media.map(\.id), ["pic"])
        XCTAssertEqual(try database.getNoteEntry(id: "\(moduleId!):43001001")?.media.map(\.id), ["pic"])
    }

    func testANoteWhosePicturesWereRemovedSaysSo() throws {
        try database.saveImportedNoteEntry(NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, content: "Note",
            mediaJson: try NoteMedia.appending(picture, to: nil)
        ))
        try database.saveImportedNoteEntry(NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, content: "Note", mediaJson: "[]"
        ))
        XCTAssertEqual(try database.getNoteEntry(id: "a")?.media.count, 0)
    }

    /// A kind of media a newer Lamp knows costs its own entry, not the note's.
    func testAPictureThisVersionCantReadCostsOnlyItself() throws {
        let json = """
            [{"id":"film","type":"video","filename":"film.mov","mimeType":"video/quicktime"},
             {"id":"pic","type":"image","filename":"pic.jpg","mimeType":"image/jpeg","focus":"left"}]
            """
        let note = NoteEntry(moduleId: moduleId, verseId: 43_001_001, content: "Note", mediaJson: json)
        XCTAssertEqual(note.media.map(\.id), ["pic"])

        let added = try NoteMedia.appending(
            DevotionalMediaReference(id: "new", type: .image, filename: "new.jpg", mimeType: "image/jpeg"),
            to: json
        )
        XCTAssertTrue(added.contains("\"video\"") && added.contains("\"focus\""), "what isn't understood is kept")
        XCTAssertEqual(NoteEntry(moduleId: moduleId, verseId: 1, content: "", mediaJson: added).media.map(\.id), ["pic", "new"])
    }

    /// Media of a kind this version has no name for is still carried: the
    /// files are asked for by name, not by reading each entry.
    func testAPictureOfAKindThisVersionCantNameStillHasItsFileCarried() throws {
        let json = """
            [{"id":"film","type":"video","filename":"film.mov","mimeType":"video/quicktime"},
             {"id":"pic","type":"image","filename":"pic.jpg","mimeType":"image/jpeg"}]
            """
        try database.saveImportedNoteEntry(NoteEntry(
            id: "a", moduleId: moduleId, verseId: 43_001_001, content: "Note", mediaJson: json
        ))
        XCTAssertEqual(
            try ModuleSyncManager.shared.noteMediaItems(moduleId: moduleId).map(\.remotePath).sorted(),
            ["NoteMedia/\(moduleId!)/film.mov", "NoteMedia/\(moduleId!)/pic.jpg"]
        )

        let writings = "\(moduleId!)-writings"
        try database.saveModule(Module(
            id: writings, type: .devotional, name: "Writings", filePath: "\(writings).lamp", isEditable: true
        ))
        defer {
            try? database.deleteAllEntriesForModule(moduleId: writings)
            try? database.deleteModule(id: writings)
        }
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO devotional_entries (id, module_id, title, content_json, created, media_json)
                VALUES ('w', ?, 'Writing', '[]', 0, ?)
                """, arguments: [writings, json])
        }
        XCTAssertEqual(
            try ModuleSyncManager.shared.devotionalMediaItems(moduleId: writings, forExport: true).map(\.remotePath).sorted(),
            ["WritingMedia/\(writings)/w/film.mov", "WritingMedia/\(writings)/w/pic.jpg"]
        )
    }

    /// Keep Both keeps both notes' text, so it keeps both sets of pictures.
    func testKeepingBothNotesKeepsBothSetsOfPictures() throws {
        let other = DevotionalMediaReference(id: "other", type: .image, filename: "other.jpg", mimeType: "image/jpeg")
        let local = try NoteMedia.appending(picture, to: nil)
        let cloud = try NoteMedia.appending(other, to: NoteMedia.appending(picture, to: nil))

        let combined = ModuleSyncManager.combinedMedia(local, cloud)

        XCTAssertEqual(NoteEntry(moduleId: moduleId, verseId: 1, content: "", mediaJson: combined).media.map(\.id), ["pic", "other"])
        XCTAssertEqual(ModuleSyncManager.combinedMedia(nil, local), local)
        XCTAssertNil(ModuleSyncManager.combinedMedia(nil, nil))
    }

    /// Attaching or removing a picture is an edit to the note.
    func testNotesThatDifferOnlyInTheirPicturesDiffer() throws {
        let plain = NoteEntry(id: "a", moduleId: moduleId, verseId: 1, content: "Note", lastModified: 1)
        var pictured = plain
        pictured.mediaJson = try NoteMedia.appending(picture, to: nil)
        XCTAssertFalse(ModuleSyncManager.sameNoteContent(plain, pictured))
    }

    /// Moved to another verse, a note's pictures go to that verse's folder,
    /// where they sync from.
    func testANoteMovedToAnotherVerseTakesItsPictures() throws {
        // The reader's own collection, whose pictures are kept by verse, at
        // verses no other test writes.
        let notes = LampSyncLocalDeletion.notesCollectionID
        let (from, to) = (66_022_019, 66_022_021)
        defer {
            for verse in [from, to] { try? FileManager.default.removeItem(at: NoteMedia.folder(moduleId: notes, verseId: verse)) }
        }
        try FileManager.default.createDirectory(at: NoteMedia.folder(moduleId: notes, verseId: from), withIntermediateDirectories: true)
        try Data("a picture".utf8).write(to: NoteMedia.expectedURL(for: picture, moduleId: notes, verseId: from))

        try NoteMedia.move(moduleId: notes, from: from, to: to)

        XCTAssertNil(NoteMedia.url(for: picture, moduleId: notes, verseId: from))
        XCTAssertNotNil(NoteMedia.url(for: picture, moduleId: notes, verseId: to))
    }

    /// The reader's own notes keep a picture by its note's verse; a notes
    /// module keeps one for the module, which its notes point at. As core
    /// keys them, so the paths are the Mac's.
    func testAPictureIsKeptByVerseOnlyInTheReadersOwnNotes() throws {
        let notes = LampSyncLocalDeletion.notesCollectionID
        XCTAssertEqual(
            try NoteMedia.remotePath(for: picture, moduleId: notes, verseId: 43_011_035),
            "NoteMedia/notes/43011035/pic.jpg"
        )
        XCTAssertEqual(
            try NoteMedia.remotePath(for: picture, moduleId: "lazarus-notes", verseId: 43_011_035),
            "NoteMedia/lazarus-notes/pic.jpg"
        )
        XCTAssertEqual(
            NoteMedia.expectedURL(for: picture, moduleId: "lazarus-notes", verseId: 43_011_035),
            NoteMedia.expectedURL(for: picture, moduleId: "lazarus-notes", verseId: 43_011_044),
            "a module's picture is the same file for every note"
        )
    }
}

/// What this device writes the reader's own notes, writings and highlights
/// as, held to core's declarations of the same files, which the Mac's
/// writers are held to as well. A column one side writes and the other
/// never declared is how a note's pictures went missing on one device.
final class PersonalExportShapeTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private var moduleId: String!

    override func setUp() async throws {
        moduleId = "export-shape-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        try? database.deleteAllEntriesForModule(moduleId: moduleId)
        try? database.deleteModule(id: moduleId)
    }

    func testTheNotesFileIsTheDeclaredShape() throws {
        let module = Module(id: moduleId, type: .notes, name: "My Notes", filePath: "\(moduleId!).lamp", isEditable: true)
        try database.saveModule(module)
        try assertExport(
            ModuleSyncManager.shared.exportNoteModuleToSQLite(module),
            matches: LampPersonalExportSchema.exportedTables(for: .notes)
        )
    }

    func testTheWritingsFileIsTheDeclaredShape() throws {
        let module = Module(id: moduleId, type: .devotional, name: "Writings", filePath: "\(moduleId!).lamp", isEditable: true)
        try database.saveModule(module)
        try assertExport(
            ModuleSyncManager.shared.exportDevotionalModuleToSQLite(module),
            matches: LampPersonalExportSchema.exportedTables(for: .writing)
        )
    }

    /// A highlight set syncs as one compiled module, the shape the Mac's
    /// compiler writes it in, not as the whole collection a backup holds.
    func testAHighlightSetsFileIsTheCompiledShape() throws {
        let module = Module(id: moduleId, type: .highlights, name: "Highlights", filePath: "\(moduleId!).lamp", isEditable: true)
        try database.saveModule(module)
        try database.write { db in
            try HighlightSet(id: self.moduleId, moduleId: self.moduleId, name: "Highlights", translationId: "KJV").insert(db)
        }
        try assertExport(
            ModuleSyncManager.shared.exportHighlightModuleToSQLite(module),
            matches: LampModuleCompiledSchema.tables(for: .highlights)
        )
    }

    private func assertExport(
        _ compressed: Data, matches declared: [LampModuleTableShape],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try XCTUnwrap((compressed as NSData).decompressed(using: .zlib) as Data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        XCTAssertFalse(declared.isEmpty, "nothing declared", file: file, line: line)
        try DatabaseQueue(path: url.path).read { db in
            for shape in declared {
                let columns = try db.columns(in: shape.table).map(\.name)
                XCTAssertEqual(columns, shape.columns, shape.table, file: file, line: line)
            }
        }
    }
}

/// The notes panel's save of a chapter, which writes only what the person
/// changed since the panel loaded it. It once deleted every note in the
/// chapter and wrote each back under an id of its own, which recorded a
/// deletion of each, the Mac's own notes among them, and dated every note as
/// just edited; and comparing with the chapter as it now stands, rather than
/// as loaded, took what a sync had brought meanwhile for something removed.
final class ChapterNotesSaveTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private var moduleId: String!

    override func setUp() async throws {
        moduleId = "chapter-save-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleId, type: .notes, name: "My Notes", filePath: "\(moduleId!).lamp", isEditable: true
        ))
    }

    override func tearDown() async throws {
        try? database.deleteAllEntriesForModule(moduleId: moduleId)
        try? database.deleteModule(id: moduleId)
        try? database.write { db in try db.execute(sql: "DELETE FROM personal_sync_ledger") }
    }

    /// As a sync takes a note in: no presence or deletion of its own.
    private func takeIn(_ note: NoteEntry) throws {
        try database.write { db in try note.insert(db) }
    }

    /// As the panel hands a chapter over: every note given its verses as its
    /// title, an id of the panel's own, and the time of the save.
    private func panelNote(
        _ verse: Int, _ content: String, at time: Int = 2_000, footnotes: [UserNotesFootnote]? = nil
    ) -> NoteEntry {
        NoteEntry(
            id: "\(moduleId!):\(43_003_000 + verse)", moduleId: moduleId, verseId: 43_003_000 + verse,
            title: "v.\(verse)", content: content, lastModified: time, footnotes: footnotes
        )
    }

    private func save(_ notes: [NoteEntry], base: [NoteEntry]) throws {
        try database.saveChapterNotes(notes, base: base, moduleId: moduleId, book: 43, chapter: 3)
    }

    private func stored() throws -> [NoteEntry] {
        try database.getNotesForChapter(moduleId: moduleId, book: 43, chapter: 3)
    }

    func testANoteFromTheMacEditedHereKeepsItsIdAndTitleAndIsNotDeleted() throws {
        try takeIn(NoteEntry(
            id: "personal-notes:43003016", moduleId: moduleId, verseId: 43_003_016,
            title: "Loved", content: "The whole world.", lastModified: 1_000
        ))

        try save([panelNote(16, "The whole world, and more.")], base: [panelNote(16, "The whole world.")])

        let notes = try stored()
        XCTAssertEqual(notes.map(\.id), ["personal-notes:43003016"])
        XCTAssertEqual(notes.first?.content, "The whole world, and more.")
        XCTAssertEqual(notes.first?.title, "Loved")
        let second = try XCTUnwrap(notes.first?.lastModified)
        XCTAssertGreaterThan(second, 1_000, "newly dated, after the copy it replaces")
        let ledger = try database.personalDeletionLedger()
        XCTAssertFalse(ledger.isDeleted(.note, "personal-notes:43003016", itemModified: second), "no deletion for the other devices to carry out")
    }

    /// A note the person didn't change keeps its time, so it can't beat
    /// another device's real edit of it.
    func testANoteLeftAsItWasKeepsItsTime() throws {
        try takeIn(NoteEntry(id: "a", moduleId: moduleId, verseId: 43_003_016, content: "Sixteen", lastModified: 1_000))
        try takeIn(NoteEntry(id: "b", moduleId: moduleId, verseId: 43_003_017, content: "Seventeen", lastModified: 1_000))

        try save(
            [panelNote(16, "Sixteen, edited"), panelNote(17, "Seventeen")],
            base: [panelNote(16, "Sixteen"), panelNote(17, "Seventeen")]
        )

        let times = try stored().map(\.lastModified)
        XCTAssertGreaterThan(times[0] ?? 0, 1_000, "the edit is newly dated")
        XCTAssertEqual(times[1], 1_000, "the note left as it was keeps its time")
    }

    /// A note taken out of the chapter is deleted, and only it is recorded so.
    func testOnlyANoteTakenOutIsRecordedAsDeleted() throws {
        try takeIn(NoteEntry(id: "a", moduleId: moduleId, verseId: 43_003_016, content: "Sixteen", lastModified: 1_000))
        try takeIn(NoteEntry(id: "b", moduleId: moduleId, verseId: 43_003_017, content: "Seventeen", lastModified: 1_000))

        try save([panelNote(16, "Sixteen"), panelNote(17, "")], base: [panelNote(16, "Sixteen"), panelNote(17, "Seventeen")])

        XCTAssertEqual(try stored().map(\.id), ["a"])
        let ledger = try database.personalDeletionLedger()
        XCTAssertTrue(ledger.isDeleted(.note, "b", itemModified: 1_000))
        XCTAssertFalse(ledger.isDeleted(.note, "a", itemModified: 1_000))
    }

    func testANewNoteIsAdded() throws {
        try save([panelNote(18, "Eighteen")], base: [])
        XCTAssertEqual(try stored().map(\.id), ["\(moduleId!):43003018"])
    }

    /// A note a sync brought while the panel was open is not the person's
    /// to have removed: an edit to another note leaves it, unrecorded.
    func testANoteThatArrivedSinceThePanelLoadedIsLeftAlone() throws {
        try takeIn(NoteEntry(id: "a", moduleId: moduleId, verseId: 43_003_016, content: "Sixteen", lastModified: 1_000))
        try takeIn(NoteEntry(id: "personal-notes:43003020", moduleId: moduleId, verseId: 43_003_020, content: "From the Mac", lastModified: 1_500))

        try save([panelNote(16, "Sixteen, edited")], base: [panelNote(16, "Sixteen")])

        XCTAssertEqual(try stored().map(\.id), ["a", "personal-notes:43003020"])
        XCTAssertFalse(try database.personalDeletionLedger().isDeleted(.note, "personal-notes:43003020", itemModified: 1_500))
    }

    /// A note another device changed while the panel was open keeps that
    /// change: the panel's copy of it, unchanged by the person, isn't written.
    func testAnEditFromElsewhereSinceThePanelLoadedStands() throws {
        try takeIn(NoteEntry(id: "b", moduleId: moduleId, verseId: 43_003_017, content: "Changed elsewhere", lastModified: 1_500))

        try save([panelNote(17, "Seventeen")], base: [panelNote(17, "Seventeen")])

        XCTAssertEqual(try stored().first?.content, "Changed elsewhere")
    }

    /// A note with only footnotes, as the Mac allows, is left alone when
    /// nobody touched it, and deleted when the person takes it out.
    func testANoteWithNoTextOfItsOwnIsKeptUntilTakenOut() throws {
        let footnotes = [UserNotesFootnote(id: "1", content: .text("Chrysostom."))]
        try takeIn(NoteEntry(id: "c", moduleId: moduleId, verseId: 43_003_018, content: "", lastModified: 1_000, footnotes: footnotes))
        let loaded = panelNote(18, "", footnotes: footnotes)

        try save([panelNote(16, "New"), loaded], base: [loaded])
        XCTAssertEqual(try stored().map(\.id), ["\(moduleId!):43003016", "c"])

        try save([], base: [loaded])
        XCTAssertEqual(try stored().map(\.id), ["\(moduleId!):43003016"])
    }

    /// v41: the notes v38 left under their old name, because the old save
    /// had recorded the Mac's name for them as deleted, take the Mac's name
    /// with their own save time, which is later than that deletion, so they
    /// stand and the Mac takes them back. A deletion made after the save
    /// still wins.
    func testTheRemainingNotesTakeTheMacsNameAndStand() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE note_entries (id TEXT PRIMARY KEY, module_id TEXT NOT NULL, verse_id INTEGER NOT NULL);
                CREATE TABLE personal_sync_ledger (
                    kind TEXT NOT NULL, item_key TEXT NOT NULL, present_since INTEGER, deleted_at INTEGER,
                    PRIMARY KEY (kind, item_key)
                );
                INSERT INTO note_entries VALUES
                    ('notes:43003016', 'notes', 43003016),
                    ('notes:43003017', 'notes', 43003017),
                    ('personal-notes:43003017', 'notes', 43003017);
                INSERT INTO personal_sync_ledger VALUES
                    ('note', 'personal-notes:43003016', NULL, 1700000000100),
                    ('note', 'notes:43003016', 1700000000105, NULL);
                """)
            try ModuleDatabase.nameRemainingCollectionNotesAsTheMacDoes(in: db)

            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM note_entries ORDER BY verse_id, id"), [
                "personal-notes:43003016", "notes:43003017", "personal-notes:43003017",
            ])
            var ledger = LampPersonalDeletionLedger()
            for row in try Row.fetchAll(db, sql: "SELECT * FROM personal_sync_ledger") {
                ledger.set(
                    LampPersonalDeletionLedger.Entry(presentSince: row["present_since"], deletedAt: row["deleted_at"]),
                    kind: .note, key: row["item_key"]
                )
            }
            XCTAssertFalse(ledger.isDeleted(.note, "personal-notes:43003016", itemModified: 1_700_000_000), "the note stands")
        }
    }

    /// v39: a note v38 renamed takes its recorded save time with it, so a
    /// deletion made earlier in the same second doesn't win over the save.
    func testARenamedNotesSaveTimeFollowsItsName() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE note_entries (id TEXT PRIMARY KEY, module_id TEXT NOT NULL, verse_id INTEGER NOT NULL);
                CREATE TABLE personal_sync_ledger (
                    kind TEXT NOT NULL, item_key TEXT NOT NULL, present_since INTEGER, deleted_at INTEGER,
                    PRIMARY KEY (kind, item_key)
                );
                INSERT INTO note_entries VALUES
                    ('personal-notes:43003016', 'notes', 43003016),
                    ('personal-notes:43003017', 'notes', 43003017),
                    ('mine:43003018', 'mine', 43003018);
                INSERT INTO personal_sync_ledger VALUES
                    ('note', 'notes:43003016', 1700000000900, NULL),
                    ('note', 'notes:43003017', 1700000000500, NULL),
                    ('note', 'personal-notes:43003017', 1700000001000, NULL),
                    ('note', 'mine:43003018', 1700000000700, NULL);
                """)
            try ModuleDatabase.carryPresenceToCollectionNames(in: db)
            let presence = try Row.fetchAll(db, sql: """
                SELECT item_key, present_since FROM personal_sync_ledger ORDER BY item_key
                """).map { "\($0["item_key"] as String)=\($0["present_since"] as Int64)" }
            XCTAssertEqual(presence, [
                "mine:43003018=1700000000700",
                "notes:43003016=1700000000900",
                "notes:43003017=1700000000500",
                "personal-notes:43003016=1700000000900",
                "personal-notes:43003017=1700000001000",
            ])
        }
    }
}

/// The reader's own notes as core writes them, and named as the Mac names
/// them, so the same notes are the same file, and the same note the same
/// item in the deletion ledger, on either device.
final class NotesCollectionFileTests: XCTestCase {
    /// Core's own fixture (`LampPersonalNotesFileTests`): a title,
    /// references, a footnote with a kind, a slash in the text, a picture.
    /// This device must give the bytes the Mac gives for it, which is what
    /// keeps either from taking the other's file as new.
    func testTheCollectionsFileIsTheMacsFileForTheSameNotes() throws {
        let moment = 1_700_000_000
        let notes = [
            NoteEntry(
                id: "personal-notes:43011035", moduleId: "notes", verseId: 43_011_035,
                content: "He wept at the ![](media/8A1F) tomb.", lastModified: moment,
                mediaJson: #"[{"id":"8A1F","type":"image","filename":"tomb.png","mimeType":"image/png"}]"#
            ),
            NoteEntry(
                id: "personal-notes:43003016", moduleId: "notes", verseId: 43_003_016,
                title: "Loved", content: "The whole world, and a / slash.",
                verseRefs: [43_003_017], lastModified: moment,
                footnotes: [UserNotesFootnote(id: "a", content: .text("Chrysostom."), type: "note")]
            ),
        ]

        let file = try ModuleSyncManager.notesArchive(notes, moduleID: "notes")

        XCTAssertEqual(
            LibrarySyncPass.digest(file), "b0d90830bec81bed381cc023b22b3d6e07471f892630ca7f9628e7a286f58358"
        )
    }

    /// A notes module of the reader's own making travels under its own id
    /// and name, every row with it, which another device takes as the
    /// module's name.
    func testAModuleOfTheReadersOwnTravelsUnderItsOwnName() throws {
        let database = ModuleDatabase.shared
        let module = Module(
            id: "grandads-notes-\(UUID().uuidString)", type: .notes, name: "Grandad's Notes",
            filePath: "grandads.lamp", isEditable: true
        )
        try database.saveModule(module)
        defer {
            try? database.deleteAllEntriesForModule(moduleId: module.id)
            try? database.deleteModule(id: module.id)
        }
        try database.write { db in
            try NoteEntry(id: "\(module.id):43003016", moduleId: module.id, verseId: 43_003_016, content: "Note").insert(db)
        }

        let compressed = try ModuleSyncManager.shared.exportNoteModuleToSQLite(module)

        let data = try XCTUnwrap((compressed as NSData).decompressed(using: .zlib) as Data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        try DatabaseQueue(path: url.path).read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM module_meta"), "Grandad's Notes")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT id FROM module_meta"), module.id)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT module_id FROM module_format"), module.id)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT DISTINCT module_id FROM note_entries"), [module.id])
        }
    }

    func testTheCollectionNamesANoteAsTheMacDoes() {
        XCTAssertEqual(NoteEntry.panelID(moduleId: "notes", verseId: 43_003_016), "personal-notes:43003016")
        XCTAssertEqual(NoteEntry.panelID(moduleId: "grandads-notes", verseId: 43_003_016), "grandads-notes:43003016")
    }

    /// A footnote goes out as it is stored: its kind, which this device
    /// doesn't use, and its annotations, which a plain-text copy would lose
    /// for good once another device saved it back.
    func testAFootnoteTravelsAsItIsStored() throws {
        let footnotes = #"[{"content":{"annotations":[{"end":7,"start":0,"type":"scripture"}],"text":"Psalm 2"},"id":"a","type":"note"}]"#
        var note = NoteEntry(moduleId: "notes", verseId: 43_003_016, content: "Note")
        note.footnotesJson = footnotes
        XCTAssertEqual(note.footnotes?.first?.type, "note")

        let compressed = try ModuleSyncManager.notesArchive([note], moduleID: "notes")

        let data = try XCTUnwrap((compressed as NSData).decompressed(using: .zlib) as Data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        XCTAssertEqual(
            try DatabaseQueue(path: url.path).read { try String.fetchOne($0, sql: "SELECT footnotes_json FROM note_entries") },
            footnotes
        )
    }

    /// A save stamped after the deletion it undoes, and a deletion after the
    /// save, whatever this device's clock says: written again here after a
    /// deletion from a device whose clock runs ahead, a note must stand.
    func testAChangeIsStampedPastTheOneItUndoes() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE library_claims (kind TEXT PRIMARY KEY, claimed_at INTEGER NOT NULL);
                CREATE TABLE personal_sync_ledger (
                    kind TEXT NOT NULL, item_key TEXT NOT NULL, present_since INTEGER, deleted_at INTEGER,
                    PRIMARY KEY (kind, item_key)
                );
                INSERT INTO personal_sync_ledger VALUES ('note', 'a', NULL, 5000), ('note', 'b', 5000, NULL);
                """)
            try ModuleDatabase.recordPersonalPresence(db, .note, "a", at: 4000)
            try ModuleDatabase.recordPersonalDeletion(db, .note, "b", at: 4000)
            let rows = try Row.fetchAll(db, sql: "SELECT item_key, present_since, deleted_at FROM personal_sync_ledger ORDER BY item_key")
                .map { "\($0["item_key"] as String) \($0["present_since"] as Int64? ?? -1) \($0["deleted_at"] as Int64? ?? -1)" }
            XCTAssertEqual(rows, ["a 5001 5000", "b 5000 5001"])
        }
    }

    /// An entry under a note's old name arriving from the server after the
    /// rename is taken under the new one, where it matches the note.
    func testAnOldNameArrivingIsTakenUnderTheNewOne() {
        XCTAssertEqual(ModuleDatabase.canonicalNoteKey("notes:43003016"), "personal-notes:43003016")
        XCTAssertEqual(ModuleDatabase.canonicalNoteKey("personal-notes:43003016"), "personal-notes:43003016")
        XCTAssertEqual(ModuleDatabase.canonicalNoteKey("grandads-notes:43003016"), "grandads-notes:43003016")
        XCTAssertEqual(ModuleDatabase.canonicalNoteKey("notes:introduction"), "notes:introduction")
    }

    /// v42: a verse with its note under both names keeps the later text under
    /// the Mac's name, the other going without a deletion; and every ledger
    /// entry under the old name moves, a deletion with no row left to carry
    /// it as well, joining what the new name has.
    func testTheNamesSettleWithTheLaterTextAndEveryLedgerEntry() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE note_entries (
                    id TEXT PRIMARY KEY, module_id TEXT NOT NULL, verse_id INTEGER NOT NULL, title TEXT, content TEXT,
                    verse_refs_json TEXT, last_modified INTEGER, footnotes_json TEXT, search_text TEXT, media_json TEXT
                );
                CREATE TABLE personal_sync_ledger (
                    kind TEXT NOT NULL, item_key TEXT NOT NULL, present_since INTEGER, deleted_at INTEGER,
                    PRIMARY KEY (kind, item_key)
                );
                INSERT INTO note_entries (id, module_id, verse_id, content, last_modified) VALUES
                    ('notes:43003016', 'notes', 43003016, 'Older name, newer text', 2000),
                    ('personal-notes:43003016', 'notes', 43003016, 'Newer name, older text', 1000),
                    ('notes:43003017', 'notes', 43003017, 'Older name, older text', 1000),
                    ('personal-notes:43003017', 'notes', 43003017, 'Newer name, newer text', 2000),
                    ('notes:43003020', 'notes', 43003020, 'Saved second, same second', 3000),
                    ('personal-notes:43003020', 'notes', 43003020, 'Saved first, same second', 3000);
                INSERT INTO personal_sync_ledger VALUES
                    ('note', 'notes:43003018', 1700000000100, 1700000000900),
                    ('note', 'notes:43003016', 1700000002000, NULL),
                    ('note', 'personal-notes:43003016', 1700000001000, 1700000000500),
                    ('note', 'mine:43003019', 1, 2),
                    ('note', 'notes:43003020', 3000900, NULL),
                    ('note', 'personal-notes:43003020', 3000100, NULL);
                """)
            try ModuleDatabase.settleCollectionNoteNames(in: db)

            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT id, content FROM note_entries ORDER BY verse_id").map { "\($0["id"] as String) \($0["content"] as String)" }, [
                "personal-notes:43003016 Older name, newer text",
                "personal-notes:43003017 Newer name, newer text",
                "personal-notes:43003020 Saved second, same second",
            ], "the same second is settled by the exact times saved")
            let entries = try Row.fetchAll(db, sql: "SELECT item_key, present_since, deleted_at FROM personal_sync_ledger ORDER BY item_key")
                .map { "\($0["item_key"] as String) \($0["present_since"] as Int64? ?? -1) \($0["deleted_at"] as Int64? ?? -1)" }
            XCTAssertEqual(entries, [
                "mine:43003019 1 2",
                "personal-notes:43003016 1700000002000 1700000000500",
                "personal-notes:43003018 1700000000100 1700000000900",
                "personal-notes:43003020 3000900 -1",
            ])
        }
    }

    /// Existing notes are renamed once, but not onto a name the ledger
    /// already records as deleted, which would delete the note at the next
    /// sync, nor onto one another row has.
    func testTheRenameStaysClearOfDeletionsAndOtherNotes() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE note_entries (id TEXT PRIMARY KEY, module_id TEXT NOT NULL, verse_id INTEGER NOT NULL);
                CREATE TABLE personal_sync_ledger (
                    kind TEXT NOT NULL, item_key TEXT NOT NULL, present_since INTEGER, deleted_at INTEGER,
                    PRIMARY KEY (kind, item_key)
                );
                INSERT INTO note_entries VALUES
                    ('notes:43003016', 'notes', 43003016),
                    ('notes:43003017', 'notes', 43003017),
                    ('notes:43003018', 'notes', 43003018),
                    ('personal-notes:43003018', 'notes', 43003018),
                    ('mine:43003019', 'mine', 43003019);
                INSERT INTO personal_sync_ledger VALUES ('note', 'personal-notes:43003017', NULL, 1700000000000);
                """)
            try ModuleDatabase.nameCollectionNotesAsTheMacDoes(in: db)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM note_entries ORDER BY verse_id, id"), [
                "personal-notes:43003016",
                "notes:43003017",
                "notes:43003018", "personal-notes:43003018",
                "mine:43003019",
            ])
        }
    }
}

/// The reader's writings as core writes them: each as the row it's stored
/// as, so what the Mac's model of a writing can't hold still travels
/// between the reader's own iPhone and iPad.
final class WritingsFileTests: XCTestCase {
    func testAWritingTravelsAsItIsStored() throws {
        let database = ModuleDatabase.shared
        let module = Module(
            id: "writings-file-\(UUID().uuidString)", type: .devotional, name: "Psalms Study",
            description: "Weekly", filePath: "psalms.lamp", isEditable: true
        )
        try database.saveModule(module)
        defer {
            try? database.deleteAllEntriesForModule(moduleId: module.id)
            try? database.deleteModule(id: module.id)
        }
        let summary = #"{"annotations":[{"type":"scripture","start":0,"end":7}],"text":"Psalm 1"}"#
        let footnotes = #"[{"content":{"annotations":[],"text":"See Psalm 2"},"id":"1"}]"#
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO devotional_entries (
                    id, module_id, title, series_id, series_name, series_order, summary_json, content_json,
                    footnotes_json, related_ids, created, last_modified, subscription_id, is_read_only, media_json
                ) VALUES ('w', ?, 'Blessed', 'series-1', 'Psalms', 1, ?, '# Blessed', ?, 'w2,w3', 1700000000,
                          1700000001, 'sub-9', 1, '[]')
                """, arguments: [module.id, summary, footnotes])
        }

        let compressed = try ModuleSyncManager.shared.exportDevotionalModuleToSQLite(module)

        let data = try XCTUnwrap((compressed as NSData).decompressed(using: .zlib) as Data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        try DatabaseQueue(path: url.path).read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM devotional_entries"))
            XCTAssertEqual(row["summary_json"], summary)
            XCTAssertEqual(row["footnotes_json"], footnotes)
            XCTAssertEqual(row["related_ids"], "w2,w3")
            XCTAssertEqual(row["series_id"], "series-1")
            XCTAssertEqual(row["subscription_id"], "sub-9")
            XCTAssertEqual(row["is_read_only"], 1)
            XCTAssertEqual(row["module_id"], module.id)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM module_meta"), "Psalms Study")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT description FROM module_meta"), "Weekly")
        }
    }
}

/// The order writings go in, which is the Mac's, as SQLite sorts them.
final class WritingsOrderTests: XCTestCase {
    func testWritingsGoInTheMacsOrder() throws {
        func writing(_ id: String, series: String?, order: Int?, title: String) throws -> DevotionalEntry {
            var row: [String: Any] = ["id": id, "module_id": "m", "title": title, "content_json": "", "created": 0]
            if let series { row["series_name"] = series }
            if let order { row["series_order"] = order }
            return try JSONDecoder().decode(DevotionalEntry.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let file = try ModuleSyncManager.writingsArchive([
            try writing("e", series: "Psalms", order: 2, title: "B"),
            try writing("d", series: "Psalms", order: -1, title: "A"),
            try writing("c", series: "Psalms", order: -2, title: "A"),
            try writing("b", series: nil, order: nil, title: "Éden"),
            try writing("a", series: nil, order: nil, title: "Zion"),
        ], moduleID: "m", name: "M")
        let data = try XCTUnwrap((file as NSData).decompressed(using: .zlib) as Data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let ids = try DatabaseQueue(path: url.path).read { try String.fetchAll($0, sql: "SELECT id FROM devotional_entries ORDER BY rowid") }
        // No series first, then by order as a number, -2 before -1; titles by
        // their bytes, so Z (5A) before É (C3 89).
        XCTAssertEqual(ids, ["a", "b", "c", "d", "e"])
    }

    /// Two titles Swift takes for one text but whose bytes differ are put in
    /// byte order, as SQLite puts them, not taken as a tie.
    func testTitlesThatLookTheSameGoInByteOrder() throws {
        let decomposed = "Cafe\u{301}", precomposed = "Caf\u{E9}"
        XCTAssertEqual(decomposed, precomposed, "one text to Swift")
        XCTAssertEqual(ModuleSyncManager.byteOrder(decomposed, precomposed), true, "e (65) before \u{E9} (C3 A9)")
        XCTAssertEqual(ModuleSyncManager.byteOrder(precomposed, decomposed), false)
        XCTAssertNil(ModuleSyncManager.byteOrder(precomposed, precomposed))
    }
}

/// A highlight set's file, built from core's document as the Mac builds it,
/// and the set's id, the same on both apps.
final class HighlightSetFileTests: XCTestCase {
    private let set = HighlightSet(
        id: "3F2A-set", moduleId: "esvs-highlights", name: "Mine",
        description: "A set", translationId: "ESV", created: 1_700_000_000, lastModified: 1_700_000_001
    )

    private func compiled(_ document: [String: Any], moduleID: String = "esvs-highlights") throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try LampModuleCompiler().compile(
            data: JSONSerialization.data(withJSONObject: document), sourceFilename: "\(moduleID).json",
            destinationURL: folder.appendingPathComponent("\(moduleID).lamp")
        )
        return try Data(contentsOf: result.outputURL)
    }

    /// The set's file is the one core's document gives for it: the set's own
    /// id beside the module's, themes in the Mac's order.
    func testASetsFileIsTheMacsFileForTheSameSet() throws {
        let highlights = [
            HighlightEntry(id: 3, setId: set.id, ref: 43_003_016, sc: 4, ec: 9, style: .highlight, color: nil),
            HighlightEntry(id: 1, setId: set.id, ref: 43_001_001, sc: 0, ec: 3, style: .highlight, color: HighlightColor(hex: "FFCC00")),
            HighlightEntry(id: 2, setId: set.id, ref: 43_003_016, sc: 0, ec: 3, style: .underlineSolid, color: HighlightColor(hex: "00AAFF")),
        ]
        let themes = [
            HighlightTheme(setId: set.id, color: "FFCC00", style: 0, name: "Promise"),
            HighlightTheme(setId: set.id, color: "00AAFF", style: 1, name: "Command", description: "What to do"),
        ]

        let file = try ModuleSyncManager.highlightsArchive(set, moduleID: "esvs-highlights", highlights: highlights, themes: themes)

        let expected = try compiled(LampPersonalHighlightsFile.document(for: .init(
            id: set.id, moduleID: "esvs-highlights", name: "Mine", translationID: "ESV",
            description: "A set", created: 1_700_000_000, lastModified: 1_700_000_001,
            highlights: [
                LampVerseHighlight(id: 1, setID: set.id, translationID: "ESV", reference: 43_001_001, startOffset: 0, endOffset: 3, color: "FFCC00"),
                LampVerseHighlight(id: 2, setID: set.id, translationID: "ESV", reference: 43_003_016, startOffset: 0, endOffset: 3, style: .underlineSolid, color: "00AAFF"),
                LampVerseHighlight(id: 3, setID: set.id, translationID: "ESV", reference: 43_003_016, startOffset: 4, endOffset: 9),
            ],
            themes: [
                LampHighlightTheme(setID: set.id, color: "00AAFF", style: .underlineSolid, name: "Command", description: "What to do"),
                LampHighlightTheme(setID: set.id, color: "FFCC00", style: .highlight, name: "Promise"),
            ]
        )))
        XCTAssertEqual(file, expected)
        XCTAssertEqual(try LampWebDAVPersonalArchiveAdapter.highlightSetID(in: file), "3F2A-set", "the set, apart from the module")
    }

    /// Taken back in, a set comes back under its own id with its highlights
    /// and its themes alike: a file whose set is named apart from its module
    /// gives the themes the set's id, or they would match no set. And a set
    /// named `personal-highlights-<translation>` in a module of its own is
    /// left as named, not taken for the Mac's default set.
    func testASetComesBackWithItsThemesUnderItsOwnName() async throws {
        let database = ModuleDatabase.shared
        for setID in ["3F2A-\(UUID().uuidString)", "personal-highlights-NASB"] {
            let moduleID = "theme-seam-\(UUID().uuidString.lowercased())"
            defer {
                try? database.deleteAllEntriesForModule(moduleId: moduleID)
                try? database.deleteModule(id: moduleID)
            }
            try database.saveModule(Module(id: moduleID, type: .highlights, name: "Mine", filePath: "\(moduleID).lamp", isEditable: true))
            try database.saveHighlightSet(HighlightSet(id: setID, moduleId: moduleID, name: "Mine", translationId: "NASB"))
            try database.saveHighlight(HighlightEntry(setId: setID, ref: 43_003_016, sc: 0, ec: 3, color: HighlightColor(hex: "FFCC00")))
            try database.saveHighlightTheme(HighlightTheme(setId: setID, color: "FFCC00", style: 0, name: "Promise"))
            let body = try ModuleSyncManager.shared.exportHighlightModuleToSQLite(XCTUnwrap(database.registry.getModule(id: moduleID)))
            try database.deleteAllEntriesForModule(moduleId: moduleID)
            try database.deleteModule(id: moduleID)

            try await ModuleSyncManager.shared.takeIn(.highlights, from: ModuleJSONStorage(
                moduleID: moduleID, moduleType: .highlights, hash: LampSyncContentRevision.digest(for: body),
                data: body, fileName: "\(moduleID).lamp"
            ))

            XCTAssertEqual(try database.getHighlightSets(forModule: moduleID).map(\.id), [setID])
            XCTAssertEqual(try database.getHighlightCount(setId: setID), 1)
            XCTAssertEqual(try database.getHighlightThemes(setId: setID).map(\.name), ["Promise"], "the themes too")
        }
    }

    func testASetWithNoHighlightsStillHasAFile() throws {
        XCTAssertNoThrow(try ModuleSyncManager.highlightsArchive(set, moduleID: "esvs-highlights", highlights: [], themes: []))
    }

    private func highlightTables(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE highlight_sets (
                id TEXT PRIMARY KEY, module_id TEXT NOT NULL, translation_id TEXT NOT NULL,
                name TEXT, description TEXT, last_modified INTEGER
            );
            CREATE TABLE highlights (
                id INTEGER PRIMARY KEY, set_id TEXT NOT NULL, ref INTEGER, sc INTEGER, ec INTEGER, style INTEGER, color TEXT
            );
            CREATE TABLE highlight_themes (
                id TEXT PRIMARY KEY, set_id TEXT NOT NULL, color TEXT, style INTEGER, name TEXT, description TEXT
            );
            CREATE TABLE personal_sync_ledger (
                kind TEXT NOT NULL, item_key TEXT NOT NULL, present_since INTEGER, deleted_at INTEGER,
                PRIMARY KEY (kind, item_key)
            );
            """)
    }

    private func ledger(_ db: Database) throws -> [String] {
        try Row.fetchAll(db, sql: "SELECT kind, item_key, present_since, deleted_at FROM personal_sync_ledger ORDER BY kind, item_key")
            .map { "\($0["kind"] as String) \($0["item_key"] as String) \($0["present_since"] as Int64? ?? -1) \($0["deleted_at"] as Int64? ?? -1)" }
    }

    /// The Mac's default set, held here under the module id it travels as,
    /// takes the Mac's name for it, and its highlights, themes and ledger
    /// entries go with it, joining any the new name already had. A set the
    /// reader named so in a module of its own is left as named.
    /// A deletion keyed by the other spelling of a renamed translation's
    /// flattened name finds the one set held for it.
    func testAFlattenedNameOfEitherSpellingFindsTheSet() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE highlight_sets (id TEXT PRIMARY KEY, module_id TEXT, translation_id TEXT)")
            try db.execute(sql: "INSERT INTO highlight_sets VALUES ('personal-highlights:ESVs', 'personal-highlights-ESVs', 'ESVs')")
            let names = try ModuleDatabase.flattenedHighlightSetNames(in: db)
            XCTAssertEqual(names["personal-highlights-ESVs"], "personal-highlights:ESVs")
            XCTAssertEqual(names["personal-highlights-ESV"], "personal-highlights:ESVs")
        }
    }

    func testTheMacsDefaultSetTakesTheMacsName() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try highlightTables(db)
            try db.execute(sql: """
                INSERT INTO highlight_sets (id, module_id, translation_id) VALUES
                    ('personal-highlights-NASB', 'personal-highlights-NASB', 'NASB'),
                    ('3F2A-set', 'mine', 'NASB'),
                    ('personal-highlights-KJV', 'my-kjv', 'KJV');
                INSERT INTO highlights VALUES
                    (1, 'personal-highlights-NASB', 43003016, 0, 3, 0, 'FFCC00'), (2, '3F2A-set', 43003016, 0, 3, 0, NULL);
                INSERT INTO highlight_themes (id, set_id, color, style) VALUES
                    ('personal-highlights-NASB_FFCC00_0', 'personal-highlights-NASB', 'FFCC00', 0);
                """)
            let old = LampPersonalDeletionLedger.highlightKey(setID: "personal-highlights-NASB", reference: 43_003_016, start: 0, end: 3, style: 0, color: "FFCC00")
            let new = LampPersonalDeletionLedger.highlightKey(setID: "personal-highlights:NASB", reference: 43_003_016, start: 0, end: 3, style: 0, color: "FFCC00")
            try db.execute(sql: """
                INSERT INTO personal_sync_ledger VALUES
                    ('highlight', ?, 100, 900), ('highlight', ?, 500, NULL), ('highlightSet', 'personal-highlights-NASB', 50, NULL)
                """, arguments: [old, new])

            XCTAssertEqual(try ModuleDatabase.nameHighlightSetsAsTheMacDoes(in: db), ["personal-highlights-NASB": "personal-highlights:NASB"])

            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM highlight_sets ORDER BY id"), [
                "3F2A-set", "personal-highlights-KJV", "personal-highlights:NASB",
            ])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT set_id FROM highlights ORDER BY id"), ["personal-highlights:NASB", "3F2A-set"])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM highlight_themes"), ["personal-highlights:NASB_FFCC00_0"])
            XCTAssertEqual(try ledger(db), [
                "highlight \(new) 500 900",
                "highlightSet personal-highlights:NASB 50 -1",
            ])
        }
    }

    /// A key under a flattened set name, still on the server from devices
    /// that didn't know the set's own, is read as the Mac's set where this
    /// device holds that set and nothing by the flattened name; where it
    /// holds both, or neither, the key is left as it came.
    func testAFlattenedSetNameIsReadWhereOnlyOneSetCanBeMeant() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try highlightTables(db)
            try db.execute(sql: """
                INSERT INTO highlight_sets (id, module_id, translation_id) VALUES
                    ('personal-highlights:NASB', 'personal-highlights-NASB', 'NASB'),
                    ('personal-highlights:KJV', 'personal-highlights-KJV', 'KJV'),
                    ('personal-highlights-KJV', 'my-kjv', 'KJV');
                """)
            let flat = { (set: String) in
                LampPersonalDeletionLedger.highlightKey(setID: set, reference: 43_003_016, start: 0, end: 3, style: 0, color: nil)
            }
            try db.execute(sql: """
                INSERT INTO personal_sync_ledger VALUES
                    ('highlight', ?, NULL, 900), ('highlight', ?, NULL, 900), ('highlight', ?, NULL, 900),
                    ('highlightSet', 'personal-highlights-NASB', 50, NULL)
                """, arguments: [flat("personal-highlights-NASB"), flat("personal-highlights-KJV"), flat("personal-highlights-NIV")])

            XCTAssertEqual(try ModuleDatabase.flattenedHighlightSetNames(in: db), ["personal-highlights-NASB": "personal-highlights:NASB"])
            for (flattened, name) in try ModuleDatabase.flattenedHighlightSetNames(in: db) {
                try ModuleDatabase.moveHighlightLedgerKeys(db, from: flattened, to: name)
            }

            XCTAssertEqual(try ledger(db), [
                "highlight \(flat("personal-highlights-KJV")) -1 900",
                "highlight \(flat("personal-highlights-NIV")) -1 900",
                "highlight \(flat("personal-highlights:NASB")) -1 900",
                "highlightSet personal-highlights:NASB 50 -1",
            ])
        }
    }

    /// Where the Mac's name is here already, in the same module, the two are
    /// one set: the old one's highlights and themes join it, those both have
    /// kept once, and the old set goes, with nothing recorded deleted.
    func testASetWhoseMacNameIsHereAlreadyJoinsIt() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try highlightTables(db)
            try db.execute(sql: """
                INSERT INTO highlight_sets VALUES
                    ('personal-highlights-NASB', 'personal-highlights-NASB', 'NASB', 'Renamed here', 'Newer', 2000),
                    ('personal-highlights:NASB', 'personal-highlights-NASB', 'NASB', 'Mine', NULL, 1000);
                INSERT INTO highlights VALUES
                    (1, 'personal-highlights-NASB', 43003016, 0, 3, 0, 'FFCC00'),
                    (2, 'personal-highlights-NASB', 43003017, 0, 5, 0, NULL),
                    (3, 'personal-highlights:NASB', 43003016, 0, 3, 0, 'FFCC00');
                INSERT INTO highlight_themes VALUES
                    ('personal-highlights-NASB_FFCC00_0', 'personal-highlights-NASB', 'FFCC00', 0, 'Promises kept', NULL),
                    ('personal-highlights-NASB_00AAFF_1', 'personal-highlights-NASB', '00AAFF', 1, 'Commands', NULL),
                    ('personal-highlights:NASB_FFCC00_0', 'personal-highlights:NASB', 'FFCC00', 0, 'Promise', NULL);
                INSERT INTO personal_sync_ledger VALUES ('highlightSet', 'personal-highlights-NASB', 50, NULL);
                """)

            XCTAssertEqual(try ModuleDatabase.nameHighlightSetsAsTheMacDoes(in: db), ["personal-highlights-NASB": "personal-highlights:NASB"])

            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM highlight_sets"), ["personal-highlights:NASB"])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM highlights WHERE set_id = 'personal-highlights:NASB' ORDER BY id"), [2, 3])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id || ' ' || name FROM highlight_themes ORDER BY id"), [
                "personal-highlights:NASB_00AAFF_1 Commands", "personal-highlights:NASB_FFCC00_0 Promises kept",
            ], "the old set was changed last, so its words for the theme both have stand")
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT name || ' ' || description || ' ' || last_modified FROM highlight_sets"),
                "Renamed here Newer 2000"
            )
            XCTAssertEqual(try ledger(db), ["highlightSet personal-highlights:NASB 50 -1"])
        }
    }
}

/// Bundle format 4 calls the writing collection `writing`, keeps it at
/// `Writing/writing.lamp` and its media under `WritingMedia/`. The phone's
/// own copy takes the same names on update.
final class WritingCollectionRenameTests: XCTestCase {
    private func database() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE modules (
                    id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL, description TEXT,
                    file_path TEXT NOT NULL, file_hash TEXT, last_synced INTEGER,
                    is_editable INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE devotional_entries (
                    id TEXT PRIMARY KEY,
                    module_id TEXT NOT NULL REFERENCES modules(id) ON DELETE CASCADE,
                    title TEXT NOT NULL
                );
                CREATE TABLE devotional_publications (id TEXT PRIMARY KEY, module_id TEXT NOT NULL);
                CREATE TABLE sync_pending_module_publications (module_id TEXT PRIMARY KEY, type TEXT NOT NULL);
                CREATE TABLE sync_file_records (
                    source TEXT NOT NULL, path TEXT NOT NULL, last_revision TEXT, uploaded_digest TEXT,
                    updated_at INTEGER NOT NULL, pending_revision TEXT, PRIMARY KEY (source, path)
                );
                CREATE TABLE sync_pending_manifest_changes (
                    source TEXT NOT NULL, path TEXT NOT NULL, change TEXT NOT NULL, revision TEXT,
                    replacing TEXT, at INTEGER NOT NULL, PRIMARY KEY (source, path)
                );
                """)
            try db.execute(sql: """
                INSERT INTO modules VALUES ('devotionals', 'devotional', 'My Devotionals', 'mine', 'devotionals.lamp', 'abc', 99, 1);
                INSERT INTO modules VALUES ('sermons', 'devotional', 'Sermons', NULL, 'sermons.lamp', 'def', 98, 0);
                INSERT INTO devotional_entries VALUES ('w1', 'devotionals', 'Morning'), ('w2', 'devotionals', 'Evening'),
                    ('s1', 'sermons', 'Advent');
                INSERT INTO devotional_publications VALUES ('p1', 'devotionals');
                INSERT INTO sync_pending_module_publications VALUES ('devotionals', 'devotional');
                """)
        }
        return queue
    }

    func testTheCollectionAndEverythingNamingItTakeItsNewName() throws {
        let queue = try database()
        try queue.write { try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: $0) }
        try queue.read { db in
            let collection = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM modules WHERE id = 'writing'"))
            XCTAssertEqual(collection["file_path"] as String?, "writing.lamp")
            XCTAssertEqual(collection["name"] as String?, "My Devotionals")
            XCTAssertEqual(collection["description"] as String?, "mine")
            XCTAssertEqual(collection["is_editable"] as Int?, 1)
            // Read from a file named for the old ID: compared again.
            XCTAssertNil(collection["file_hash"] as String?)
            XCTAssertNil(collection["last_synced"] as Int?)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM modules WHERE id = 'devotionals'"), 0)
            XCTAssertEqual(
                try String.fetchAll(db, sql: "SELECT module_id FROM devotional_entries ORDER BY id"),
                ["sermons", "writing", "writing"]
            )
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT module_id FROM devotional_publications"), "writing")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT module_id FROM sync_pending_module_publications"), "writing")
            // Another writing module is left as it was.
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT file_hash FROM modules WHERE id = 'sermons'"), "def")
        }
        // Run again, it finds nothing to do.
        try queue.write { try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: $0) }
        XCTAssertEqual(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM devotional_entries") }, 3)
    }

    /// A module of any kind already called `writing` holds the collection's
    /// new name, so the collection keeps its old one until that module goes,
    /// and then takes it.
    func testAModuleAlreadyCalledWritingMakesTheCollectionWait() throws {
        let queue = try database()
        try queue.write { db in
            try db.execute(sql: "INSERT INTO modules VALUES ('writing', 'book', 'Writing', NULL, 'writing.lamp', NULL, NULL, 0)")
            try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: db)
        }
        XCTAssertTrue(try queue.read { try ModuleDatabase.writingCollectionKeepsItsOldName(in: $0) })
        XCTAssertEqual(try queue.read {
            try String.fetchAll($0, sql: "SELECT module_id FROM devotional_entries WHERE id LIKE 'w%' ORDER BY id")
        }, ["devotionals", "devotionals"])

        try queue.write { db in
            try db.execute(sql: "DELETE FROM modules WHERE id = 'writing'")
            try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: db)
        }
        XCTAssertFalse(try queue.read { try ModuleDatabase.writingCollectionKeepsItsOldName(in: $0) })
        XCTAssertEqual(try queue.read {
            try String.fetchAll($0, sql: "SELECT module_id FROM devotional_entries WHERE id LIKE 'w%' ORDER BY id")
        }, ["writing", "writing"])
        XCTAssertTrue(try queue.read { try ModuleDatabase.syncsFormatFourWriting(in: $0) })
    }

    /// A phone that never made a writing of its own, with a book called
    /// `writing`, would take the server's collection into that book: it does
    /// not sync until the book goes.
    func testAModuleCalledWritingThatIsNotTheCollectionStopsSync() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE modules (id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL,
                    file_path TEXT NOT NULL, is_editable INTEGER NOT NULL DEFAULT 0);
                INSERT INTO modules VALUES ('writing', 'book', 'Writing', 'writing.lamp', 0);
                """)
        }
        XCTAssertFalse(try queue.read { try ModuleDatabase.syncsFormatFourWriting(in: $0) })
        try queue.write { try $0.execute(sql: "DELETE FROM modules") }
        XCTAssertTrue(try queue.read { try ModuleDatabase.syncsFormatFourWriting(in: $0) })

        // A quiz is kept apart from the modules, under an ID they share: the
        // collection's import would clear it as surely.
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE quiz_modules (id TEXT PRIMARY KEY, plan_id TEXT NOT NULL, name TEXT NOT NULL);
                INSERT INTO quiz_modules VALUES ('writing', 'plan', 'A Quiz');
                """)
        }
        XCTAssertFalse(try queue.read { try ModuleDatabase.syncsFormatFourWriting(in: $0) })
    }

    /// A module called `devotionals` that is not this device's writing, an
    /// installed dictionary say, is not renamed: its rows are not the
    /// writings', and the old row's removal would take them with it.
    func testAModuleCalledDevotionalsOfAnotherKindIsLeftAlone() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE modules (id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL,
                    file_path TEXT NOT NULL, is_editable INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE dictionary_entries (id TEXT PRIMARY KEY,
                    module_id TEXT NOT NULL REFERENCES modules(id) ON DELETE CASCADE);
                INSERT INTO modules VALUES ('devotionals', 'dictionary', 'A Dictionary', 'devotionals.lamp', 0);
                INSERT INTO dictionary_entries VALUES ('e1', 'devotionals');
                """)
            try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: db)
        }
        try queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM modules"), ["devotionals"])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dictionary_entries"), 1)
        }
    }

    func testAFreshDatabaseHasNothingToRename() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE modules (id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL, file_path TEXT NOT NULL)")
            try ModuleDatabase.nameWritingCollectionAsFormatFourDoes(in: db)
            try ModuleDatabase.carryPendingSyncToFormatFourPaths(in: db)
        }
    }

    func testPendingSyncAtFormatThreesPathsIsCarriedOrDropped() throws {
        let queue = try database()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO sync_file_records VALUES
                    ('icloud', 'Devotionals/devotionals.lamp', 'r1', 'd1', 1, NULL),
                    ('icloud', 'DevotionalMedia/devotionals/w1/a.jpg', 'r2', 'd2', 1, NULL),
                    ('icloud', 'Translations/kjv.lamp', 'r3', 'd3', 1, NULL);
                INSERT INTO sync_pending_manifest_changes VALUES
                    ('icloud', 'Devotionals/sermons.lamp', 'delete', 'r4', NULL, 5),
                    ('icloud', 'Devotionals/devotionals.lamp', 'write', 'r5', 'r1', 6),
                    ('icloud', 'Notes/notes.lamp', 'write', 'r6', NULL, 7);
                """)
            try ModuleDatabase.carryPendingSyncToFormatFourPaths(in: db)
        }
        try queue.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT path FROM sync_file_records"), ["Translations/kjv.lamp"])
            let changes = try SyncPendingManifestChange.fetchAll(db).sorted { $0.path < $1.path }
            XCTAssertEqual(changes.map(\.path), ["Notes/notes.lamp", "Writing/sermons.lamp"])
            // The deletion is carried, of whatever copy the move made.
            let deletion = try XCTUnwrap(changes.last)
            XCTAssertEqual(deletion.change, .delete)
            XCTAssertNil(deletion.revision)
            XCTAssertEqual(deletion.at, 5)
        }
    }

    func testWritingsMediaMovesToFormatFoursFolder() throws {
        let documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("writing-media-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: documents) }
        func put(_ path: String, _ text: String) throws {
            let url = documents.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try put("DevotionalMedia/devotionals/w1/a.jpg", "a")
        try put("DevotionalMedia/sermons/s1/b.jpg", "b")
        // Already moved by a launch cut short.
        try put("WritingMedia/writing/w1/c.jpg", "c")
        try put("DevotionalMedia/devotionals/w1/c.jpg", "c")
        // Saved again under the same name after the first copy was made.
        try put("WritingMedia/writing/w1/d.jpg", "d")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3_600)],
            ofItemAtPath: documents.appendingPathComponent("WritingMedia/writing/w1/d.jpg").path
        )
        try put("DevotionalMedia/devotionals/w1/d.jpg", "d, saved again")
        try put("NoteMedia/notes/43011035/n.png", "n")

        DevotionalMediaStorage.moveFormatThreeWritingMedia(renamingTheCollectionsFolder: true, documents: documents)

        func text(_ path: String) -> String? {
            (try? Data(contentsOf: documents.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertEqual(text("WritingMedia/writing/w1/a.jpg"), "a")
        XCTAssertEqual(text("WritingMedia/writing/w1/c.jpg"), "c")
        XCTAssertEqual(text("WritingMedia/writing/w1/d.jpg"), "d, saved again")
        XCTAssertEqual(text("WritingMedia/sermons/s1/b.jpg"), "b")
        XCTAssertEqual(text("NoteMedia/notes/43011035/n.png"), "n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: documents.appendingPathComponent("DevotionalMedia").path))
        // Again, nothing to do.
        DevotionalMediaStorage.moveFormatThreeWritingMedia(renamingTheCollectionsFolder: true, documents: documents)
        XCTAssertEqual(text("WritingMedia/writing/w1/a.jpg"), "a")
    }

    func testTheCollectionsMediaKeepsItsFolderWhileTheCollectionKeepsItsName() throws {
        let documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("writing-media-kept-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: documents) }
        let url = documents.appendingPathComponent("DevotionalMedia/devotionals/w1/a.jpg")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: url)

        DevotionalMediaStorage.moveFormatThreeWritingMedia(renamingTheCollectionsFolder: false, documents: documents)

        XCTAssertTrue(FileManager.default.fileExists(
            atPath: documents.appendingPathComponent("WritingMedia/devotionals/w1/a.jpg").path
        ))

        // Renamed on a later launch: its media follows.
        DevotionalMediaStorage.moveFormatThreeWritingMedia(renamingTheCollectionsFolder: true, documents: documents)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: documents.appendingPathComponent("WritingMedia/writing/w1/a.jpg").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: documents.appendingPathComponent("WritingMedia/devotionals").path
        ))
    }

    @MainActor
    func testTheServerFoldersAreFormatFours() {
        let storage = ICloudModuleStorage()
        XCTAssertEqual(storage.directoryName(for: .devotional), "Writing")
        XCTAssertEqual(storage.directoryName(for: .notes), "Notes")
        XCTAssertEqual(WritingCollection.id, "writing")
        XCTAssertEqual(LibrarySyncPass.modulePath(forMedia: "WritingMedia/writing/w1/a.jpg"), "Writing/writing.lamp")
    }
}

/// A reference starting with a digit after Hebrew keeps its order: core's
/// left-to-right mark goes in front of the "1Kgs", so the "1" isn't drawn on
/// the far side of the Hebrew.
final class CommentaryBidiNumberTests: XCTestCase {
    private let hebrew = "גֵּבִים"

    private func entry() -> AnnotatedText {
        let text = "singular \(hebrew) 1Kgs 6:9 and he covered"
        let hebrewStart = "singular ".unicodeScalars.count
        let hebrewEnd = hebrewStart + hebrew.unicodeScalars.count
        let refStart = hebrewEnd + 1
        return AnnotatedText(text: text, annotations: [
            CommentaryAnnotation(type: .hebrew, start: hebrewStart, end: hebrewEnd),
            CommentaryAnnotation(
                type: .scripture, start: refStart, end: refStart + "1Kgs 6:9".unicodeScalars.count,
                data: CommentaryAnnotationData(sv: 11006009)
            ),
        ])
    }

    private var held: String { "singular \(hebrew) \u{200E}1Kgs 6:9 and he covered" }

    func testTheReferenceAfterHebrewIsHeldLeftToRight() {
        XCTAssertEqual(CommentaryRenderer.renderUIKit(entry()).string, held)
    }

    func testTheIndexedRendererHoldsItToo() {
        XCTAssertEqual(CommentaryRenderer.renderUIKitWithItems(entry()).attributedString.string, held)
    }

    /// The mark comes last and takes the digit's attributes, so it sits
    /// inside the reference: its link colour covers the mark and "1Kgs 6:9".
    func testTheMarkSitsInsideTheReference() {
        let style = CommentaryRenderer.defaultStyle
        let rendered = CommentaryRenderer.renderUIKit(entry(), style: style)
        let string = rendered.string as NSString
        let refRange = string.range(of: "\u{200E}1Kgs 6:9")
        var effective = NSRange()
        let colour = rendered.attribute(.foregroundColor, at: refRange.location, effectiveRange: &effective)
        XCTAssertEqual(colour as? UIColor, UIColor(style.scriptureColor))
        XCTAssertEqual(effective, refRange)
    }

    func testACallerCanLeaveTheMarksForLast() {
        let plain = CommentaryRenderer.renderUIKit(entry(), holdsNumbersLeftToRight: false)
        XCTAssertEqual(plain.string, entry().text)
        let mutable = NSMutableAttributedString(attributedString: plain)
        CommentaryRenderer.holdNumbersLeftToRight(in: mutable)
        XCTAssertEqual(mutable.string, held)
    }
}

/// A module the last sync didn't find is looked up by its kind's folder and
/// ID, at the library being synced and no other, and the report is kept
/// across launches.
final class MissingModuleTests: XCTestCase {
    func testTheReportIsFoundByKindAndIDAtItsOwnLibraryOnly() throws {
        let storage = WebDAVModuleStorage(baseURL: URL(string: "https://nas.example/lamp/")!, username: "reader", password: nil)
        let report: [String: [String: MissingModule.Cause]] = [
            storage.syncSourceIdentifier: [
                "Translations/ESVs.lamp": .notOnServer,
                "Highlights/my-set.lamp": .folderNotListed,
            ],
            "webdav:https://other.example/|": ["Translations/NETs.lamp": .notOnServer],
        ]
        let index = MissingModule.index(report, storage: storage)
        XCTAssertEqual(index.count, 2)
        // A read-only module held under a file name that isn't its ID is
        // found by the ID the pass held it as.
        let renamed = MissingModule.index(
            report, moduleIDs: [storage.syncSourceIdentifier: ["Translations/ESVs.lamp": "ESV-2011"]], storage: storage
        )
        XCTAssertEqual(renamed[MissingModule.key(folder: "Translations", moduleID: "ESV-2011")]?.path, "Translations/ESVs.lamp")
        let esv = try XCTUnwrap(index[MissingModule.key(folder: ModuleType.translation.libraryFolder, moduleID: "ESVs")])
        XCTAssertEqual(esv, MissingModule(source: storage.syncSourceIdentifier, path: "Translations/ESVs.lamp", cause: .notOnServer, onICloud: false))
        XCTAssertEqual(esv.fileName, "ESVs.lamp")
        XCTAssertEqual(esv.folder, "Translations")
        XCTAssertEqual(index[MissingModule.key(folder: ModuleType.highlights.libraryFolder, moduleID: "my-set")]?.cause, .folderNotListed)
        XCTAssertNil(index[MissingModule.key(folder: ModuleType.translation.libraryFolder, moduleID: "NETs")], "another library's report")
        XCTAssertTrue(MissingModule.index(report, storage: nil).isEmpty, "no sync, no marks")
    }

    @MainActor
    func testEachPassReplacesItsLibrarysReportAndItIsKept() {
        let coordinator = SyncCoordinator.shared
        let source = "webdav:https://missing-test.example/|"
        defer { coordinator.recordMissingModules([:], source: source) }
        coordinator.recordMissingModules(["Translations/ESVs.lamp": .notOnServer], source: source)
        XCTAssertEqual(coordinator.missingModules[source], ["Translations/ESVs.lamp": .notOnServer])
        let stored = UserDefaults.standard.dictionary(forKey: "LibrarySync.missingModules.v1") as? [String: [String: String]]
        XCTAssertEqual(stored?[source], ["Translations/ESVs.lamp": "notOnServer"])
        coordinator.recordMissingModules(["Translations/NETs.lamp": .folderNotListed], source: source)
        XCTAssertEqual(coordinator.missingModules[source], ["Translations/NETs.lamp": .folderNotListed], "replaced, not added to")
        coordinator.recordMissingModules([:], source: source)
        XCTAssertNil(coordinator.missingModules[source], "found again: no mark")
    }

    /// A pass that never reached the library's files leaves its report
    /// standing but unconfirmed, for that library only, and kept across
    /// launches; one that checked them, even if it failed later, confirms it.
    @MainActor
    func testAFailedCheckLeavesTheReportUnconfirmedForItsLibraryOnly() {
        let coordinator = SyncCoordinator.shared
        let source = "webdav:https://unchecked-test.example/|"
        let other = "webdav:https://unchecked-other.example/|"
        defer {
            coordinator.recordMissingModules([:], source: source)
            coordinator.recordMissingModules([:], source: other)
        }
        coordinator.recordMissingModules(["Translations/ESVs.lamp": .notOnServer], source: source)
        coordinator.libraryCheckStarted(source: source)
        coordinator.libraryCheckFailed(source: source, reason: "offline")
        XCTAssertEqual(coordinator.uncheckedLibraries[source], "offline")
        XCTAssertEqual(coordinator.missingModules[source], ["Translations/ESVs.lamp": .notOnServer], "kept, not cleared")
        let stored = UserDefaults.standard.dictionary(forKey: "LibrarySync.uncheckedLibraries.v1") as? [String: String]
        XCTAssertEqual(stored?[source], "offline")

        coordinator.libraryCheckStarted(source: other)
        coordinator.recordMissingModules([:], source: other)
        XCTAssertEqual(coordinator.uncheckedLibraries[source], "offline", "another library's check confirms nothing here")

        coordinator.libraryCheckStarted(source: source)
        coordinator.recordMissingModules(["Translations/ESVs.lamp": .notOnServer], source: source)
        coordinator.libraryCheckFailed(source: source, reason: "one file failed")
        XCTAssertNil(coordinator.uncheckedLibraries[source], "it had checked the files")
    }
}

/// The info sheet reads core's record of a module: a built-in translation's
/// every column from the bundle, and one of the person's from the phone's
/// own database, both in the shared layout.
final class ModuleInfoTests: XCTestCase {
    func testABuiltInTranslationsRecordIsReadFromTheBundle() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let id = bundledID("BSBs")
        let module = DisplayModule(id: "translation-\(id)", name: "Berean Standard Bible", type: .translation, description: nil, version: "BSB")
        let info = ModuleInfo.read(module, storage: nil)
        XCTAssertEqual(info.details.first?.label, "ID")
        XCTAssertEqual(info.details.first?.value, id)
        XCTAssertTrue(info.details.contains { $0.isHeading && $0.label == "translations" })
        XCTAssertTrue(info.details.contains { $0.label == "Built-in Database" && $0.value == "bundled_modules.db" })
        XCTAssertEqual(info.details.first { $0.label == "versification" }?.value, "eng")
        XCTAssertEqual(info.about.first { $0.label == "Language" }?.value, "English")
    }

    func testAPersonsModuleIsReadFromThePhonesOwnDatabase() throws {
        let id = "module-info-test-\(UUID().uuidString)"
        let database = ModuleDatabase.shared
        try database.saveModule(Module(id: id, type: .devotional, name: "Info Test", description: "Kept here", author: "A. Reader", filePath: "\(id).lamp", isEditable: true))
        defer { try? database.deleteModule(id: id) }
        let module = DisplayModule(from: try XCTUnwrap(database.registry.getModule(id: id)))
        let info = ModuleInfo.read(module, storage: nil)
        XCTAssertTrue(info.details.contains { $0.label == "Library Database" && $0.value == "usermodules.db" })
        XCTAssertTrue(info.details.contains { $0.isHeading && $0.label == "modules" })
        XCTAssertEqual(info.details.first { $0.label == "file_path" }?.value, "\(id).lamp")
        XCTAssertEqual(info.about.first { $0.label == "Author" }?.value, "A. Reader")
        XCTAssertEqual(info.about.first { $0.label == "Description" }?.value, "Kept here")
    }
}

/// Highlights count Characters into a verse, as the Mac and core do; the
/// reader's text view counts UTF-16. Pointed Hebrew is where they part.
final class VerseTextOffsetsTests: XCTestCase {
    // "In the beginning created": three words, each letter carrying points.
    private let hebrew = "בְּרֵאשִׁית בָּרָא אֱלֹהִים"

    func testUTF16PositionsBecomeCharacters() {
        let text = hebrew
        XCTAssertNotEqual(text.count, text.utf16.count)
        let secondWord = (text as NSString).range(of: "בָּרָא")
        let start = VerseTextOffsets.characterOffset(utf16: secondWord.location, in: text)
        let end = VerseTextOffsets.characterOffset(utf16: NSMaxRange(secondWord), in: text, roundingUp: true)
        XCTAssertEqual(String(Array(text)[start..<end]), "בָּרָא")
        XCTAssertEqual(start, Array(text).firstIndex(of: " ")! + 1)
    }

    func testAPositionInsideALetterTakesTheWholeLetter() {
        // Between a consonant and its point: the selection keeps the letter.
        let text = "בְּ"
        XCTAssertEqual(text.count, 1)
        XCTAssertEqual(VerseTextOffsets.characterOffset(utf16: 1, in: text), 0)
        XCTAssertEqual(VerseTextOffsets.characterOffset(utf16: 1, in: text, roundingUp: true), 1)
        XCTAssertEqual(VerseTextOffsets.characterOffset(utf16: text.utf16.count, in: text), 1)
    }

    func testCharactersDrawOverTheirOwnLetters() throws {
        let text = hebrew
        let range = try XCTUnwrap(VerseTextOffsets.utf16Range(characters: 0, 6, in: text))
        XCTAssertEqual((text as NSString).substring(with: range), "בְּרֵאשִׁית")
        // Past the end is clamped; an empty range draws nothing.
        XCTAssertEqual(VerseTextOffsets.utf16Range(characters: 11, 99, in: text)?.length,
                       (text as NSString).length - (text as NSString).range(of: "אֱלֹהִים").location)
        XCTAssertNil(VerseTextOffsets.utf16Range(characters: 4, 4, in: text))
        XCTAssertNil(VerseTextOffsets.utf16Range(characters: 99, 120, in: text))
    }

    func testTrimmingDropsOnlyEdgeWhitespace() throws {
        let text = Array("  in the beginning ")
        let trimmed = try XCTUnwrap(VerseTextOffsets.trimmed(0, text.count, in: text))
        XCTAssertEqual(String(text[trimmed.start..<trimmed.end]), "in the beginning")
        XCTAssertNil(VerseTextOffsets.trimmed(0, 2, in: text))
        XCTAssertNil(VerseTextOffsets.trimmed(5, 99, in: Array("abc")))
    }
}

/// The reader's highlight panel: what it copies, and how a mark chosen
/// meets the highlights already there.
final class HighlightPanelTests: XCTestCase {
    func testACitationIsTheReferenceThenTheWordsInStraightQuotes() {
        let spans = [HighlightSpan(ref: 43003016, sc: 0, ec: 3), HighlightSpan(ref: 43003017, sc: 0, ec: 3)]
        XCTAssertEqual(
            ChapterTextView.Coordinator.citation(of: spans, words: "For  God\n so", translationId: nil),
            "(John 3:16-17)\n\"For God so\""
        )
        // Across a chapter, the end reference in full
        let across = [HighlightSpan(ref: 43003036, sc: 0, ec: 3), HighlightSpan(ref: 43004001, sc: 0, ec: 3)]
        XCTAssertEqual(
            ChapterTextView.Coordinator.citation(of: across, words: "x", translationId: nil),
            "(John 3:36-4:1)\n\"x\""
        )
    }

    @MainActor
    func testAMarkReplacesHighlightsWhollyInsideItsWordsAndLeavesOverlapsBeneath() async throws {
        let database = try UserModulesFixture.empty(in: self)
        let moduleId = "panel-test-\(UUID().uuidString)"
        let now = Int(Date().timeIntervalSince1970)
        try database.saveModule(Module(
            id: moduleId, type: .highlights, name: "Panel Test", description: nil, author: nil, version: nil,
            filePath: "\(moduleId).lamp", fileHash: nil, lastSynced: nil, isEditable: true, keyType: nil,
            seriesFull: nil, seriesAbbrev: nil, seriesId: nil, createdAt: now, updatedAt: now
        ))
        defer { try? database.deleteModule(id: moduleId) }
        let set = HighlightSet(
            id: UUID().uuidString, moduleId: moduleId, name: "Panel Test", description: nil,
            translationId: "BSBs", created: now, lastModified: now
        )
        try database.saveHighlightSet(set)

        let manager = HighlightManager(database: database)
        let target = HighlightManager.Target(setId: set.id, translationId: "BSBs")
        let inside = try manager.addHighlight(ref: 1001001, startChar: 4, endChar: 9, style: .highlight, color: .green, to: target)
        let across = try manager.addHighlight(ref: 1001001, startChar: 15, endChar: 30, style: .highlight, color: .pink, to: target)

        let made = try await manager.mark([HighlightSpan(ref: 1001001, sc: 0, ec: 20)], style: .underlineSolid, color: .blue, to: target)

        let left = try database.getHighlights(setId: set.id, ref: 1001001)
        XCTAssertFalse(left.contains { $0.id == inside.id }, "a highlight wholly inside is replaced")
        XCTAssertTrue(left.contains { $0.id == across.id }, "one only overlapping stays beneath")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(left.first { $0.id == made.first?.id }?.highlightStyle, .underlineSolid)
    }
}

/// A writing's save never lands over a newer copy stored since the one saved
/// was loaded: the check and the write are one transaction.
final class WritingConditionalSaveTests: XCTestCase {
    private let database = ModuleDatabase.shared

    /// A writing in a collection of its own, removed when the test ends.
    private func writing() throws -> (id: String, entry: (String, Int?) -> DevotionalEntry) {
        let id = UUID().uuidString
        let moduleID = "conditional-save-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleID, type: .devotional, name: "Writings", filePath: "\(moduleID).lamp", isEditable: true
        ))
        addTeardownBlock {
            try? ModuleDatabase.shared.deleteDevotionalEntry(id: id)
            try? ModuleDatabase.shared.deleteModule(id: moduleID)
        }
        return (id, { text, revision in
            DevotionalEntry(
                from: Devotional(
                    meta: DevotionalMeta(id: id, title: "Conditional save", created: 100, lastModified: revision),
                    markdownContent: text
                ),
                moduleId: moduleID
            )
        })
    }

    private var now: Int { Int(Date().timeIntervalSince1970) }

    private func ledgerEntry(_ id: String) throws -> LampPersonalDeletionLedger.Entry? {
        try database.read { try ModuleDatabase.personalDeletionLedger(in: $0) }.entry(.devotional, id)
    }

    /// The ledger compares the copy exactly, so a deletion made after it,
    /// even by the clock alone as an older app makes one, deletes it.
    private func assertRecordedAsItself(_ id: String, second: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        guard let presence = try ledgerEntry(id)?.presentSince
        else { return XCTFail("no presence recorded", file: file, line: line) }
        XCTAssertGreaterThanOrEqual(presence, Int64(second) * 1_000, "recorded as the second it is stored as", file: file, line: line)
        var ledger = try database.read { try ModuleDatabase.personalDeletionLedger(in: $0) }
        ledger.recordDeletion(.devotional, id, at: max(presence, ModuleDatabase.nowMilliseconds()))
        XCTAssertTrue(ledger.isDeleted(.devotional, id, itemModified: second), file: file, line: line)
    }

    /// A conflict's choice is saved as an edit made here is, by core: dated
    /// now, after both copies, and recorded present at that time. Dated a
    /// second ahead with its presence at the clock, as before, a deletion
    /// made just after the choice on another device lost to it.
    func testAConflictChoiceIsDatedNowAndRecordedAsItself() throws {
        let (id, entry) = try writing()
        let moduleID = entry("", nil).moduleId
        try database.saveDevotionalEntry(entry("Written here.", 1_700_000_000))
        func copy(_ text: String) -> Devotional {
            Devotional(
                meta: DevotionalMeta(id: id, title: "Conditional save", created: 100, lastModified: 1_700_000_000),
                markdownContent: text
            )
        }
        let conflict = DevotionalConflict(id: id, localEntry: copy("Written here."), cloudEntry: copy("Written there."))

        // The choice's write alone: resolving through the manager also
        // publishes the collection, which no test may do.
        let before = now
        try ModuleSyncManager.shared.saveDevotionalChoice(conflict, resolution: .keepCloud, moduleId: moduleID)
        let after = now
        let stored = try XCTUnwrap(database.getDevotionalEntry(id: id))
        XCTAssertTrue(stored.contentJson.contains("Written there."), "the other device's copy is kept")
        let second = try XCTUnwrap(stored.lastModified)
        // In the second it was made, not the one after: exactly, unless the
        // clock turned a second meanwhile.
        if before == after {
            XCTAssertEqual(second, before, "dated now, not ahead of the clock")
        } else {
            XCTAssertLessThanOrEqual(second, after, "dated now, not ahead of the clock")
        }
        try assertRecordedAsItself(id, second: second)
    }

    /// A copy an import chose is dated by core as a save made here, so the
    /// store records it present at its own time where that is ahead of the
    /// clock: at the clock, the ledger read it as saved at the end of its
    /// second, and a deletion made in that second lost to it.
    func testAnImportedCopyIsRecordedAtItsOwnTime() throws {
        let (id, entry) = try writing()
        let store = try PhoneWritingImportStore(newWritingModuleID: entry("", nil).moduleId)
        let stamp = (Int64(now) + 600) * 1_000 + 1
        let writing = LampDevotional(
            id: id, moduleID: "personal-devotionals", moduleName: "My Writing",
            title: "Imported", content: "From a file.",
            lastModified: Date(timeIntervalSince1970: Double(stamp) / 1_000)
        )
        XCTAssertNotNil(try store.saveImportedWriting(writing, expecting: nil))
        XCTAssertEqual(try ledgerEntry(id)?.presentSince, stamp)
        try assertRecordedAsItself(id, second: Int(stamp / 1_000))
    }

    /// A file's time past any stamp, which front matter can give in seconds,
    /// is recorded at the latest stamp rather than trapping in the
    /// conversion to milliseconds.
    func testAnImportedCopyDatedPastAnyStampIsRecordedAtTheLatest() throws {
        let (id, entry) = try writing()
        let store = try PhoneWritingImportStore(newWritingModuleID: entry("", nil).moduleId)
        let writing = LampDevotional(
            id: id, moduleID: "personal-devotionals", moduleName: "My Writing",
            title: "Imported", content: "From a file.",
            lastModified: Date(timeIntervalSince1970: 100_000_000_000_000_000)
        )
        XCTAssertNotNil(try store.saveImportedWriting(writing, expecting: nil))
        XCTAssertEqual(try ledgerEntry(id)?.presentSince, 9_000_000_000_000_000_000)
    }

    /// Edits kept beside a newer version, then kept again (typing on while
    /// the first keep saved, or leaving with more unsaved), go over the copy
    /// they were kept as: one "(your edits)" writing, not one per keep. Once
    /// that copy is edited elsewhere, it's left, and a new one is made.
    @MainActor
    func testKeepingEditsAgainWritesOverTheCopyKeptBefore() async throws {
        let (id, entry) = try writing()
        let moduleID = entry("", nil).moduleId
        func edits(_ text: String) -> Devotional {
            Devotional(
                meta: DevotionalMeta(id: id, title: "Conditional save", created: 100, lastModified: 100),
                markdownContent: text
            )
        }
        func copies() throws -> [DevotionalEntry] {
            try database.read { db in
                try DevotionalEntry.filter(Column("module_id") == moduleID).filter(Column("id") != id).fetchAll(db)
            }
        }
        addTeardownBlock {
            for copy in (try? copies()) ?? [] { try? ModuleDatabase.shared.deleteDevotionalEntry(id: copy.id) }
        }
        let line = WritingSaveLine()

        let firstKept = await DevotionalView.keepAsCopy(edits("Mine."), moduleId: moduleID, over: line.keptCopy, publishing: false)
        let first = try XCTUnwrap(firstKept)
        line.kept(first, through: 1, text: "Mine.")
        XCTAssertEqual(first.title, "Conditional save (your edits)")
        let againKept = await DevotionalView.keepAsCopy(edits("Mine, and more."), moduleId: moduleID, over: line.keptCopy, publishing: false)
        let again = try XCTUnwrap(againKept)
        line.kept(again, through: 2, text: "Mine, and more.")
        XCTAssertEqual(again.id, first.id)
        XCTAssertGreaterThan(again.second, first.second)
        XCTAssertEqual(try copies().count, 1, "one copy, holding the later edits")
        XCTAssertTrue(try XCTUnwrap(copies().first).contentJson.contains("Mine, and more."))

        // Edited elsewhere since: those edits stay, and the next keep is new.
        _ = try database.saveHeldDevotionalEntry(
            DevotionalEntry(from: Devotional(
                meta: DevotionalMeta(id: first.id, title: first.title, created: 100, lastModified: nil),
                markdownContent: "Edited on the Mac."
            ), moduleId: moduleID),
            over: again.second
        )
        let thirdKept = await DevotionalView.keepAsCopy(edits("Mine, and yet more."), moduleId: moduleID, over: line.keptCopy, publishing: false)
        let third = try XCTUnwrap(thirdKept)
        XCTAssertNotEqual(third.id, first.id)
        XCTAssertEqual(try copies().count, 2)
        XCTAssertTrue(try XCTUnwrap(database.getDevotionalEntry(id: first.id)).contentJson.contains("Edited on the Mac."))
    }

    /// A save the view queued as it went, with text taken before a keep's
    /// last read of the editor, is held by the kept copy if it's the same
    /// text, and otherwise isn't written over it (nor it over the copy):
    /// which is newer can't be told. One taken after keeps over it.
    @MainActor
    func testAKeepHoldsOnlyTheTextItKept() {
        let line = WritingSaveLine()
        let leaving = line.takeSnapshot()
        let keep = line.takeSnapshot()
        line.kept(.init(id: "copy", second: 1, title: "Copy"), through: keep, text: "Mine, read last.")
        XCTAssertEqual(line.keptText(leaving, "Mine, read last."), .holds)
        XCTAssertEqual(line.keptText(leaving, "Mine, typed as it left."), .unknown)
        XCTAssertEqual(line.keptText(line.takeSnapshot(), "Mine, and more."), .after)
    }

    /// A keep refused over the copy it kept before (edited elsewhere since)
    /// takes back the pictures it put in that copy's folder: sync publishes
    /// a folder whatever its writing names.
    @MainActor
    func testARefusedKeepLeavesNoPicturesInTheEarlierCopy() async throws {
        let (id, entry) = try writing()
        let moduleID = entry("", nil).moduleId
        let media = DevotionalMediaStorage.shared
        let files = FileManager.default
        let original = media.mediaDirectory(devotionalId: id, moduleId: moduleID)
        try files.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: original.appendingPathComponent("one.jpg"))
        var made: [String] = []
        addTeardownBlock {
            try? files.removeItem(at: original)
            for copy in made {
                try? files.removeItem(at: media.mediaDirectory(devotionalId: copy, moduleId: moduleID))
                try? ModuleDatabase.shared.deleteDevotionalEntry(id: copy)
            }
        }
        let edits = Devotional(
            meta: DevotionalMeta(id: id, title: "Conditional save", created: 100, lastModified: 100),
            markdownContent: "Mine."
        )
        let firstKept = await DevotionalView.keepAsCopy(edits, moduleId: moduleID, publishing: false)
        let first = try XCTUnwrap(firstKept)
        made.append(first.id)
        let earlier = media.mediaDirectory(devotionalId: first.id, moduleId: moduleID)
        XCTAssertTrue(files.fileExists(atPath: earlier.appendingPathComponent("one.jpg").path))

        _ = try database.saveHeldDevotionalEntry(
            DevotionalEntry(from: Devotional(
                meta: DevotionalMeta(id: first.id, title: first.title, created: 100, lastModified: nil),
                markdownContent: "Edited on the Mac."
            ), moduleId: moduleID),
            over: first.second
        )
        try Data("two".utf8).write(to: original.appendingPathComponent("two.jpg"))
        let secondKept = await DevotionalView.keepAsCopy(edits, moduleId: moduleID, over: first, publishing: false)
        let second = try XCTUnwrap(secondKept)
        made.append(second.id)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertFalse(files.fileExists(atPath: earlier.appendingPathComponent("two.jpg").path))
        XCTAssertTrue(files.fileExists(atPath: earlier.appendingPathComponent("one.jpg").path), "its own stay")
        let new = media.mediaDirectory(devotionalId: second.id, moduleId: moduleID)
        XCTAssertTrue(files.fileExists(atPath: new.appendingPathComponent("two.jpg").path))
    }

    /// Over a newer stored copy, nothing is written; over the copy it holds,
    /// the save goes in, dated after it.
    func testASaveIsRefusedOverANewerStoredCopyAndTakenOverTheOneItHolds() throws {
        let (id, entry) = try writing()
        try database.saveDevotionalEntry(entry("Synced from the Mac.", 200))

        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Edited here.", nil), over: 150), .newer)
        XCTAssertEqual(try database.getDevotionalEntry(id: id)?.lastModified, 200, "the newer copy stays")

        guard case .saved(let second) = try database.saveHeldDevotionalEntry(entry("Edited here.", nil), over: 200)
        else { return XCTFail("not saved") }
        XCTAssertGreaterThan(second, 200)
        XCTAssertEqual(try database.getDevotionalEntry(id: id)?.lastModified, second)
    }

    /// Deleted on this device while an editor held it, a writing stays
    /// deleted: its save writes nothing and records nothing. It used to be
    /// written back, and the deletion undone on every device.
    func testASaveOfAWritingDeletedHereWritesNothing() throws {
        let (id, entry) = try writing()
        let stored = try database.saveNewDevotionalEntry(entry("Mine.", nil))
        try database.deleteDevotionalEntry(id: id)
        let deletion = try ledgerEntry(id)

        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Edited.", nil), over: stored), .notStored)
        XCTAssertNil(try database.getDevotionalEntry(id: id))
        XCTAssertEqual(try ledgerEntry(id), deletion)
    }

    /// Deleted on another device while it was held here (sync took the row,
    /// not a Delete here), it's put back, dated after the deletion, as the
    /// Mac does: an edit made after a deletion arrived wins.
    func testASaveOfAWritingDeletedElsewhereIsPutBack() throws {
        let (id, entry) = try writing()
        let stored = try database.saveNewDevotionalEntry(entry("Mine.", nil))
        let deletedAt = Int64(now + 5) * 1_000
        try database.write { db in
            try db.execute(sql: "DELETE FROM devotional_entries WHERE id = ?", arguments: [id])
            try ModuleDatabase.recordPersonalDeletion(db, .devotional, id, at: deletedAt)
        }

        guard case .putBack(let second) = try database.saveHeldDevotionalEntry(entry("Edited.", nil), over: stored)
        else { return XCTFail("not put back") }
        XCTAssertNotNil(try database.getDevotionalEntry(id: id))
        XCTAssertGreaterThan(Int64(second) * 1_000, deletedAt)
        XCTAssertEqual(try ledgerEntry(id)?.isDeleted(itemModified: second), false)
    }

    /// An undated writing deleted here stays deleted: its editor holds the
    /// time it opened it, not a second of the copy's own.
    func testAnUndatedWritingDeletedHereStaysDeleted() throws {
        let (id, entry) = try writing()
        _ = try database.saveNewDevotionalEntry(entry("Mine.", nil))
        try database.write { db in
            try db.execute(sql: "UPDATE devotional_entries SET last_modified = NULL WHERE id = ?", arguments: [id])
        }
        let opened = now
        try database.deleteDevotionalEntry(id: id)
        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Edited.", nil), over: opened), .notStored)
    }

    /// A Delete in the list after sync took the row away still counts as
    /// deleted here, for the copy the list showed.
    func testADeleteAfterSyncTookTheRowStillCounts() throws {
        let (id, entry) = try writing()
        let shown = try database.saveNewDevotionalEntry(entry("Mine.", nil))
        try database.write { db in
            try db.execute(sql: "DELETE FROM devotional_entries WHERE id = ?", arguments: [id])
        }
        try database.deleteDevotionalEntry(id: id, copySavedAt: shown)
        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Edited.", nil), over: shown), .notStored)
    }

    /// Deleted here, then brought back (an import, here), a writing held
    /// again from the copy brought back is put back when another device
    /// deletes it: the Delete here removed an older copy, not this one.
    func testAWritingDeletedHereAndBroughtBackCanBePutBackLater() throws {
        let (id, entry) = try writing()
        let first = try database.saveNewDevotionalEntry(entry("Mine.", nil))
        try database.deleteDevotionalEntry(id: id)
        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Edited.", nil), over: first), .notStored)

        let broughtBack = try database.saveNewDevotionalEntry(entry("Imported again.", nil))
        try database.write { db in
            try db.execute(sql: "DELETE FROM devotional_entries WHERE id = ?", arguments: [id])
            try ModuleDatabase.recordPersonalDeletion(db, .devotional, id, at: Int64(broughtBack + 2) * 1_000)
        }
        guard case .putBack = try database.saveHeldDevotionalEntry(entry("Edited again.", nil), over: broughtBack)
        else { return XCTFail("not put back") }
    }

    /// An edit of a copy dated ahead (another device's clock fast) is stored
    /// after it, and two saves take two seconds: dated by the clock alone,
    /// they went in older than that copy, or as one.
    func testSavesAreDatedAfterWhatTheyFollow() throws {
        let (id, entry) = try writing()
        let ahead = now + 600
        try database.saveDevotionalEntry(entry("Theirs.", ahead))

        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Mine.", nil), over: ahead), .saved(ahead + 1))
        XCTAssertEqual(try database.saveHeldDevotionalEntry(entry("Mine again.", nil), over: ahead + 1), .saved(ahead + 2))
        XCTAssertEqual(try database.getDevotionalEntry(id: id)?.lastModified, ahead + 2)
    }

    /// Deleting a copy dated ahead deletes it by the ledger: dated by the
    /// clock alone, the deletion fell before that copy's second.
    func testDeletingACopyDatedAheadDeletesIt() throws {
        let (id, entry) = try writing()
        let ahead = now + 600
        try database.saveDevotionalEntry(entry("Theirs.", ahead))
        try database.deleteDevotionalEntry(id: id)
        XCTAssertEqual(try ledgerEntry(id)?.isDeleted(itemModified: ahead), true)
    }
}

extension WritingConditionalSaveTests {
    /// Every change to a collection's writings, or to its own row, is
    /// counted, so the assistant's sheet can tell it hasn't changed without
    /// exporting it; another collection's changes aren't its.
    func testACollectionsChangesAreCountedAndNoOtherCollectionsAre() throws {
        let id = UUID().uuidString
        let moduleID = "collection-changes-\(UUID().uuidString)"
        let otherID = "collection-changes-\(UUID().uuidString)"
        func module(_ id: String, named name: String) -> Module {
            Module(id: id, type: .devotional, name: name, filePath: "\(id).lamp", isEditable: true)
        }
        try database.saveModule(module(moduleID, named: "Writings"))
        try database.saveModule(module(otherID, named: "Others"))
        addTeardownBlock {
            try? ModuleDatabase.shared.deleteDevotionalEntry(id: id)
            try? ModuleDatabase.shared.deleteModule(id: moduleID)
            try? ModuleDatabase.shared.deleteModule(id: otherID)
        }
        func changes() throws -> Int64 { try database.devotionalCollectionChanges(moduleID: moduleID) }
        func save(_ text: String) throws {
            try database.saveDevotionalEntry(DevotionalEntry(
                from: Devotional(
                    meta: DevotionalMeta(id: id, title: "Counted", created: 100, lastModified: 200),
                    markdownContent: text
                ),
                moduleId: moduleID
            ))
        }
        var last = try changes()
        func XCTAssertCounted(_ what: String) throws {
            let now = try changes()
            XCTAssertGreaterThan(now, last, what)
            last = now
        }
        try save("Grace abounds.")
        try XCTAssertCounted("a writing added")
        try save("Grace abounds all the more.")
        try XCTAssertCounted("a writing changed")
        try database.saveModule(module(moduleID, named: "Writings, renamed"))
        try XCTAssertCounted("the collection renamed")
        try database.saveModule(module(otherID, named: "Others, renamed"))
        XCTAssertEqual(try changes(), last, "another collection's change")
        try database.deleteDevotionalEntry(id: id)
        try XCTAssertCounted("a writing removed")
    }

    /// The same count for the other two editable collections, so a pass
    /// compiles one only when something in it moved (v45).
    ///
    /// Written in SQL rather than through the models: what is under test is
    /// the triggers, and a note carries its module while a highlight and a
    /// theme name a set, which carries one — so the set's trigger has to look
    /// the module up.
    func testNotesAndHighlightsAreCountedForTheirOwnCollection() throws {
        let notesID = "note-changes-\(UUID().uuidString)"
        let highlightsID = "highlight-changes-\(UUID().uuidString)"
        let noteID = "note-\(UUID().uuidString)"
        let setID = "set-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: notesID, type: .notes, name: "Notes", filePath: "\(notesID).lamp", isEditable: true
        ))
        try database.saveModule(Module(
            id: highlightsID, type: .highlights, name: "Highlights",
            filePath: "\(highlightsID).lamp", isEditable: true
        ))
        addTeardownBlock {
            try? ModuleDatabase.shared.write { db in
                try db.execute(sql: "DELETE FROM note_entries WHERE id = ?", arguments: [noteID])
                try db.execute(sql: "DELETE FROM highlight_sets WHERE id = ?", arguments: [setID])
            }
            try? ModuleDatabase.shared.deleteModule(id: notesID)
            try? ModuleDatabase.shared.deleteModule(id: highlightsID)
        }

        func changes(_ moduleID: String) throws -> Int64 {
            try database.devotionalCollectionChanges(moduleID: moduleID)
        }

        var lastNotes = try changes(notesID)
        func XCTAssertNotesCounted(_ what: String) throws {
            let now = try changes(notesID)
            XCTAssertGreaterThan(now, lastNotes, what)
            lastNotes = now
        }
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO note_entries (id, module_id, verse_id, book, chapter, verse, content)
                VALUES (?, ?, 1001001, 1, 1, 1, 'A note.')
                """, arguments: [noteID, notesID])
        }
        try XCTAssertNotesCounted("a note added")
        try database.write { db in
            try db.execute(
                sql: "UPDATE note_entries SET content = 'Edited.' WHERE id = ?",
                arguments: [noteID]
            )
        }
        try XCTAssertNotesCounted("a note changed")
        try database.write { db in
            try db.execute(sql: "DELETE FROM note_entries WHERE id = ?", arguments: [noteID])
        }
        try XCTAssertNotesCounted("a note removed")

        var lastHighlights = try changes(highlightsID)
        func XCTAssertHighlightsCounted(_ what: String) throws {
            let now = try changes(highlightsID)
            XCTAssertGreaterThan(now, lastHighlights, what)
            lastHighlights = now
        }
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO highlight_sets
                    (id, module_id, name, translation_id, created, last_modified)
                VALUES (?, ?, 'A set', 'kjv', 100, 100)
                """, arguments: [setID, highlightsID])
        }
        try XCTAssertHighlightsCounted("a set added")
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO highlights (set_id, ref, sc, ec, style, color)
                VALUES (?, 1001001, 0, 5, 0, '#FFEE88')
                """, arguments: [setID])
        }
        try XCTAssertHighlightsCounted("a highlight added, which names its set")
        try database.write { db in
            try db.execute(sql: """
                INSERT INTO highlight_themes (set_id, color, style, name)
                VALUES (?, '#FFEE88', 0, 'Promise')
                """, arguments: [setID])
        }
        try XCTAssertHighlightsCounted("a theme added, which names its set")

        // And neither collection's changes are the other's.
        let notesNow = try changes(notesID)
        try database.write { db in
            try db.execute(
                sql: "UPDATE highlight_sets SET name = 'A set, renamed' WHERE id = ?",
                arguments: [setID]
            )
        }
        try XCTAssertHighlightsCounted("the set renamed")
        XCTAssertEqual(
            try changes(notesID), notesNow,
            "a highlight set's change is not the notes collection's"
        )
    }
}

/// The writer's ✓ clears, made in the page's text when it's a moment ahead
/// of the session's: none waits on a report that may never match.
@MainActor
final class WritingReviewSessionTests: XCTestCase {
    func testACarryChecksTheSavedRevisionAndReportsOnlyChangedMarks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LampWritingReviewStore(rootURL: root)
        let id = UUID().uuidString
        let previous = "One alpha beta gamma three."
        let current = "One alpha mine beta gamma three."
        try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: "One two three.", to: previous))
        let before = try store.review(writingID: id)
        var writes = 0
        func save(over text: String, revision: Int) async {
            let carry = WritingReviewMarks.saves.reserveCarry(for: id)
            WritingReviewMarks.carry(
                carry, for: id, from: text, to: current, savedAs: revision, in: store,
                storedRevision: { $0 == id ? 42 : nil }, onWrite: { writes += 1 }
            )
            await WritingReviewMarks.work.drained()
        }

        await save(over: previous, revision: 41)
        XCTAssertEqual(try store.review(writingID: id), before)
        XCTAssertTrue(WritingReviewTexts.shared.known(for: id).isEmpty)
        XCTAssertEqual(writes, 0)

        await save(over: previous, revision: 42)
        let ranges = try store.review(writingID: id).highlightedRanges(in: current)
        XCTAssertEqual(ranges.map { (current as NSString).substring(with: $0) }, ["alpha", "beta gamma"])
        XCTAssertEqual(WritingReviewTexts.shared.known(for: id), [current])
        XCTAssertEqual(writes, 1)

        await save(over: current, revision: 42)
        XCTAssertEqual(writes, 1, "a details-only save that moves no marks asks for no pass")
    }

    /// The phone checks for the file after reading the revision. Core's
    /// earlier check alone would let the update recreate an empty file.
    func testACarryLeavesMarksDeletedDuringTheRevisionReadAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LampWritingReviewStore(rootURL: root)
        let id = UUID().uuidString
        try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: "One.", to: "One two."))
        let carry = WritingReviewMarks.saves.reserveCarry(for: id)
        WritingReviewMarks.carry(
            carry, for: id, from: "One two.", to: "One more two.", savedAs: 42, in: store,
            storedRevision: { writingID in
                do { try store.remove(writingID: writingID) } catch { XCTFail("\(error)") }
                return 42
            },
            onWrite: { XCTFail("a deletion by sync is not a local change") }
        )
        await WritingReviewMarks.work.drained()
        XCTAssertNil(try store.snapshot(writingID: id).modified)
        XCTAssertTrue(WritingReviewTexts.shared.known(for: id).isEmpty)
    }

    /// Run settles immediately. Each poll runs one step inside its wait,
    /// then either the notice cancels it or the clock releases the interval.
    /// With no step left, end the follow even if a wake was missed.
    @MainActor
    private final class Clock {
        var polls = 0
        var onPoll: (@MainActor () async throws -> Void)?

        func sleep(_ duration: Duration) async throws {
            if duration == LampWritingReviewSession.settleDelay { return }
            XCTAssertEqual(duration, LampWritingReviewSession.checkInterval)
            polls += 1
            guard let onPoll else { throw CancellationError() }
            try await onPoll()
            try Task.checkCancellation()
        }
    }

    private func follow(
        _ id: String, _ text: String, document: String? = nil,
        store: LampWritingReviewStore = LibrarySyncPass.reviewStore,
        work: LampWritingReviewWork? = nil,
        texts: LampWritingReviewTexts = LampWritingReviewTexts(),
        onWrite: @escaping @MainActor () -> Void = {},
        hold: @escaping LampWritingReviewSession.Hold = WritingReviewMarks.hold,
        betweenPolls steps: [@MainActor (WritingReviewSession) async throws -> Void] = [],
        file: StaticString = #filePath, line: UInt = #line
    ) async -> WritingReviewSession {
        let clock = Clock()
        let session = WritingReviewSession(
            root: store.rootURL, work: work ?? WritingReviewMarks.work, texts: texts,
            cleared: WritingRestoreObligations.shared.cleared(for:), onWrite: onWrite, hold: hold, sleep: clock.sleep
        )
        var remaining = steps[...]
        clock.onPoll = {
            guard let step = remaining.popFirst() else { throw CancellationError() }
            await session.engine.drawn()
            do { try await step(session) } catch {
                XCTFail("\(error)", file: file, line: line)
                throw error
            }
        }
        defer { clock.onPoll = nil }
        await session.follow(writingID: id, document: document, text: text, isShown: true)
        await session.engine.drawn()
        XCTAssertEqual(clock.polls, steps.count + 1, file: file, line: line)
        return session
    }

    private func finish(
        _ write: LampWritingReviewSession.Write?, in session: WritingReviewSession,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let written = await write?.value
        XCTAssertEqual(written, true, file: file, line: line)
        await session.engine.drawn()
    }

    private func temporaryStore() -> LampWritingReviewStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return LampWritingReviewStore(rootURL: root)
    }

    private func marking(_ words: String, in text: String) -> String {
        text.replacingOccurrences(of: words, with: "\(LampWritingReview.markStart)\(words)\(LampWritingReview.markEnd)")
    }

    func testAProseCheckHoldsOnce() async throws {
        try await checkHold()
    }

    func testADocumentCheckHoldsOnceAcrossAReservation() async throws {
        try await checkHold(document: "notes.md")
    }

    func testAFailedCheckEndsItsOneHold() async throws {
        try await checkHold(failWrite: true)
    }

    private func checkHold(document: String? = nil, failWrite: Bool = false) async throws {
        let store = temporaryStore()
        let text = "One alpha two."
        try store.save(LampWritingReview(writingID: "w", document: document)
            .markingAssistantChange(from: "One two.", to: text))
        let work = LampWritingReviewWork()
        var begins = 0
        var ends = 0
        let session = await follow("w", text, document: document, store: store, work: work, hold: {
            begins += 1
            return { ends += 1 }
        })
        XCTAssertEqual(session.count, 1)
        if failWrite {
            // The store refuses to overwrite an unreadable record.
            try Data("broken".utf8).write(to: store.url(writingID: "w", document: document))
        }
        let place = document == nil ? nil : work.reserve()
        let write = session.clear(
            markedMarkdown: marking("alpha", in: text), pageText: text, answersPage: true, wholeBlock: true
        )
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 0)
        place?.giveUp()
        let written = await write?.value
        XCTAssertEqual(written, !failWrite)
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 1)
    }

    func testANoticeWakesTheFollowWithoutReleasingAnInterval() async throws {
        let store = temporaryStore()
        let text = "One alpha two."
        let session = await follow("w", text, store: store, betweenPolls: [{ session in
            XCTAssertEqual(session.count, 0)
            try store.save(LampWritingReview(writingID: "w").markingAssistantChange(from: "One two.", to: text))
            NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil)
            XCTAssertTrue(Task.isCancelled, "the notice ended this wait")
        }])
        XCTAssertEqual(session.count, 1)
        XCTAssertNotNil(session.markedMarkdown)
    }

    func testANoticeAndAPollDuringADocumentClearCannotPutItsMarkBack() async throws {
        let store = temporaryStore()
        let text = "One alpha two."
        let document = "notes.md"
        try store.save(LampWritingReview(writingID: "w", document: document)
            .markingAssistantChange(from: "One two.", to: text))
        let work = LampWritingReviewWork()
        let place = work.reserve()
        defer { place.giveUp() }
        var write: LampWritingReviewSession.Write?
        var sent: [String?] = []
        var writes = 0
        let pressed = marking("alpha", in: text)
        let session = await follow(
            "w", text, document: document, store: store, work: work, onWrite: { writes += 1 },
            betweenPolls: [{ session in
                XCTAssertEqual(session.count, 1)
                XCTAssertNotNil(session.markedMarkdown)
                session.onMarksChanged = { marked, _ in sent.append(marked) }
                write = session.clear(markedMarkdown: pressed, pageText: text, answersPage: true, wholeBlock: true)
                // A fresh record of the same words would put the mark back
                // if the notice read and drew it independently of the poll.
                try store.save(LampWritingReview(writingID: "w", document: document)
                    .markingAssistantChange(from: "One two.", to: text))
                let url = try store.url(writingID: "w", document: document)
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: url.path
                )
                NotificationCenter.default.post(name: .writingReviewsDidChange, object: nil)
                XCTAssertTrue(Task.isCancelled)
            }, { _ in
                XCTAssertTrue(sent.isEmpty)
                // Release one ordinary interval as well.
            }, { session in
                XCTAssertTrue(sent.isEmpty)
                XCTAssertEqual(writes, 0)
                place.giveUp()
                await self.finish(write, in: session)
                XCTAssertEqual(writes, 1)
                XCTAssertTrue(Task.isCancelled, "the document write posts a notice for the Files list")
            }]
        )
        XCTAssertEqual(sent, [nil])
        XCTAssertEqual(session.count, 0)
    }

    func testClearsAndRestoresHoldOnlyThisEditorsTexts() async throws {
        let store = temporaryStore()
        let texts = LampWritingReviewTexts()
        let place = LampWritingReviewPlace(writingID: "w")
        let other = "Another editor's draft."
        let text = "One alpha two.\n\nClosing."
        let page = text + " More."
        let pressed = page + " Still more."
        try store.save(LampWritingReview(writingID: "w").markingAssistantChange(from: "One two.\n\nClosing.", to: text))
        let peer = await follow("w", other, store: store, texts: texts)
        let session = await follow("w", text, store: store, texts: texts)
        XCTAssertEqual(session.engine.texts, [text])
        await finish(session.clear(markedMarkdown: marking("More.", in: page), pageText: page, answersPage: true),
                     in: session)
        XCTAssertEqual(session.engine.texts, [text, page])
        session.applyRestore = { _, expected in
            XCTAssertEqual(expected, pressed)
            return nil
        }
        let id = try XCTUnwrap(session.markedChanges.first??.id)
        let restore = try XCTUnwrap(session.restore(changeID: id, pageText: pressed))
        XCTAssertEqual(session.engine.texts, [text, page, pressed])
        XCTAssertEqual(texts.known(for: place), [other, text, page, pressed])
        await restore.value
        await session.engine.settled()
        XCTAssertEqual(session.restoreRefusal, WritingRestoreRefusal.moved)
        XCTAssertEqual(peer.engine.texts, [other])
        // The refusal's settle remembers the editor's text again.
        XCTAssertEqual(Set(session.engine.texts), [text, page, pressed])
        XCTAssertEqual(Set(texts.known(for: place)), [other, text, page, pressed])
    }

    /// The page takes a ✓'s marks off as it's pressed. Answer even if the
    /// record didn't change or the clear placed nowhere.
    func testAClearFromThePageIsAlwaysAnsweredWithTheMarks() async throws {
        let store = temporaryStore()
        let saved = "# Title\n\nOpening. The shepherd calls his own sheep by name."
        try store.save(LampWritingReview(writingID: "w").markingAssistantChange(from: "# Title\n\nOpening.", to: saved))
        let session = await follow("w", saved, store: store)
        XCTAssertEqual(session.count, 1)
        let drawn = try XCTUnwrap(session.markedMarkdown)
        var sent: [String?] = []
        session.onMarksChanged = { marked, _ in sent.append(marked) }

        // The heading holds no marks.
        await finish(session.clear(markedMarkdown: marking("# Title", in: saved), answersPage: true), in: session)
        XCTAssertEqual(sent, [drawn])
        XCTAssertEqual(session.count, 1)

        let elsewhere = marking("Other", in: "Other text")
        XCTAssertNil(session.clear(markedMarkdown: elsewhere, answersPage: true))
        await session.engine.drawn()
        XCTAssertEqual(sent, [drawn, drawn])

        // Typing can overtake the answer, but cannot swallow it.
        sent.removeAll()
        session.clear(markedMarkdown: elsewhere, answersPage: true)
        let held = saved + " Amen."
        session.textChanged(held)
        await session.engine.settled()
        XCTAssertFalse(sent.isEmpty)

        // The clear uses the page's newer words. The answer uses the
        // editor's last report, as on the Mac.
        sent.removeAll()
        let ahead = held + " More words."
        await finish(session.clear(markedMarkdown: marking("# Title", in: ahead), pageText: ahead, answersPage: true),
                     in: session)
        XCTAssertEqual(sent, [drawn + " Amen."])
        XCTAssertEqual(session.engine.text, held)
    }

    func testASelectionsNoOpSendsNothing() async throws {
        let store = temporaryStore()
        let text = "One alpha two.\n\nClosing."
        try store.save(LampWritingReview(writingID: "w").markingAssistantChange(from: "One two.\n\nClosing.", to: text))
        let session = await follow("w", text, store: store)
        XCTAssertEqual(session.count, 1)
        var sent = 0
        session.onMarksChanged = { _, _ in sent += 1 }
        await finish(session.clear(markedMarkdown: marking("Closing.", in: text), pageText: text), in: session)
        XCTAssertNil(session.clear(markedMarkdown: marking("Other", in: "Other text")))
        await session.engine.drawn()
        XCTAssertEqual(session.count, 1)
        XCTAssertEqual(sent, 0)
    }

    func testTypingPublishesTheCountButOnlyDeliveriesChangeThePage() async throws {
        let store = temporaryStore()
        let old = "One two."
        let text = "One alpha two."
        try store.save(LampWritingReview(writingID: "w").markingAssistantChange(from: old, to: text))
        let session = await follow("w", text, store: store)
        XCTAssertEqual(session.count, 1)
        let drawn = try XCTUnwrap(session.markedMarkdown)
        let changes = session.markedChanges
        XCTAssertNotNil(changes.first ?? nil)
        var sent: [String?] = []
        session.onMarksChanged = { marked, _ in sent.append(marked) }
        session.marksPartlyDrawn(unshown: 1)
        session.textChanged(old)
        await session.engine.settled()
        XCTAssertEqual(session.count, 0)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(session.markedMarkdown, drawn)
        XCTAssertEqual(session.markedChanges, changes)
        XCTAssertTrue(session.canRestore)
        XCTAssertEqual(session.unshownMarks, 1)

        session.refreshMarks()
        await session.engine.settled()
        XCTAssertEqual(sent, [nil])
        XCTAssertNil(session.markedMarkdown)
        XCTAssertTrue(session.markedChanges.isEmpty)
        XCTAssertFalse(session.canRestore)
        XCTAssertEqual(session.unshownMarks, 0)
    }

    /// The footnote's ✓ reaches over its label and opening emphasis.
    /// The same range as a selection leaves part of the mark.
    func testAFootnotesCheckClearsItsLabelAndOpeningEmphasis() async throws {
        let store = temporaryStore()
        let saved = "Body here.\n\n[^1]: **Note** on it."
        let line = (saved as NSString).range(of: "[^1]: **Note** on it.")
        let pressed = marking("Note** on it.", in: saved)

        func marksLeftOnTheLine(wholeBlock: Bool) async throws -> [NSRange] {
            let id = UUID().uuidString
            try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: "Body here.", to: saved))
            let session = await follow(id, saved, store: store)
            XCTAssertEqual(session.count, 1)
            var answers = 0
            session.onMarksChanged = { _, _ in answers += 1 }
            await finish(session.clear(markedMarkdown: pressed, pageText: saved, answersPage: true, wholeBlock: wholeBlock),
                         in: session)
            XCTAssertEqual(answers, 1)
            return try store.review(writingID: id).highlightedRanges(in: saved)
                .filter { NSIntersectionRange($0, line).length > 0 }
        }

        let afterCheck = try await marksLeftOnTheLine(wholeBlock: true)
        XCTAssertEqual(afterCheck, [], "the footnote's ✓ leaves nothing on its line")
        let afterSelection = try await marksLeftOnTheLine(wholeBlock: false)
        XCTAssertFalse(afterSelection.isEmpty, "a selection doesn't reach over the label")
    }

    func testAnEmptyChangeIDIsIgnoredWithoutARefusal() async throws {
        let store = temporaryStore()
        let text = "One alpha two."
        try store.save(LampWritingReview(writingID: "w").markingAssistantChange(from: "One two.", to: text))
        let session = await follow("w", text, store: store)
        XCTAssertTrue(session.canRestore)
        session.applyRestore = { _, _ in
            XCTFail("No marks were named")
            return nil
        }
        for id in ["", "not-a-uuid"] {
            let restore = session.restore(changeID: id, pageText: text)
            XCTAssertNil(restore)
            await restore?.value
            XCTAssertNil(session.restoreRefusal)
        }
    }

    /// A restore pressed on the page: the text with the old wording back is
    /// handed to the page, worked out in the page's own text, and once a save
    /// of the text the page took commits, the mark is retired and what it
    /// held recorded.
    func testARestoreGoesThroughThePageAndIsRecorded() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let old = "One two."
        let saved = "One alpha two."
        try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: old, to: saved))

        let session = await follow(id, saved)
        var handed: [(String, String)] = []
        session.applyRestore = { text, expected in
            handed.append((text, expected))
            return text
        }
        session.saveRestored = {
            await WritingRestoreObligations.shared.settle(writingID: id, saved: old)
            return true
        }
        XCTAssertTrue(session.canRestore)
        XCTAssertEqual(session.markedChanges.compactMap { $0?.before }, [""], "what comes back is nothing: the words were put in")
        XCTAssertEqual(session.markedChanges.compactMap { $0?.now.trimmingCharacters(in: .whitespaces) }, ["alpha"])
        let changeID = try XCTUnwrap(session.markedChanges.first??.id)

        let restore = try XCTUnwrap(session.restore(changeID: changeID, pageText: saved))
        await restore.value
        await WritingReviewMarks.work.drained()

        XCTAssertEqual(handed.map(\.0), [old], "the page is handed the text as it was, spaces and all")
        XCTAssertEqual(handed.map(\.1), [saved], "to take only if it still holds what the press was made in")
        let review = try store.review(writingID: id)
        XCTAssertTrue(review.marks.isEmpty)
        XCTAssertEqual(review.restorations.map(\.restored), [""])
        XCTAssertEqual(review.restorations.map { $0.discarded.trimmingCharacters(in: .whitespaces) }, ["alpha"])
        XCTAssertNil(session.restoreRefusal)
        XCTAssertFalse(session.restoreUnsaved)
    }

    /// Only a save of a text holding the restore records it: one that took
    /// the text before it (already in flight when it was made) doesn't, and
    /// the restore waits, owed, for one that does.
    func testARestoreIsRecordedOnlyByASaveHoldingIt() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let old = "Begin here. One two. End there."
        let saved = "Begin here. One alpha two. End there."
        try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: old, to: saved))

        let session = await follow(id, saved)
        var restored: String?
        session.applyRestore = { text, _ in
            restored = text
            return text
        }
        session.saveRestored = {
            // The save in flight, of the text before the restore, the
            // writer's text by then holding it.
            await WritingRestoreObligations.shared.settle(writingID: id, saved: saved, current: restored)
            return true
        }
        let change = try XCTUnwrap(session.markedChanges.first??.id)
        let restore = try XCTUnwrap(session.restore(changeID: change, pageText: saved))
        await restore.value
        await WritingReviewMarks.work.drained()
        XCTAssertTrue(try store.review(writingID: id).restorations.isEmpty, "not by a save without it")

        // A later save, with the writer's typing beside the restored words.
        await WritingRestoreObligations.shared.settle(writingID: id, saved: old.replacingOccurrences(of: "End", with: "The end"))
        await WritingReviewMarks.work.drained()
        let review = try store.review(writingID: id)
        XCTAssertEqual(review.restorations.count, 1)
        XCTAssertTrue(review.marks.isEmpty)

        // Settled once: another save records nothing more.
        await WritingRestoreObligations.shared.settle(writingID: id, saved: old)
        await WritingReviewMarks.work.drained()
        XCTAssertEqual(try store.review(writingID: id).restorations.count, 1)
    }

    /// A restore that can't be saved stays made, isn't put back, and the
    /// writer is told it isn't recorded yet; the next save holding it
    /// records it.
    func testARestoreNotSavedIsSaidAndStaysOwed() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let old = "One two."
        let saved = "One alpha two."
        try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: old, to: saved))

        let session = await follow(id, saved)
        var handed: [String] = []
        session.applyRestore = { text, _ in
            handed.append(text)
            return text
        }
        session.saveRestored = { false }
        let change = try XCTUnwrap(session.markedChanges.first??.id)
        let restore = try XCTUnwrap(session.restore(changeID: change, pageText: saved))
        await restore.value
        XCTAssertTrue(session.restoreUnsaved)
        XCTAssertEqual(handed, [old], "handed once, and never handed back")
        await WritingReviewMarks.work.drained()
        XCTAssertTrue(try store.review(writingID: id).restorations.isEmpty)

        await WritingRestoreObligations.shared.settle(writingID: id, saved: old)
        await WritingReviewMarks.work.drained()
        XCTAssertEqual(try store.review(writingID: id).restorations.map(\.restored), [""])
    }

    func testAPassageClearWhileThePageAppliesARestoreLeavesItsUnreadWordsCleared() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        defer { try? store.remove(writingID: id) }
        let first = "One alpha two."
        let saved = "One beta two."
        try store.save(LampWritingReview(writingID: id)
            .markingAssistantChange(from: "One two.", to: first)
            .markingAssistantChange(from: first, to: saved))

        let session = await follow(id, saved)
        let pressed = marking("beta", in: saved)
        session.applyRestore = { [unowned session] restored, _ in
            XCTAssertEqual(restored, first)
            // The ✓ lands before the page answers and the restore is owed.
            await self.finish(session.clear(
                markedMarkdown: pressed, pageText: saved, answersPage: true, wholeBlock: true
            ), in: session)
            XCTAssertEqual(session.count, 0)
            return restored
        }
        session.saveRestored = {
            await WritingRestoreObligations.shared.settle(writingID: id, saved: first)
            return true
        }
        let change = try XCTUnwrap(session.markedChanges.first??.id)
        let restore = try XCTUnwrap(session.restore(changeID: change, pageText: saved))
        await restore.value
        await WritingReviewMarks.work.drained()
        let review = try store.review(writingID: id)
        XCTAssertEqual(review.restorations.count, 1)
        XCTAssertTrue(review.marks.isEmpty)
    }

    /// Prose can be cleared while the restore still holds its place in
    /// line. Recording the restore must leave the words it put back clear.
    func testAClearDuringARestoresSaveLeavesItsUnreadWordsCleared() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        // Changed twice, unread between: putting back the second change's
        // wording puts back the first's, still to be read, and marks it.
        let first = "One alpha two."
        let saved = "One beta two."
        let marked = LampWritingReview(writingID: id)
            .markingAssistantChange(from: "One two.", to: first)
            .markingAssistantChange(from: first, to: saved)
        let range = try XCTUnwrap(marked.highlightedRanges(in: saved).first)
        let plan = try XCTUnwrap(marked.restorePlan(for: range, in: saved))
        XCTAssertEqual(plan.edits.map(\.unread), [true], "what it puts back is still to be read")
        let old = plan.applied(to: saved)
        XCTAssertFalse(marked.restoringWording(plan, from: saved, to: old).marks.isEmpty, "and is marked again")
        try store.save(marked)

        let session = await follow(id, saved)
        session.applyRestore = { text, _ in text }
        session.saveRestored = { [unowned session] in
            let written = await session.clearAll()?.value
            XCTAssertEqual(written, true)
            await session.engine.drawn()
            XCTAssertEqual(session.count, 0)
            await WritingRestoreObligations.shared.settle(writingID: id, saved: old)
            return true
        }
        let change = try XCTUnwrap(session.markedChanges.first??.id)
        let restore = try XCTUnwrap(session.restore(changeID: change, pageText: saved))
        await restore.value
        // The clear already landed. Wait for the restore's record.
        await WritingReviewMarks.work.drained()
        let review = try store.review(writingID: id)
        XCTAssertEqual(review.restorations.count, 1)
        XCTAssertTrue(review.marks.isEmpty)
        XCTAssertFalse(session.restoreUnsaved)
    }

    /// A restore whose save failed, recorded by a later save after every
    /// mark was cleared meanwhile, leaves the unread words it put back
    /// cleared too.
    func testARestoreRecordedAfterAClearAllLeavesItCleared() async throws {
        let review = try await recordingAfterClear { session, _ in session.clearAll() }
        XCTAssertTrue(review.marks.isEmpty)
    }

    func testAPassageClearWhileARestoreIsOwedLeavesItsUnreadWordsCleared() async throws {
        let review = try await recordingAfterClear { session, text in
            session.clear(markedMarkdown: self.marking("beta", in: text), pageText: text, answersPage: true)
        }
        XCTAssertTrue(review.marks.isEmpty)
    }

    func testADocumentClearLeavesTheProseRestoreOwedAndUnread() async throws {
        let review = try await recordingAfterClear(document: "notes.md") { session, _ in session.clearAll() }
        XCTAssertEqual(review.located(in: "One alpha two.").count, 1)
    }

    private func recordingAfterClear(
        document: String? = nil, clear: (WritingReviewSession, String) -> LampWritingReviewSession.Write?
    ) async throws -> LampWritingReview {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        defer {
            try? store.remove(writingID: id)
            if let document { try? store.remove(writingID: id, document: document) }
        }
        let first = "One alpha two."
        let saved = "One beta two."
        try store.save(LampWritingReview(writingID: id)
            .markingAssistantChange(from: "One two.", to: first)
            .markingAssistantChange(from: first, to: saved))

        let session = await follow(id, saved)
        session.applyRestore = { text, _ in text }
        session.saveRestored = { false }
        let change = try XCTUnwrap(session.markedChanges.first??.id)
        let restore = try XCTUnwrap(session.restore(changeID: change, pageText: saved))
        await restore.value
        XCTAssertTrue(session.restoreUnsaved)
        let clearing: WritingReviewSession
        if let document {
            try store.save(LampWritingReview(writingID: id, document: document)
                .markingAssistantChange(from: first, to: saved))
            clearing = await follow(id, saved, document: document)
        } else {
            clearing = session
        }
        XCTAssertEqual(clearing.count, 1)
        await finish(clear(clearing, saved), in: clearing)
        XCTAssertEqual(clearing.count, 0)

        await WritingRestoreObligations.shared.settle(writingID: id, saved: first)
        await WritingReviewMarks.work.drained()
        let review = try store.review(writingID: id)
        XCTAssertEqual(review.restorations.count, 1)
        return review
    }

    /// A save whose writer's text isn't known takes nothing as undone.
    func testASettleWithoutTheWritersTextDropsNothing() async throws {
        let id = "review-session-\(UUID().uuidString)"
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let saved = "Begin here. One alpha two. End there."
        let review = LampWritingReview(writingID: id).markingAssistantChange(from: "Begin here. One two. End there.", to: saved)
        let plan = try XCTUnwrap(review.restorePlan(for: try XCTUnwrap(review.highlightedRanges(in: saved).first), in: saved))
        let owed = WritingRestoreObligations.shared.owe(
            plan, from: saved, to: plan.applied(to: saved), carryingFrom: [], in: nil, for: id
        )
        await WritingRestoreObligations.shared.settle(writingID: id, saved: saved)
        XCTAssertTrue(WritingRestoreObligations.shared.isOwed(owed, for: id))
    }

    /// A restore the writer undid before any save held it, and that their
    /// text no longer holds either, is owed no longer: nothing recorded.
    func testARestoreUndoneBeforeItsSaveIsOwedNoLonger() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let old = "Begin here. One two. End there."
        let saved = "Begin here. One alpha two. End there."
        let review = LampWritingReview(writingID: id).markingAssistantChange(from: old, to: saved)
        try store.save(review)
        let plan = try XCTUnwrap(review.restorePlan(for: try XCTUnwrap(review.highlightedRanges(in: saved).first), in: saved))
        let owed = WritingRestoreObligations.shared.owe(
            plan, from: saved, to: plan.applied(to: saved), carryingFrom: [], in: nil, for: id
        )
        // Saved, and still the writer's text, as it was before the restore.
        await WritingRestoreObligations.shared.settle(writingID: id, saved: saved, current: saved)
        await WritingReviewMarks.work.drained()
        XCTAssertFalse(WritingRestoreObligations.shared.isOwed(owed, for: id))
        XCTAssertTrue(try store.review(writingID: id).restorations.isEmpty)
    }

    /// The same marks restored again while the first is still owed (undone
    /// and made again) are owed once.
    func testARestoreMadeAgainIsOwedOnce() throws {
        let old = "One two."
        let text = "One alpha two."
        let review = LampWritingReview(writingID: "w").markingAssistantChange(from: old, to: text)
        let range = try XCTUnwrap(review.highlightedRanges(in: text).first)
        let plan = try XCTUnwrap(review.restorePlan(for: range, in: text))
        let id = "owed-\(UUID().uuidString)"
        let obligations = WritingRestoreObligations.shared
        let first = obligations.owe(plan, from: text, to: old, carryingFrom: [], in: nil, for: id)
        let second = obligations.owe(plan, from: text, to: old, carryingFrom: [], in: nil, for: id)
        XCTAssertFalse(obligations.isOwed(first, for: id))
        XCTAssertTrue(obligations.isOwed(second, for: id))

        // One that put back another passage too stays owed for it.
        let both = "Alpha uno here. Beta dos there."
        let two = LampWritingReview(writingID: "w").markingAssistantChange(from: "Alpha one here. Beta two there.", to: both)
        let whole = try XCTUnwrap(two.restorePlan(for: NSRange(location: 0, length: (both as NSString).length), in: both))
        XCTAssertEqual(whole.marks.count, 2)
        let alpha = try XCTUnwrap(two.restorePlan(for: try XCTUnwrap(two.highlightedRanges(in: both).first), in: both))
        let wide = obligations.owe(whole, from: both, to: whole.applied(to: both), carryingFrom: [], in: nil, for: id)
        let narrow = obligations.owe(alpha, from: both, to: alpha.applied(to: both), carryingFrom: [], in: nil, for: id)
        XCTAssertTrue(obligations.isOwed(wide, for: id))
        XCTAssertTrue(obligations.isOwed(narrow, for: id))
    }

    /// One restore at a time: a second press while the first is still with
    /// the page does nothing.
    func testASecondRestoreWaitsForTheFirst() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let old = "Alpha one here. Beta two there."
        let saved = "Alpha uno here. Beta dos there."
        try store.save(LampWritingReview(writingID: id).markingAssistantChange(from: old, to: saved))

        let session = await follow(id, saved)
        var handed = 0
        let ids = session.markedChanges.compactMap { $0?.id }
        guard ids.count == 2 else { return XCTFail("Expected two changes") }
        session.applyRestore = { [unowned session] _, _ in
            handed += 1
            if handed == 1 {
                XCTAssertNil(session.restore(changeID: ids[1], pageText: saved))
            }
            return nil
        }
        let first = try XCTUnwrap(session.restore(changeID: ids[0], pageText: saved))
        await first.value
        await session.engine.settled()
        XCTAssertEqual(handed, 1)
        XCTAssertEqual(session.restoreRefusal, WritingRestoreRefusal.moved)

        // Answered: the next press goes through.
        let second = try XCTUnwrap(session.restore(changeID: ids[1], pageText: saved))
        await second.value
        await session.engine.settled()
        XCTAssertEqual(handed, 2)
    }

    /// A page that has moved on refuses the text, and nothing is recorded.
    func testARestoreThePageRefusesChangesNothing() async throws {
        let id = "review-session-\(UUID().uuidString)"
        let store = LibrarySyncPass.reviewStore
        addTeardownBlock { try? LibrarySyncPass.reviewStore.remove(writingID: id) }
        let saved = "One alpha two."
        let stored = LampWritingReview(writingID: id).markingAssistantChange(from: "One two.", to: saved)
        try store.save(stored)

        let session = await follow(id, saved)
        var handed = false
        session.applyRestore = { _, _ in
            handed = true
            return nil
        }
        let restore = try XCTUnwrap(session.restore(markedMarkdown: marking("alpha", in: saved), pageText: saved))
        await restore.value
        await session.engine.settled()
        XCTAssertTrue(handed)
        await WritingReviewMarks.work.drained()

        XCTAssertEqual(session.restoreRefusal, WritingRestoreRefusal.moved)
        XCTAssertEqual(try store.review(writingID: id), stored)
    }

    /// Only the marks a restore puts back change in the file: another mark,
    /// and its wording, stay exactly as they were, for the save after to
    /// carry.
    func testARestoreChangesOnlyTheMarksItPutsBack() throws {
        let old = "Alpha one here. Beta two there."
        let text = "Alpha uno here. Beta dos there."
        let stored = LampWritingReview(writingID: "w").markingAssistantChange(from: old, to: text)
        let ranges = stored.highlightedRanges(in: text)
        XCTAssertEqual(ranges.count, 2)
        let plan = try XCTUnwrap(stored.restorePlan(for: ranges[0], in: text))
        let restored = plan.applied(to: text)
        XCTAssertEqual(restored, "Alpha one here. Beta dos there.")

        let result = stored.restoringWording(plan, from: text, to: restored, carryingFrom: [text])
        let other = stored.marks.filter { !plan.marks.contains($0.id) }
        XCTAssertEqual(other.count, 1)
        XCTAssertEqual(result.marks, other, "the other mark is left as it was")
        XCTAssertEqual(Set(result.wordings.map(\.markID)), Set(other.map(\.id)))
        XCTAssertEqual(result.retired.map(\.id), plan.marks)
        XCTAssertEqual(result.restorations.map(\.restored), ["one"])
        XCTAssertEqual(result.drawing(in: restored).changes.map { $0?.before }, ["two"])
    }

    /// A change is offered by the marks it puts back, and one whose words
    /// have moved says so; a press by id restores only those marks, though
    /// the passage beside it is offered too.
    func testChangesNameTheirMarksAndSayWhenTheyCantBePutBack() throws {
        let old = "Alpha one here. Beta two there."
        let text = "Alpha uno here. Beta dos there."
        let review = LampWritingReview(writingID: "w").markingAssistantChange(from: old, to: text)
        let changes = review.drawing(in: text).changes
        XCTAssertEqual(changes.map { $0?.before }, ["one", "two"])
        XCTAssertEqual(Set(changes.compactMap { $0?.id }).count, 2)
        for (change, mark) in zip(changes, review.located(in: text)) {
            XCTAssertEqual(change?.id, LampWritingReview.Change.id(of: [mark.id]))
        }

        // Typed into: the record kept its wording, so the writer is told.
        let before = "Begin. End."
        let inserted = "Begin. The shepherd calls his own sheep by name. End."
        let typed = "Begin. The shepherd calls his very own sheep by name. End."
        let carried = LampWritingReview(writingID: "w").markingAssistantChange(from: before, to: inserted)
            .carryingWriterEdit(from: inserted, to: typed)
        let after = carried.drawing(in: typed).changes
        XCTAssertFalse(after.isEmpty)
        XCTAssertTrue(after.allSatisfy { $0?.reason == "edited" && $0?.before == nil }, "\(after)")

        // Kept nowhere: nothing said.
        var unkept = review
        unkept.wordings = []
        XCTAssertEqual(unkept.drawing(in: text).changes, [nil, nil])
    }

    /// A point drawn just after a line's block syntax reaches back over it,
    /// where a change to the syntax alone is marked.
    func testAPointAfterBlockSyntaxTakesItIn() {
        let text = "Intro.\n## Title\nEnd."
        let at = (text as NSString).range(of: "Title").location
        XCTAssertEqual(LampWritingReviewMarkdown.takingInSyntax(NSRange(location: at, length: 0), of: text),
                       NSRange(location: at - 3, length: 3))
        let mid = (text as NSString).range(of: "itle")
        XCTAssertEqual(LampWritingReviewMarkdown.takingInSyntax(mid, of: text), mid, "not inside the words")
    }

    /// The selection's refusals say which no it is, in the Mac's words.    /// The selection's refusals say which no it is, in the Mac's words.
    func testARestoreRefusalSaysWhich() {
        let range = NSRange(location: 3, length: 0)
        XCTAssertEqual(WritingRestoreRefusal.text(for: .notExact, selecting: range), WritingRestoreRefusal.edited)
        XCTAssertEqual(WritingRestoreRefusal.text(for: .notKept, selecting: range), WritingRestoreRefusal.notKept)
        XCTAssertEqual(WritingRestoreRefusal.text(for: .nothingTouched, selecting: range), WritingRestoreRefusal.caretOutside)
        XCTAssertEqual(
            WritingRestoreRefusal.text(for: .nothingTouched, selecting: NSRange(location: 0, length: 4)),
            WritingRestoreRefusal.nothingSelected
        )
    }
}

final class WritingDocumentTextTests: XCTestCase {
    /// Read back through a store, as the sheet reads one.
    private func document(_ name: String, _ text: String) throws -> WritingDocument {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = LampWritingDocumentStore(rootURL: root)
        let id = UUID().uuidString
        XCTAssertTrue(try store.write(Data(text.utf8), writingID: id, name: name, replacing: nil))
        return try XCTUnwrap(store.documents(writingID: id).first)
    }


    /// A plain-text file is drawn as it's written, and an address written
    /// out in it can be tapped, a mark on part of it being the mark's.
    func testPlainTextIsDrawnAsWrittenWithItsAddressesTappable() throws {
        let plain = "# kept\n- as typed"
        let file = try document("sources.txt", plain)
        XCTAssertFalse(WritingDocumentText.isMarkdown(file.name))
        XCTAssertEqual(WritingDocumentText.plain(try XCTUnwrap(file.text), fontSize: 18).string, plain)

        let (start, end) = (LampWritingReview.markStart, LampWritingReview.markEnd)
        let marked = LampWritingReviewMarkdown.numbered("See https://example.com/\(start)new\(end) or https://plain.example.")
        let drawn = WritingDocumentText.linkingAddresses(
            WritingDocumentText.drawingMarks(WritingDocumentText.plain(marked, fontSize: 18), first: 0, open: nil).text
        )
        let string = drawn.string as NSString
        func link(_ words: String) -> URL? { drawn.attribute(.link, at: string.range(of: words).location, effectiveRange: nil) as? URL }
        XCTAssertNil(link("https://example.com/"), "cut by a mark: words, not a link to part of it")
        XCTAssertEqual(link("new"), WritingDocumentText.markLink(0))
        XCTAssertEqual(link("https://plain.example"), URL(string: "https://plain.example"))
    }
}

@MainActor
final class WritingDocumentMarksTests: XCTestCase {
    private func newWriting() -> String {
        let id = "doc-marks-\(UUID().uuidString)"
        let store = LibrarySyncPass.documentStore
        let reviews = LibrarySyncPass.reviewStore
        addTeardownBlock {
            try? FileManager.default.removeItem(at: store.folderURL(writingID: id))
            try? reviews.remove(writingID: id, document: "outline.md")
        }
        return id
    }

    func testSignedSaveAndKeptCopyKeepTheOriginalSignature() async throws {
        let id = newWriting()
        let store = LibrarySyncPass.documentStore
        let name = "outline.md"
        let signature = Data([0xEF, 0xBB, 0xBF])
        let original = signature + Data("Outline.".utf8)
        XCTAssertTrue(try store.write(original, writingID: id, name: name, replacing: nil))
        let files = await WritingDocuments.load(writingID: id)
        let file = try XCTUnwrap(files.first)
        let source = try XCTUnwrap(file.contents.decoded)
        XCTAssertEqual(source.text, "Outline.")
        let saved = try await WritingDocuments.save("Outline, more.", writingID: id, name: name, opened: file.contents)
        let url = try store.url(writingID: id, name: name)
        XCTAssertEqual(saved?.decoded?.text, "Outline, more.")
        XCTAssertEqual(saved?.bytes, signature + Data("Outline, more.".utf8))
        XCTAssertEqual(saved?.bytes, try Data(contentsOf: url))

        // A different, unsigned version is now at the old name.
        XCTAssertTrue(try store.write(Data("Theirs.".utf8), writingID: id, name: name, replacing: saved?.bytes))
        let copy = try await WritingDocuments.saveAsCopy("Mine.", writingID: id, of: name, source: source)
        XCTAssertEqual(try Data(contentsOf: store.url(writingID: id, name: copy)), signature + Data("Mine.".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("Theirs.".utf8))
    }

    func testLiteralLeadingMarkReopensOnPhoneAndMac() async throws {
        let id = newWriting()
        let store = LibrarySyncPass.documentStore
        let name = "outline.md"
        let text = "\u{FEFF}Notes."
        let saved = try await WritingDocuments.save(text, writingID: id, name: name, opened: nil)
        let file = try XCTUnwrap(store.documents(writingID: id).first)
        XCTAssertEqual(file.data, Data("\u{FEFF}\u{FEFF}Notes.".utf8))
        XCTAssertEqual(saved?.bytes, file.data)
        XCTAssertEqual(file.text, text)
        let snapshot = try LampWorkspaceTextFileStore.openableSnapshot(
            at: store.url(writingID: id, name: name), in: store.folderURL(writingID: id)
        )
        XCTAssertEqual(snapshot.contents, text)
    }

    func testRefusingNonTextOrNullInAnEditLeavesExactlyTheOpenedBytes() async throws {
        let store = LibrarySyncPass.documentStore
        let name = "outline.md"
        let cases: [(Data, String, CocoaError.Code)] = [
            (Data([0xFF, 0x41]), "Edit.", .fileReadInapplicableStringEncoding),
            (Data("A\0B".utf8), "Edit.", .fileReadInapplicableStringEncoding),
            (Data("Notes.".utf8), "New\0notes.", .fileWriteInapplicableStringEncoding),
        ]
        for (bytes, edit, code) in cases {
            let id = newWriting()
            XCTAssertTrue(try store.write(bytes, writingID: id, name: name, replacing: nil))
            let opened = WritingDocumentContents(bytes)
            do {
                _ = try await WritingDocuments.save(edit, writingID: id, name: name, opened: opened)
                XCTFail("Expected a refusal for \(bytes) and \(edit.debugDescription)")
            } catch {
                XCTAssertEqual((error as? CocoaError)?.code, code)
            }
            let file = try XCTUnwrap(store.documents(writingID: id).first)
            XCTAssertEqual(file.data, bytes)
            XCTAssertEqual(file.text, code == .fileReadInapplicableStringEncoding ? nil : "Notes.")

            guard code == .fileReadInapplicableStringEncoding else { continue }
            // A valid restore plan for the earlier text must not overwrite a non-text copy.
            let reviews = LibrarySyncPass.reviewStore
            let base = "One new word."
            let review = LampWritingReview(writingID: id, document: name)
                .markingAssistantChange(from: "One old word.", to: base)
            try reviews.save(review)
            let before = try reviews.review(writingID: id, document: name)
            let range = try XCTUnwrap(before.highlightedRanges(in: base).first)
            let plan = try XCTUnwrap(before.restorePlan(for: range, in: base))
            do {
                _ = try await WritingDocuments.saveRestored(
                    plan.applied(to: base), writingID: id, name: name, opened: opened,
                    plan: plan, base: base, known: [base]
                )
                XCTFail("Expected restore over non-text bytes to throw")
            } catch {
                XCTAssertEqual((error as? CocoaError)?.code, .fileReadInapplicableStringEncoding)
            }
            XCTAssertEqual(try Data(contentsOf: store.url(writingID: id, name: name)), bytes)
            XCTAssertEqual(try reviews.review(writingID: id, document: name), before)
        }
    }

    func testSignedReviewUsesTheMacsOffsetsAndCarriesToTheSavedText() async throws {
        let id = newWriting()
        let name = "outline.md"
        let store = LibrarySyncPass.documentStore
        let reviews = LibrarySyncPass.reviewStore
        let bytes = Data("\u{FEFF}📖 One new word.".utf8)
        XCTAssertTrue(try store.write(bytes, writingID: id, name: name, replacing: nil))
        let url = try store.url(writingID: id, name: name)
        let mac = try LampWorkspaceTextFileStore.openableSnapshot(at: url, in: store.folderURL(writingID: id)).contents
        let review = LampWritingReview(writingID: id, document: name)
            .markingAssistantChange(from: "📖 One old word.", to: mac)
        try reviews.save(review)
        let files = await WritingDocuments.load(writingID: id)
        let opened = try XCTUnwrap(files.first?.contents)
        let text = try XCTUnwrap(opened.decoded?.text)
        let known = WritingReviewTexts.shared.known(for: id, document: name)
        XCTAssertEqual(known, [mac])
        let piece = try XCTUnwrap(review.marks.first?.pieces.first)
        XCTAssertEqual(piece.anchoredIn, LampWritingReview.digest(of: text))
        let marks = try XCTUnwrap(WritingDocumentMarks.load(writingID: id, document: name, text: text, known: known))
        XCTAssertEqual(marks.ranges, review.drawing(in: mac).ranges)
        XCTAssertEqual(marks.ranges, [(mac as NSString).range(of: "new")])

        let edited = "First. " + text
        let saved = try await WritingDocuments.save(edited, writingID: id, name: name, opened: opened)
        XCTAssertEqual(saved?.bytes, LampWritingDocumentText.signature + Data(edited.utf8))
        XCTAssertEqual(saved?.bytes, try Data(contentsOf: url))
        let carried = try reviews.review(writingID: id, document: name)
        let moved = try XCTUnwrap(carried.marks.first?.pieces.first)
        XCTAssertEqual(moved.anchoredIn, LampWritingReview.digest(of: edited))
        XCTAssertEqual(moved.hint, (edited as NSString).range(of: "new").location)
    }

    func testViewOnlyPageNeverHoldsAnEdit() async throws {
        let id = newWriting()
        let name = "outline.md"
        let bytes = Data([0xFF, 0x41])
        let store = LibrarySyncPass.documentStore
        XCTAssertTrue(try store.write(bytes, writingID: id, name: name, replacing: nil))
        let files = await WritingDocuments.load(writingID: id)
        let file = try XCTUnwrap(files.first)
        XCTAssertNil(file.contents.decoded)
        XCTAssertNil(WritingDocumentEditing(writingID: id, file: file))
        let session = WritingReviewSession()
        await session.follow(
            writingID: id, document: name, text: "", isShown: false, hasMarks: file.contents.editable(canEdit: true)
        )
        XCTAssertTrue(WritingReviewTexts.shared.known(for: id, document: name).isEmpty)
        for candidate in ["", LampWritingDocumentText.shown(bytes), "Typing"] {
            XCTAssertFalse(file.contents.isEdit(candidate, baseline: nil, canEdit: true))
        }

        let valid = WritingDocumentContents(Data("Notes.".utf8))
        XCTAssertFalse(valid.isEdit("Notes.", baseline: nil, canEdit: true))
        XCTAssertFalse(valid.isEdit("Notes", baseline: "Notes", canEdit: true))
        XCTAssertFalse(valid.isEdit("Typing", baseline: nil, canEdit: false))
        XCTAssertTrue(valid.isEdit("Typing", baseline: nil, canEdit: true))
    }

    func testOpenedBytesMatchDiskAfterSaveRestoreAndRollback() async throws {
        let writingID = "doc-marks-\(UUID().uuidString)"
        let name = "outline.md"
        let store = LibrarySyncPass.documentStore
        let reviews = LibrarySyncPass.reviewStore
        addTeardownBlock {
            try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID))
            try? reviews.remove(writingID: writingID, document: name)
        }
        let url = try store.url(writingID: writingID, name: name)
        let saved = try await WritingDocuments.save("\u{FEFF}One new word.", writingID: writingID, name: name, opened: nil)
        let opened = try XCTUnwrap(saved)
        XCTAssertEqual(opened.bytes, try Data(contentsOf: url))
        let refused = try await WritingDocuments.save("Other.", writingID: writingID, name: name, opened: nil)
        XCTAssertNil(refused)

        // The page has unsaved typing. If the review can't be recorded,
        // rollback must put back the opened bytes, not the page's text.
        let base = "One new word. More."
        let review = LampWritingReview(writingID: writingID, document: name)
            .markingAssistantChange(from: "One old word. More.", to: base)
        let range = try XCTUnwrap(review.highlightedRanges(in: base).first)
        let plan = try XCTUnwrap(review.restorePlan(for: range, in: base))
        let restored = plan.applied(to: base)
        try reviews.save(review)
        try Data([0xFF]).write(to: reviews.url(writingID: writingID, document: name))
        let failed = try? await WritingDocuments.saveRestored(
            restored, writingID: writingID, name: name, opened: opened, plan: plan, base: base, known: [base]
        )
        XCTAssertNil(failed)
        XCTAssertEqual(opened.bytes, try Data(contentsOf: url))

        try reviews.save(review)
        let written = try await WritingDocuments.saveRestored(
            restored, writingID: writingID, name: name, opened: opened, plan: plan, base: base, known: [base]
        )
        XCTAssertEqual(written?.decoded?.text, restored)
        XCTAssertEqual(written?.bytes, try Data(contentsOf: url))
        XCTAssertEqual(written?.bytes, LampWritingDocumentText.signature + Data(restored.utf8))
        XCTAssertNotEqual(written?.bytes, opened.bytes)
    }

    /// A document saved from the Files sheet carries its marks onto what was
    /// written: typed before the marked words, they're still marked, and
    /// found in the saved text as it is.
    func testASavedDocumentCarriesItsMarks() async throws {
        let writingID = "doc-marks-\(UUID().uuidString)"
        let store = LibrarySyncPass.documentStore
        addTeardownBlock {
            try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID))
            try? LibrarySyncPass.reviewStore.remove(writingID: writingID, document: "outline.md")
        }
        let old = "Outline."
        let body = "Outline, in three parts."
        XCTAssertTrue(try store.write(Data(body.utf8), writingID: writingID, name: "outline.md", replacing: nil))
        var review = LampWritingReview(writingID: writingID, document: "outline.md").markingAssistantChange(from: old, to: body)
        review.document = "outline.md"
        try LibrarySyncPass.reviewStore.save(review)
        XCTAssertEqual(review.located(in: body).count, 1)

        let typed = "First, a word. " + body
        let opened = WritingDocumentContents(Data(body.utf8))
        let saved = try await WritingDocuments.save(typed, writingID: writingID, name: "outline.md", opened: opened)
        XCTAssertEqual(saved?.bytes, Data(typed.utf8))

        let carried = try LibrarySyncPass.reviewStore.review(writingID: writingID, document: "outline.md")
        XCTAssertNotEqual(carried, review, "carried, not left anchored in the old text")
        let found = carried.highlightedRanges(in: typed).map { (typed as NSString).substring(with: $0) }
        XCTAssertEqual(found.map { $0.trimmingCharacters(in: .whitespaces) }, [", in three parts"].map { $0.trimmingCharacters(in: .whitespaces) })
        XCTAssertNil(try? LibrarySyncPass.reviewStore.review(writingID: writingID).marks.first, "the writing's own has none")
    }

    /// A document with no marks is written as ever, and no record is made.
    func testASavedDocumentWithoutMarksMakesNoRecord() async throws {
        let writingID = "doc-marks-\(UUID().uuidString)"
        let store = LibrarySyncPass.documentStore
        addTeardownBlock { try? FileManager.default.removeItem(at: store.folderURL(writingID: writingID)) }
        let saved = try await WritingDocuments.save("Notes.", writingID: writingID, name: "notes.md", opened: nil)
        XCTAssertEqual(saved?.bytes, Data("Notes.".utf8))
        let url = try LibrarySyncPass.reviewStore.url(writingID: writingID, document: "notes.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}

final class WritingDocumentMarkDrawingTests: XCTestCase {
    private let start = String(LampWritingReview.markStart)
    private let end = String(LampWritingReview.markEnd)
    private let point = String(LampWritingReview.markPoint)

    /// Marks drawn in a file: each passage tinted and a link to its place
    /// among the passages, a point drawn as a caret, the markers gone.
    func testMarksAreDrawnAndTheirMarkersGo() {
        let text = NSAttributedString(string: "One \(start)two\(end) three\(point) four.")
        let drawn = WritingDocumentText.drawingMarks(text, first: 3, open: nil)
        XCTAssertEqual(drawn.text.string, "One two three\(WritingDocumentText.pointGlyph) four.")
        XCTAssertEqual(drawn.next, 5)
        XCTAssertNil(drawn.open)
        let two = (drawn.text.string as NSString).range(of: "two")
        XCTAssertEqual(drawn.text.attribute(.link, at: two.location, effectiveRange: nil) as? URL, WritingDocumentText.markLink(3))
        let caret = (drawn.text.string as NSString).range(of: WritingDocumentText.pointGlyph)
        XCTAssertEqual(drawn.text.attribute(.link, at: caret.location, effectiveRange: nil) as? URL, WritingDocumentText.markLink(4))
        XCTAssertNil(drawn.text.attribute(.link, at: 0, effectiveRange: nil))
    }

}

final class TappedCharacterTests: XCTestCase {
    /// Two short paragraphs, wide apart: 20 points of line spacing and 30
    /// after the first paragraph, all of which TextKit 1 puts below the first
    /// paragraph's letters.
    private func layout() -> (NSLayoutManager, NSTextContainer, NSTextStorage) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 20
        style.paragraphSpacing = 30
        let storage = NSTextStorage(string: "Whence Matt\nReciprocal Kgs", attributes: [
            .font: UIFont.systemFont(ofSize: 17),
            .paragraphStyle: style,
        ])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)
        return (manager, container, storage)
    }

    func testATapJustOverALinesLettersTakesThatLine() {
        let (manager, container, storage) = layout()
        let second = (storage.string as NSString).range(of: "Kgs")
        let first = (storage.string as NSString).range(of: "Matt")
        let secondRect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: second, actualCharacterRange: nil), in: container)
        let firstLine = manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: first.location), effectiveRange: nil)
        let font = UIFont.systemFont(ofSize: 17)
        let secondGlyph = manager.glyphIndexForCharacter(at: second.location)
        let baseline = manager.lineFragmentRect(forGlyphAt: secondGlyph, effectiveRange: nil).minY
            + manager.location(forGlyphAt: secondGlyph).y
        // A few points over the second line's letters: still inside the
        // first line's fragment, under its spacing.
        let tap = CGPoint(x: secondRect.midX, y: baseline - font.ascender - 4)
        XCTAssertLessThan(tap.y, firstLine.maxY)
        let plain = manager.characterIndex(for: tap, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        XCTAssertLessThan(plain, second.location, "TextKit alone gives the line above")
        let tapped = manager.characterIndex(tappedAt: tap, in: container)
        XCTAssertTrue(NSLocationInRange(tapped, second), "\(tapped)")
    }

    func testATapOnALinesLettersKeepsThatLine() {
        let (manager, container, storage) = layout()
        let first = (storage.string as NSString).range(of: "Matt")
        let second = (storage.string as NSString).range(of: "Kgs")
        let firstRect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: first, actualCharacterRange: nil), in: container)
        let firstGlyph = manager.glyphIndexForCharacter(at: first.location)
        let baseline = manager.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil).minY
            + manager.location(forGlyphAt: firstGlyph).y
        // On the first line's letters, and just under them.
        for y in [baseline - 6, baseline + 3] {
            let tapped = manager.characterIndex(tappedAt: CGPoint(x: firstRect.midX, y: y), in: container)
            XCTAssertTrue(NSLocationInRange(tapped, first), "\(y): \(tapped)")
        }
        // Below the last line, which has no line after it.
        let secondRect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: second, actualCharacterRange: nil), in: container)
        let below = manager.characterIndex(tappedAt: CGPoint(x: secondRect.midX, y: secondRect.maxY + 40), in: container)
        XCTAssertTrue(NSLocationInRange(below, second), "\(below)")
    }

    /// The reader raises its verse numbers off the line's baseline; the
    /// letters after one are measured from their own, so a tap on a
    /// descender stays on its line at the tightest spacing.
    func testARaisedNumberDoesntLiftItsLine() {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        let body = UIFont.systemFont(ofSize: 24)
        let storage = NSTextStorage(string: "1 Holy God\n2 Next line", attributes: [.font: body, .paragraphStyle: style])
        storage.addAttributes([.font: UIFont.systemFont(ofSize: 14), .baselineOffset: 10], range: NSRange(location: 0, length: 1))
        storage.addAttributes([.font: UIFont.systemFont(ofSize: 14), .baselineOffset: 10], range: NSRange(location: 11, length: 1))
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)

        let y = (storage.string as NSString).range(of: "y")
        let glyph = manager.glyphIndexForCharacter(at: y.location)
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let baseline = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + manager.location(forGlyphAt: glyph).y
        // Low on the descender of the "y".
        let tap = CGPoint(x: rect.midX, y: baseline - body.descender * 0.9)
        let tapped = manager.characterIndex(tappedAt: tap, in: container)
        XCTAssertLessThan(tapped, 11, "\(tapped)")
    }
}


// MARK: - Offsets into a translation verse

/// A translation verse's tags count code points, as core's collector, its
/// readers and the converters write them. Pointed Hebrew and polytonic Greek
/// written with separate marks have far more code points than Characters,
/// so a tag counted in Characters lands on the wrong word.
@MainActor
final class TranslationVerseOffsetTests: XCTestCase {
    /// A character outside the Basic Multilingual Plane (two UTF-16 units,
    /// one code point) is cut whole, and every slice reads back its words.
    func testASliceOfCodePointsReadsItsWords() {
        let text = "a\u{1F600}b \u{05D1}\u{05BC}\u{05B0}c"
        let offsets = LampVerseOffsets(text)
        XCTAssertEqual(offsets.substring(fromScalar: 1, to: 2), "\u{1F600}")
        XCTAssertEqual(offsets.substring(fromScalar: 2, to: 3), "b")
        XCTAssertEqual(offsets.substring(fromScalar: 4, to: 7), "\u{05D1}\u{05BC}\u{05B0}")
        XCTAssertEqual(offsets.substring(fromScalar: 0, to: offsets.scalarCount), text)
        XCTAssertEqual(offsets.substring(fromScalar: 3, to: 3), "")
    }

    /// Genesis 1:1's first three words as TAHOT writes them: 12, 7 and 9
    /// code points, 6, 3 and 5 Characters.
    private let bereshit = "\u{05D1}\u{05BC}\u{05B0}\u{05E8}\u{05B5}\u{05D0}\u{05E9}\u{05C1}\u{05B4}\u{0596}\u{05D9}\u{05EA}"
    private let bara = "\u{05D1}\u{05BC}\u{05B8}\u{05E8}\u{05B8}\u{05A3}\u{05D0}"
    private let elohim = "\u{05D0}\u{05B1}\u{05DC}\u{05B9}\u{05D4}\u{05B4}\u{0591}\u{05D9}\u{05DD}"
    private var hebrew: String { "\(bereshit) \(bara) \(elohim)" }

    private func tag(_ start: Int, _ end: Int, _ strongs: String) -> VerseAnnotation {
        VerseAnnotation(type: .strongs, start: start, end: end, text: nil, data: VerseAnnotationData(strongs: strongs))
    }

    private func tagged(_ runs: [ReaderTaggedWordTests.Drawn]) -> [String] {
        runs.compactMap { run in
            guard let word = run.word else { return nil }
            return "\(run.text)=\(word.strongs.joined(separator: ","))"
        }
    }

    /// Read the actual find styling the verse sheet applies, excluding its
    /// single spacer after the verse number.
    private func search(_ text: String, _ tags: [VerseAnnotation], key: String) throws -> [(text: String, isMarked: Bool)] {
        let json = String(decoding: try JSONEncoder().encode(tags), as: UTF8.self)
        let sheet = VerseSheetContent(title: "Genesis", verseId: 1_001_001, translationId: nil)
        let drawn = sheet.highlightedStrongsAttributedText(text, annotationsJson: json, strongsNum: key)
        XCTAssertEqual(String(drawn.characters), " " + text)
        return drawn[drawn.characters.dropFirst().startIndex...].runs.map { run in
            (String(drawn[run.range].characters), run.backgroundColor != nil)
        }
    }

    func testTheReaderDrawsEachHebrewTagOnItsOwnWord() {
        XCTAssertNotEqual(hebrew.count, hebrew.unicodeScalars.count)
        let runs = ReaderTaggedWordTests.drawn(hebrew, annotations: [
            tag(0, 12, "H7225"), tag(13, 20, "H1254"), tag(21, 30, "H430"),
        ])
        XCTAssertEqual(tagged(runs), ["\(bereshit)=H7225", "\(bara)=H1254", "\(elohim)=H430"])
        XCTAssertEqual(runs.map(\.text).joined(), hebrew, "every code point drawn once")
    }

    /// John 1:1's opening with its breathings, accents and iota subscript as
    /// marks of their own: 26 code points, 18 Characters.
    func testTheReaderDrawsEachDecomposedGreekTagOnItsOwnWord() {
        let greek = "Ἐν ἀρχῇ ἦν ὁ λόγος".decomposedStringWithCanonicalMapping
        XCTAssertEqual(greek.unicodeScalars.count, 26)
        XCTAssertEqual(greek.count, 18)
        let runs = ReaderTaggedWordTests.drawn(greek, annotations: [
            tag(0, 3, "G1722"), tag(4, 11, "G746"), tag(12, 16, "G1510"), tag(17, 19, "G3588"), tag(20, 26, "G3056"),
        ])
        let words = greek.split(separator: " ").map(String.init)
        XCTAssertEqual(tagged(runs), zip(words, ["G1722", "G746", "G1510", "G3588", "G3056"]).map { "\($0)=\($1)" })
        XCTAssertEqual(runs.map(\.text).joined(), greek)
    }

    /// A range from outside data that starts between a letter and its points
    /// and ends inside another letter takes in both letters whole.
    func testARangeInsideALetterTakesInTheWholeLetter() {
        // 2 falls inside בּ ְ (0..<3), 8 inside שׁ ִ ֖ (6..<10)
        let runs = ReaderTaggedWordTests.drawn(hebrew, annotations: [tag(2, 8, "H7225")])
        let word = String(hebrew.unicodeScalars.prefix(10))
        XCTAssertEqual(tagged(runs), ["\(word)=H7225"])
        XCTAssertEqual(runs.first?.text, word, "nothing of the first letter is left before the word")
        XCTAssertEqual(runs.map(\.text).joined(), hebrew)
        XCTAssertTrue(runs.allSatisfy { $0.text.unicodeScalars.first.map { !$0.properties.isGraphemeExtend } ?? true },
                      "no piece starts with a point parted from its letter")

        let offsets = LampVerseOffsets(hebrew)
        XCTAssertEqual(offsets.wholeCharacters(fromScalar: 2, to: 8), 0..<10)
        XCTAssertEqual(offsets.wholeCharacters(fromScalar: 13, to: 20), 13..<20, "boundaries stay where they are")
        XCTAssertEqual(offsets.wholeCharacters(fromScalar: 4, to: 4), 3..<5, "an empty range inside a letter covers it")
        XCTAssertNil(offsets.wholeCharacters(fromScalar: 5, to: 31))
    }

    /// The words of Christ, the added words and the divine name keep their
    /// pieces when the offsets count code points.
    func testStylingRunsFollowCodePoints() {
        let greek = "ἐγώ εἰμι".decomposedStringWithCanonicalMapping   // 5 + 1 + 5 code points, 8 Characters
        let runs = ReaderTaggedWordTests.drawn(greek + " the way", annotations: [
            VerseAnnotation(type: .redLetter, start: 0, end: 11, text: nil, data: nil),
            tag(6, 11, "G1510"),
            VerseAnnotation(type: .added, start: 12, end: 15, text: nil, data: nil),
        ])
        XCTAssertEqual(runs.map(\.text), [String(greek.prefix(4)), "εἰμι".decomposedStringWithCanonicalMapping, " ", "the", " way"])
        XCTAssertEqual(runs.map { $0.attributes[.foregroundColor] as? UIColor == .lampWordsOfChrist },
                       [true, true, false, false, false])
        XCTAssertTrue(runs[2].attributes.isEmpty)
        let added = runs[3].attributes[.font] as? UIFont
        XCTAssertTrue(added?.fontDescriptor.symbolicTraits.contains(.traitItalic) == true)
    }

    func testTaggedDivineNameKeepsSmallCapitalsAndOpensTheWholeName() throws {
        let runs = ReaderTaggedWordTests.drawn("LORD", annotations: [
            tag(0, 4, "H3068"), VerseAnnotation(type: .divineName, start: 0, end: 4),
        ])
        XCTAssertEqual(tagged(runs), ["L=H3068", "ORD=H3068"])
        XCTAssertEqual(runs.compactMap(\.word?.text), ["LORD", "LORD"])
        XCTAssertNil(runs.first?.attributes[.font])
        let font = try XCTUnwrap(runs.last?.attributes[.font] as? UIFont)
        let features = try XCTUnwrap(font.fontDescriptor.object(forKey: .featureSettings)
            as? [[UIFontDescriptor.FeatureKey: Int]])
        XCTAssertTrue(features.contains { $0[.type] == kUpperCaseType && $0[.selector] == kUpperCaseSmallCapsSelector })
    }

    func testWordsOfChristColourOnlyTheCoveredPartOfATaggedWord() {
        let runs = ReaderTaggedWordTests.drawn("peace", annotations: [
            tag(0, 5, "G1515"), VerseAnnotation(type: .redLetter, start: 1, end: 4),
        ])
        XCTAssertEqual(tagged(runs), ["p=G1515", "eac=G1515", "e=G1515"])
        XCTAssertEqual(runs.map { $0.attributes[.foregroundColor] as? UIColor == .lampWordsOfChrist },
                       [false, true, false])
    }

    func testAddedWordsAndOtherAnnotationsKeepTheirOverlappingTags() {
        let runs = ReaderTaggedWordTests.drawn("the way", annotations: [
            VerseAnnotation(type: .added, start: 0, end: 3),
            tag(0, 7, "G3598"),
        ])
        XCTAssertEqual(tagged(runs), ["the=G3598", " way=G3598"])
        XCTAssertTrue((runs.first?.attributes[.font] as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitItalic) == true)
        XCTAssertNil(runs.last?.attributes[.font])
        for kind in [VerseAnnotationType.added, .footnote, .variant, .selah] {
            let covered = ReaderTaggedWordTests.drawn("the way", annotations: [
                VerseAnnotation(type: kind, start: 0, end: 7), tag(4, 7, "G3598"),
            ])
            XCTAssertEqual(tagged(covered), ["way=G3598"])
        }
        let variant = VerseAnnotation(type: .variant, start: 0, end: 3, data: VerseAnnotationData(strongs: "G3598"))
        XCTAssertEqual(tagged(ReaderTaggedWordTests.drawn("way", annotations: [variant])), ["way=G3598"])
    }

    /// A Strong's search's verse in the panel marks the word tagged with the
    /// key, and only it.
    func testAKeySearchMarksTheTaggedHebrewWord() throws {
        let pieces = try search(hebrew, [tag(21, 30, "H430")], key: "H430")
        XCTAssertEqual(pieces.map(\.text), ["\(bereshit) \(bara) ", elohim])
        XCTAssertEqual(pieces.map(\.isMarked), [false, true])
        // Overlapping hits are marked once, the text never doubled.
        let overlapping = try search(hebrew, [tag(0, 20, "H430"), tag(13, 30, "H430")], key: "H430")
        XCTAssertEqual(overlapping.map(\.text), [hebrew])
        let adjacent = try search("word", [tag(0, 2, "G26"), tag(2, 4, "G0026")], key: "G26")
        XCTAssertEqual(adjacent.map(\.text), ["word"])
        XCTAssertEqual(adjacent.map(\.isMarked), [true])
        XCTAssertEqual(overlapping.filter(\.isMarked).map(\.text).joined(), hebrew)
        // One inside a letter marks the letter whole.
        XCTAssertEqual(try search(hebrew, [tag(2, 8, "H430")], key: "H430").first?.text,
                       String(hebrew.unicodeScalars.prefix(10)))
    }

    func testLiteralMarkTagsInAVerseStayVisible() throws {
        let text = "a <mark> in the text"
        let pieces = try search(text, [tag(0, 1, "G26")], key: "G26")
        XCTAssertEqual(pieces.map(\.text).joined(), text)
    }

    func testInvalidTagsAreDroppedInsteadOfReachingTheLastWord() throws {
        let pastEnd = tag(21, 31, "H430")
        XCTAssertEqual(tagged(ReaderTaggedWordTests.drawn(hebrew, annotations: [pastEnd])), [])
        XCTAssertEqual(try search(hebrew, [pastEnd], key: "H430").map(\.isMarked), [false])

        let runs = ReaderTaggedWordTests.drawn(hebrew, annotations: [
            VerseAnnotation(type: .strongs, start: 7, end: 10, text: bara, data: VerseAnnotationData(strongs: "H1254")),
            VerseAnnotation(type: .added, start: -1, end: 1),
            VerseAnnotation(type: .added, start: 11, end: hebrew.count + 1),
        ])
        XCTAssertEqual(tagged(runs), ["\(bara)=H1254"])
        XCTAssertFalse(runs.contains { $0.attributes[.font] != nil })
    }

    func testLegacyInlineWordsUseReaderKeys() {
        let raw = "{In the beginning|H7225} {God|h0430} {created|H853,H01254,H1254|TH8804}"
        XCTAssertEqual(stripStrongsAnnotations(raw), "In the beginning God created")
        let words = parseAnnotatedVerse(raw).filter(\.isAnnotated)
        XCTAssertEqual(words.map(\.text), ["In the beginning", "God", "created"])
        XCTAssertEqual(words.map(\.strongs), [["H7225"], ["H430"], ["H1254"]])
        XCTAssertEqual(words.last?.morphology, "TH8804")
        XCTAssertFalse(parseAnnotatedVerse("{marker|H0853}").contains(where: \.isAnnotated))
    }

    /// The analysis rows mark the Hebrew word where its tag says, and a span
    /// inside a letter takes the letter whole.
    func testTheAnalysisRowsMarkByCodePointAndNeverPartALetter() {
        XCTAssertEqual(
            StrongsSeptuagint.marked(hebrew, at: [LampSeptuagintSection.Span(start: 21, end: 30)]),
            "\(bereshit) \(bara) <mark>\(elohim)</mark>"
        )
        XCTAssertEqual(
            StrongsSeptuagint.marked("e\u{0301}ν λόγος", at: [LampSeptuagintSection.Span(start: 1, end: 3)]),
            "<mark>e\u{0301}ν</mark> λόγος"
        )
        // English with a mark of its own: 6 falls between "e" and its accent.
        XCTAssertEqual(
            StrongsSeptuagint.englishPieces("a cafe\u{0301} b", marks: [LampSeptuagintSection.Span(start: 2, end: 6)], isInterlinear: false),
            [.plain("a "), .match("cafe\u{0301}"), .plain(" b")]
        )
        XCTAssertEqual(
            StrongsSeptuagint.englishPieces(
                "\(hebrew) light", marks: [LampSeptuagintSection.Span(start: 31, end: 36)], isInterlinear: false
            ),
            [.plain("\(hebrew) "), .match("light")]
        )
    }

    /// A Bible imported before core's collector counted code points keeps
    /// its offsets in Characters until it is imported again; its tags' own
    /// text says so, and the reader still sets each on its word.
    func testABibleImportedWithCharacterOffsetsStillFindsItsWords() throws {
        func tag(_ start: Int, _ end: Int, _ text: String, _ strongs: String) -> VerseAnnotation {
            VerseAnnotation(type: .strongs, start: start, end: end, text: text, data: VerseAnnotationData(strongs: strongs))
        }
        let byCharacter = [tag(0, 6, bereshit, "H7225"), tag(7, 10, bara, "H1254"), tag(11, 16, elohim, "H430")]
        let expected = ["\(bereshit)=H7225", "\(bara)=H1254", "\(elohim)=H430"]
        XCTAssertEqual(tagged(ReaderTaggedWordTests.drawn(hebrew, annotations: byCharacter)), expected)
        XCTAssertEqual(try search(hebrew, [byCharacter[2]], key: "H430").map(\.text), ["\(bereshit) \(bara) ", elohim])
        // The same tags in code points, as an import writes them now, are read as written.
        let byCodePoint = [tag(0, 12, bereshit, "H7225"), tag(13, 20, bara, "H1254"), tag(21, 30, elohim, "H430")]
        XCTAssertEqual(tagged(ReaderTaggedWordTests.drawn(hebrew, annotations: byCodePoint)), expected)
    }

    /// A key search over a Bible imported with Character offsets: its whole
    /// list says so, though the one tag for the key, read as code points,
    /// lands on the same word earlier in the verse.
    func testAKeySearchReadsCharacterOffsetsByTheWholeVerse() throws {
        func tag(_ start: Int, _ end: Int, _ text: String, _ strongs: String) -> VerseAnnotation {
            VerseAnnotation(type: .strongs, start: start, end: end, text: text, data: VerseAnnotationData(strongs: strongs))
        }
        let pointed = "\u{05D1}\u{05B0}\u{05BC}\u{05E8}\u{05B5}\u{05D0}"   // 3 Characters, 6 code points
        let word = "\u{05D0}\u{05D1}"
        let text = "\(pointed) \(word) \(word)"
        let byCharacter = [tag(0, 3, pointed, "H1"), tag(4, 6, word, "H2"), tag(7, 9, word, "H3")]
        let pieces = try search(text, byCharacter, key: "H3")
        XCTAssertEqual(pieces.map(\.text), ["\(pointed) \(word) ", word])
        XCTAssertEqual(pieces.map(\.isMarked), [false, true])
    }

    /// Two tags an outside module set meeting inside a letter: rounded, the
    /// shared letter opens both keys in stored order, the rest only its own.
    func testTagsMeetingInsideALetterBothStayTappable() {
        let line = "e\u{0301}ν λόγος"
        let runs = ReaderTaggedWordTests.drawn(line, annotations: [tag(0, 1, "G1"), tag(1, 3, "G2")])
        XCTAssertEqual(tagged(runs), ["e\u{0301}=G1,G2", "ν=G2"])
        XCTAssertEqual(runs.compactMap(\.word?.text), ["e\u{0301}ν", "e\u{0301}ν"])
        let reversed = ReaderTaggedWordTests.drawn(line, annotations: [tag(1, 3, "G2"), tag(0, 1, "G1")])
        XCTAssertEqual(tagged(reversed), ["e\u{0301}=G2,G1", "ν=G2"])
        XCTAssertEqual(runs.map(\.text).joined(), line)
        // The analysis rows mark both as one, nothing of the second lost.
        let spans = [LampSeptuagintSection.Span(start: 0, end: 1), LampSeptuagintSection.Span(start: 1, end: 3)]
        XCTAssertEqual(StrongsSeptuagint.marked(line, at: spans), "<mark>e\u{0301}ν</mark> λόγος")
        XCTAssertEqual(StrongsSeptuagint.englishPieces(line, marks: spans, isInterlinear: false),
                       [.match("e\u{0301}ν"), .plain(" λόγος")])
    }

    /// From the bundle: TAHOT's Genesis 1:1, whose seven tags the reader
    /// set on the wrong words, and past the verse's end, counted by
    /// Character.
    func testTheBundledHebrewTagsFallOnTheirWords() throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        let verse = try XCTUnwrap(TranslationDatabase.shared.getVerse(translationId: "TAHOT", ref: 1_001_001))
        let annotations = try XCTUnwrap(verse.annotations)
        let runs = ReaderTaggedWordTests.drawn(verse.text, annotations: annotations)
        XCTAssertEqual(runs.map(\.text).joined(), verse.text)
        XCTAssertEqual(
            tagged(runs),
            annotations.filter { $0.type == .strongs }.compactMap { tag in
                let keys = LampStrongsKey.readerLookupKeys([tag.data?.strongs ?? ""])
                return keys.isEmpty ? nil : "\(tag.text ?? "")=\(keys.joined(separator: ","))"
            }
        )
        XCTAssertEqual(tagged(runs).prefix(3), ["\(bereshit)=H7225", "\(bara)=H1254", "\(elohim)=H430"])
    }
}

/// The reader itself, set in a window: a tap on a tagged Hebrew word opens
/// that word's own tag.
@MainActor
final class ReaderTaggedWordTests: XCTestCase {
    static func findTextView(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView { return textView }
        for subview in view.subviews {
            if let found = findTextView(in: subview) { return found }
        }
        return nil
    }

    func testATapOnATaggedHebrewWordOpensThatWord() throws {
        try checkHebrewTaps(legacy: false)
    }

    func testATapOnAnOldCharacterOffsetHebrewWordOpensThatWord() throws {
        try checkHebrewTaps(legacy: true)
    }

    private func checkHebrewTaps(legacy: Bool) throws {
        let bereshit = "\u{05D1}\u{05BC}\u{05B0}\u{05E8}\u{05B5}\u{05D0}\u{05E9}\u{05C1}\u{05B4}\u{0596}\u{05D9}\u{05EA}"
        let bara = "\u{05D1}\u{05BC}\u{05B8}\u{05E8}\u{05B8}\u{05A3}\u{05D0}"
        let elohim = "\u{05D0}\u{05B1}\u{05DC}\u{05B9}\u{05D4}\u{05B4}\u{0591}\u{05D9}\u{05DD}"
        func tag(_ start: Int, _ end: Int, _ strongs: String) -> VerseAnnotation {
            VerseAnnotation(type: .strongs, start: start, end: end, text: nil, data: VerseAnnotationData(strongs: strongs))
        }
        let verse = TranslationVerse(
            translationId: "test", ref: 1_001_001, book: 1, chapter: 1, verse: 1,
            text: "\(bereshit) \(bara) \(elohim)",
            annotations: legacy ? [
                VerseAnnotation(type: .strongs, start: 0, end: 6, text: bereshit, data: VerseAnnotationData(strongs: "H7225")),
                VerseAnnotation(type: .strongs, start: 7, end: 10, text: bara, data: VerseAnnotationData(strongs: "H1254")),
                VerseAnnotation(type: .strongs, start: 11, end: 16, text: elohim, data: VerseAnnotationData(strongs: "H430")),
            ] : [tag(0, 12, "H7225"), tag(13, 20, "H1254"), tag(21, 30, "H430")]
        )
        var opened: AnnotatedWord?
        let (window, host) = Self.host([verse]) { opened = $0 }
        defer { window.isHidden = true }
        let textView = try XCTUnwrap(Self.findTextView(in: host.view))
        let string = textView.attributedText.string as NSString
        for (word, strongs) in [(bereshit, "H7225"), (bara, "H1254"), (elohim, "H430")] {
            let range = string.range(of: word, options: .literal)
            guard range.location != NSNotFound else {
                XCTFail("\(word) is not drawn whole: \(string)")
                continue
            }
            opened = nil
            try tap(range, in: textView)
            XCTAssertEqual(opened?.text, word)
            XCTAssertEqual(opened?.strongs, [strongs])
        }
    }

    private func tap(_ range: NSRange, in textView: UITextView) throws {
        let coordinator = try XCTUnwrap(textView.delegate as? ChapterTextView.Coordinator)
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        let glyphs = textView.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
        coordinator.handleTap(ReaderMarkerDrawingTests.TapAt(CGPoint(
            x: rect.midX + textView.textContainerInset.left, y: rect.midY + textView.textContainerInset.top
        )))
    }

    func testTappedKeysFindStoredDictionarySpellingsAndPreferNormalizedEntries() throws {
        let database = try UserModulesFixture.empty(in: self)
        let moduleID = "reader-lexicon"
        try database.saveModule(Module(id: moduleID, type: .dictionary, name: "Reader", filePath: "reader.lamp"))
        func insert(_ key: String, _ lemma: String) throws {
            try database.write { db in
                try DictionaryEntry(moduleId: moduleID, key: key, lemma: lemma).insert(db)
            }
        }
        try insert("G0026", "love")
        try insert("h1254", "create")
        try insert("G0026A", "another sense")
        let verse = TranslationVerse(
            translationId: "test", ref: 1_001_001, book: 1, chapter: 1, verse: 1, text: "love charity create",
            annotations: [
                VerseAnnotation(type: .strongs, start: 0, end: 4, data: VerseAnnotationData(strongs: "G26")),
                VerseAnnotation(type: .strongs, start: 5, end: 12, data: VerseAnnotationData(strongs: "G0026")),
                VerseAnnotation(type: .strongs, start: 13, end: 19, data: VerseAnnotationData(strongs: "h1254")),
            ]
        )
        var opened: AnnotatedWord?
        let (window, host) = Self.host([verse]) { opened = $0 }
        defer { window.isHidden = true }
        let view = try XCTUnwrap(Self.findTextView(in: host.view))
        func lookup(_ word: String, key: String) throws -> [String] {
            opened = nil
            let range = (view.attributedText.string as NSString).range(of: word)
            guard range.location != NSNotFound else { return [] }
            try tap(range, in: view)
            let tapped = try XCTUnwrap(opened)
            XCTAssertEqual(tapped.text, word)
            XCTAssertEqual(tapped.strongs, [key])
            return tapped.strongs.flatMap { LexiconLookup.userDictionaryEntries(for: $0, database: database) }.map(\.lemma)
        }
        XCTAssertEqual(try lookup("love", key: "G26"), ["love"])
        XCTAssertEqual(try lookup("charity", key: "G26"), ["love"])
        XCTAssertEqual(try lookup("create", key: "H1254"), ["create"])
        XCTAssertTrue(LexiconLookup.userDictionaryEntries(for: "H26", database: database).isEmpty)
        XCTAssertTrue(LexiconLookup.userDictionaryEntries(for: "G26B", database: database).isEmpty)
        try insert("26", "bare")
        XCTAssertEqual(try lookup("love", key: "G26"), ["love"])
        try insert("G26", "preferred")
        XCTAssertEqual(try lookup("charity", key: "G26"), ["preferred"])
    }

    typealias Drawn = (text: String, word: AnnotatedWord?, attributes: [NSAttributedString.Key: Any])

    static func drawn(_ text: String, annotations: [VerseAnnotation]) -> [Drawn] {
        let result = reader([]).annotatedText(text, annotations: annotations, attributes: [:])
        var runs: [Drawn] = []
        result.enumerateAttributes(in: NSRange(location: 0, length: result.length)) { attributes, range, _ in
            runs.append(((result.string as NSString).substring(with: range), attributes[.strongsWord] as? AnnotatedWord, attributes))
        }
        return runs
    }

    private static func reader(
        _ verses: [TranslationVerse], onShowStrongs: @escaping (AnnotatedWord) -> Void = { _ in }
    ) -> ChapterTextView {
        ChapterTextView(
            verses: verses, headings: [], fontSize: 22, bookName: "Genesis", chapter: 1,
            showBookTitle: false, showStrongsHints: true, highlightsByVerse: [:],
            onAddNote: { _ in }, onShowStrongs: onShowStrongs,
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: nil, isUserScrolling: false
        )
    }

    private static func host(
        _ verses: [TranslationVerse], height: CGFloat = 500, onShowStrongs: @escaping (AnnotatedWord) -> Void
    ) -> (UIWindow, UIViewController) {
        let reader = reader(verses, onShowStrongs: onShowStrongs)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        let host = UIHostingController(rootView: reader.frame(width: 390, height: height))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        return (window, host)
    }
}

/// A verse's poetry lines, read through core: kept only where core says they
/// can be drawn.
final class TranslationVersePoetryLinesTests: XCTestCase {
    func verse(_ text: String, poetry: String?) -> TranslationVerse {
        var verse = TranslationVerse(translationId: "test", ref: 19_001_001, book: 19, chapter: 1, verse: 1, text: text)
        verse.poetryJson = poetry
        return verse
    }

    func testLinesAreReadThroughCoreAndPoetryStillDecodesByName() {
        let lined = verse("Blessed is the man who walks not", poetry: #"{"indent":1,"stanzaBreak":true,"lines":[{"offset":0,"indent":1},{"offset":19,"indent":2,"stanzaBreak":true}]}"#)
        XCTAssertEqual(lined.poetryLines, [LampVerseLine(offset: 0, indent: 1), LampVerseLine(offset: 19, indent: 2, stanzaBreak: true)])
        XCTAssertEqual(lined.poetry?.indent, 1)
        XCTAssertEqual(lined.poetry?.stanzaBreak, true)
        XCTAssertNil(verse("Blessed is the man", poetry: #"{"indent":1}"#).poetryLines)
    }

    /// The space before each line is what is drawn as its break: a soft
    /// line break too, so the line gets a paragraph of its own; not a "\n"
    /// already there, or what follows a "\r", which would join it.
    func testEachLineBreaksAtTheCharacterBeforeIt() throws {
        func layout(_ text: String, _ line: Int) throws -> LampReaderVerseLayout {
            let poetry = #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":\#(line),"indent":2}]}"#
            return try XCTUnwrap(verse(text, poetry: poetry).readerLineLayout)
        }
        let space = try layout("Blessed is the man who walks", 19)
        XCTAssertEqual(space.lines, [.init(start: 19, replacesJoiningSpace: true, indent: 2, stanzaBreak: false)])
        XCTAssertTrue(try layout("Blessed is the man\u{2028}who walks", 19).lines[0].replacesJoiningSpace)
        XCTAssertFalse(try layout("Blessed is the man\nwho walks", 19).lines[0].replacesJoiningSpace)
        XCTAssertFalse(try layout("Blessed is the man\r who walks", 20).lines[0].replacesJoiningSpace)
        // Words meeting with no space between: no character to break at,
        // so the line carries on and the verse is drawn as before lines.
        XCTAssertNil(verse("Blessed is the man", poetry:
            #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":9,"indent":2}]}"#
        ).readerLineLayout)
    }

    func testLinesThatCannotBeDrawnAreNone() {
        // A line starting between a letter and its point: inside a Character
        let hebrew = "\u{05D0}\u{05E9}\u{05C1}\u{05B0}\u{05E8}\u{05B5}\u{05D9} \u{05D4}\u{05B8}\u{05D0}\u{05B4}\u{05D9}\u{05E9}\u{05C1}"
        XCTAssertNil(verse(hebrew, poetry: #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":2,"indent":2}]}"#).poetryLines)
        XCTAssertNotNil(verse(hebrew, poetry: #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":8,"indent":2}]}"#).poetryLines)
        // Out of order, or past the text's end
        XCTAssertNil(verse("Blessed is the man who walks not", poetry: #"{"indent":1,"lines":[{"offset":19,"indent":1},{"offset":4,"indent":2}]}"#).poetryLines)
        XCTAssertNil(verse("Blessed is the man", poetry: #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":40,"indent":2}]}"#).poetryLines)
    }
}

/// The reader drawing a verse's poetry lines: each on a paragraph of its own,
/// one newline in place of each joining space, so the verse's tags and
/// highlights land where they did.
@MainActor
final class ReaderPoetryLinesTests: XCTestCase {
    func verse(_ number: Int, _ text: String, poetry: String? = nil, annotations: [VerseAnnotation]? = nil) -> TranslationVerse {
        var verse = TranslationVerse(
            translationId: "test", ref: 19_001_000 + number, book: 19, chapter: 1, verse: number,
            text: text, annotations: annotations
        )
        verse.poetryJson = poetry
        return verse
    }

    func host(_ verses: [TranslationVerse], highlights: [Int: [HighlightEntry]] = [:]) async throws -> (UIWindow, UITextView, ChapterTextView.Coordinator) {
        let reader = ChapterTextView(
            verses: verses, headings: [], fontSize: 22, bookName: "Psalms", chapter: 1,
            showBookTitle: false, showStrongsHints: true, highlightsByVerse: highlights,
            onAddNote: { _ in }, onShowStrongs: { _ in },
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: nil, isUserScrolling: false
        )
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
        let hosting = UIHostingController(rootView: reader.frame(width: 390, height: 900))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let textView = try XCTUnwrap(ReaderTaggedWordTests.findTextView(in: hosting.view))
        let coordinator = try XCTUnwrap(textView.delegate as? ChapterTextView.Coordinator)
        return (window, textView, coordinator)
    }

    /// `text` with the space before each line's offset (in code points) a newline.
    func drawn(_ text: String, linesAt offsets: [Int]) -> String {
        var scalars = Array(text.unicodeScalars)
        for offset in offsets where offset > 0 { scalars[offset - 1] = "\n" }
        var string = ""
        string.unicodeScalars.append(contentsOf: scalars)
        return string
    }

    func style(_ textView: UITextView, at location: Int) -> NSParagraphStyle? {
        textView.attributedText.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle
    }

    func glyphRect(_ textView: UITextView, at location: Int) -> CGRect {
        let glyphs = textView.layoutManager.glyphRange(forCharacterRange: NSRange(location: location, length: 1), actualCharacterRange: nil)
        return textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
    }

    func scalarOffset(of word: String, in text: String) throws -> Int {
        let range = try XCTUnwrap(text.range(of: word))
        return text.unicodeScalars.distance(from: text.startIndex, to: range.lowerBound)
    }

    func testEachLineIsDrawnOnItsOwnParagraphWithItsIndentAndStanza() async throws {
        let two = "who walks not in the counsel of the wicked, nor stands in the way of sinners, nor sits in the seat of scoffers;"
        let twoLines = [0, try scalarOffset(of: "nor stands", in: two), try scalarOffset(of: "nor sits", in: two)]
        let three = "but his delight is in the law of the LORD, and on his law he meditates day and night."
        let threeLine = try scalarOffset(of: "and on his", in: three)
        let verses = [
            verse(1, "Blessed is the man"),
            verse(2, two, poetry: #"{"indent":1,"lines":[{"offset":\#(twoLines[0]),"indent":1},{"offset":\#(twoLines[1]),"indent":2},{"offset":\#(twoLines[2]),"indent":1,"stanzaBreak":true}]}"#),
            // Its first words carry on the line before
            verse(3, three, poetry: #"{"indent":0,"lines":[{"offset":\#(threeLine),"indent":2}]}"#),
            verse(4, "He is like a tree planted by streams of water."),
        ]
        let (window, textView, coordinator) = try await host(verses)
        defer { window.isHidden = true }
        let string = textView.attributedText.string as NSString
        let range2 = try XCTUnwrap(coordinator.verseTextRanges[19_001_002])
        let range3 = try XCTUnwrap(coordinator.verseTextRanges[19_001_003])
        let range4 = try XCTUnwrap(coordinator.verseTextRanges[19_001_004])

        // One newline for each joining space: as long as the text
        XCTAssertEqual(string.substring(with: range2), drawn(two, linesAt: twoLines))
        XCTAssertEqual(range2.length, (two as NSString).length)
        XCTAssertEqual(string.substring(with: range3), drawn(three, linesAt: [threeLine]))
        XCTAssertEqual(range3.length, (three as NSString).length)

        // Verse 3's first words carry on verse 2's last line; verse 4, prose,
        // starts after verse 3's last line, a poetry line.
        let between23 = string.substring(with: NSRange(location: NSMaxRange(range2), length: 1))
        XCTAssertEqual(between23, " ")
        XCTAssertEqual(string.substring(with: NSRange(location: NSMaxRange(range3), length: 1)), "\n")
        XCTAssertEqual(range4.length, ("He is like a tree planted by streams of water." as NSString).length)

        let font = try XCTUnwrap(textView.attributedText.attribute(.font, at: range2.location, effectiveRange: nil) as? UIFont)
        let indentWidth = ("    " as NSString).size(withAttributes: [.font: font]).width
        for (line, indent, stanza) in [(twoLines[1], 2, false), (twoLines[2], 1, true)] {
            let location = range2.location + line
            let lineStyle = try XCTUnwrap(style(textView, at: location))
            XCTAssertEqual(lineStyle.firstLineHeadIndent, indentWidth * CGFloat(indent), accuracy: 0.01)
            // Wrapped, a line goes on under itself a step in, as poetry is set.
            XCTAssertEqual(lineStyle.headIndent, indentWidth * CGFloat(indent + 1), accuracy: 0.01)
            XCTAssertEqual(lineStyle.paragraphSpacingBefore > 0, stanza, "stanza spacing at \(line)")
            // Drawn at the start of a line of its own, at its indent
            let rect = glyphRect(textView, at: location)
            XCTAssertGreaterThan(rect.midY, glyphRect(textView, at: location - 2).maxY)
            XCTAssertEqual(rect.minX, indentWidth * CGFloat(indent), accuracy: 1.5)
        }
        // The verse's first line is indented by its spaces, before its
        // number, and the number's range is the number's
        let number = try XCTUnwrap(coordinator.verseNumberRanges[19_001_002])
        XCTAssertEqual(glyphRect(textView, at: number.location).minX, indentWidth, accuracy: 1.5)
        // and it too wraps under itself, a step past its indent
        XCTAssertEqual(try XCTUnwrap(style(textView, at: range2.location)).headIndent, indentWidth * 2, accuracy: 0.01)
        // A stanza's spacing: more air above the line than between two lines
        let stanzaGap = glyphRect(textView, at: range2.location + twoLines[2]).minY - glyphRect(textView, at: range2.location + twoLines[2] - 2).maxY
        let lineGap = glyphRect(textView, at: range2.location + twoLines[1]).minY - glyphRect(textView, at: range2.location + twoLines[1] - 2).maxY
        XCTAssertGreaterThan(stanzaGap, lineGap + 3)
        let verse3Line = range3.location + threeLine
        XCTAssertEqual(try XCTUnwrap(style(textView, at: verse3Line)).firstLineHeadIndent, indentWidth * 2, accuracy: 0.01)
        XCTAssertEqual(glyphRect(textView, at: verse3Line).minX, indentWidth * 2, accuracy: 1.5)
    }

    func testAVerseEndingInAFlushLineCarriesOnIntoProse() async throws {
        let one = "Sing to the LORD a new song. Then the people answered and said"
        let flush = try scalarOffset(of: "Then the people", in: one)
        let verses = [
            verse(1, one, poetry: #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":\#(flush),"indent":0}]}"#),
            verse(2, "that it was good."),
        ]
        let (window, textView, coordinator) = try await host(verses)
        defer { window.isHidden = true }
        let string = textView.attributedText.string as NSString
        let range1 = try XCTUnwrap(coordinator.verseTextRanges[19_001_001])
        XCTAssertEqual(string.substring(with: range1), drawn(one, linesAt: [flush]))
        XCTAssertEqual(string.substring(with: NSRange(location: NSMaxRange(range1), length: 1)), " ")
        XCTAssertEqual(try XCTUnwrap(style(textView, at: range1.location + flush)).firstLineHeadIndent, 0)
        // A flush line is prose: wrapped, it goes on at the margin
        XCTAssertEqual(try XCTUnwrap(style(textView, at: range1.location + flush)).headIndent, 0)
    }

    /// Prose before a verse's first poetry line wraps at the margin, as prose
    /// does; only the lines hang.
    func testProseBeforeAVersesFirstLineDoesNotHang() async throws {
        let one = "Then Moses and the people of Israel sang this song to the LORD, saying, I will sing to the LORD"
        let line = try scalarOffset(of: "I will sing", in: one)
        let (window, textView, coordinator) = try await host([
            verse(1, one, poetry: #"{"indent":0,"lines":[{"offset":\#(line),"indent":1}]}"#),
        ])
        defer { window.isHidden = true }
        let range1 = try XCTUnwrap(coordinator.verseTextRanges[19_001_001])
        XCTAssertEqual(try XCTUnwrap(style(textView, at: range1.location)).headIndent, 0)
        XCTAssertGreaterThan(try XCTUnwrap(style(textView, at: range1.location + line)).headIndent, 0)
    }

    /// An indent from a broken module is drawn at the deepest the reader
    /// draws, not as a page of spaces.
    func testAnIndentTooDeepIsDrawnAtTheDeepest() async throws {
        let one = "Blessed is the man who walks not"
        let line = try scalarOffset(of: "who walks", in: one)
        let (window, textView, coordinator) = try await host([
            verse(1, one, poetry: #"{"indent":100000,"lines":[{"offset":0,"indent":100000},{"offset":\#(line),"indent":100000}]}"#),
            verse(2, "but his delight is in the law.", poetry: #"{"indent":100000}"#),
        ])
        defer { window.isHidden = true }
        let deepest = LampReaderVerseLayout.deepestIndent
        let string = textView.attributedText.string as NSString
        for ref in [19_001_001, 19_001_002] {
            // The indent's spaces before the verse's number, from the line's start
            let number = try XCTUnwrap(coordinator.verseNumberRanges[ref])
            let lineStart = string.lineRange(for: NSRange(location: number.location, length: 0)).location
            XCTAssertEqual(string.substring(with: NSRange(location: lineStart, length: number.location - lineStart)),
                           String(repeating: " ", count: deepest * 4), "before verse \(ref)'s number")
        }
        let range = try XCTUnwrap(coordinator.verseTextRanges[19_001_001])
        let font = try XCTUnwrap(textView.attributedText.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont)
        let indentWidth = ("    " as NSString).size(withAttributes: [.font: font]).width
        XCTAssertEqual(try XCTUnwrap(style(textView, at: range.location + line)).firstLineHeadIndent, indentWidth * CGFloat(deepest), accuracy: 0.01)
        // and it wraps no deeper than the deepest, leaving the words room
        XCTAssertEqual(try XCTUnwrap(style(textView, at: range.location + line)).headIndent, indentWidth * CGFloat(deepest), accuracy: 0.01)
    }

    func testAVerseWhoseLinesCannotBeDrawnIsDrawnAsBefore() async throws {
        let two = "who walks not in the counsel of the wicked"
        func chapter(_ poetry: String) -> [TranslationVerse] {
            [verse(1, "Blessed is the man"), verse(2, two, poetry: poetry), verse(3, "but his delight is in the law.")]
        }
        // Out of order: no list
        let (window, textView, _) = try await host(chapter(#"{"indent":0,"lines":[{"offset":14,"indent":1},{"offset":4,"indent":2}]}"#))
        defer { window.isHidden = true }
        let (plainWindow, plainView, _) = try await host(chapter(#"{"indent":0}"#))
        defer { plainWindow.isHidden = true }
        XCTAssertEqual(textView.attributedText.string, plainView.attributedText.string)
        XCTAssertTrue(textView.attributedText.isEqual(to: plainView.attributedText))
        XCTAssertFalse(textView.attributedText.string.contains("\n" + "walks"))

        let (indentedWindow, indentedView, _) = try await host(chapter(#"{"indent":1,"lines":[{"offset":0,"indent":1}]}"#))
        defer { indentedWindow.isHidden = true }
        let (oneLineWindow, oneLineView, _) = try await host(chapter(#"{"indent":1}"#))
        defer { oneLineWindow.isHidden = true }
        XCTAssertTrue(indentedView.attributedText.isEqual(to: oneLineView.attributedText))
    }

    /// A real pointed Hebrew psalm verse from the bundle, set in lines: every
    /// Strong's tag and a highlight still on its own words.
    func testTagsAndHighlightsLandOnTheirWordsInAHebrewPoetryVerse() async throws {
        try XCTSkipUnless(BundledModuleDatabase.shared.available, "No bundled database in this build")
        var verse = try XCTUnwrap(TranslationDatabase.shared.getVerse(translationId: "TAHOT", ref: 19_001_001))
        let offsets = LampVerseOffsets(verse.text)
        XCTAssertNotEqual(offsets.scalarCount, offsets.characterCount, "pointed: its counts differ")
        // A line after the second and the fourth spaces
        let scalars = Array(verse.text.unicodeScalars)
        let spaces = scalars.indices.filter { scalars[$0] == " " }
        XCTAssertGreaterThanOrEqual(spaces.count, 5)
        let lines = [0, spaces[1] + 1, spaces[3] + 1]
        verse.poetryJson = #"{"indent":1,"lines":[{"offset":0,"indent":1},{"offset":\#(lines[1]),"indent":2},{"offset":\#(lines[2]),"indent":1,"stanzaBreak":true}]}"#
        XCTAssertNotNil(verse.poetryLines)

        // A highlight over the first word of the third line, in Characters
        let wordStart = try XCTUnwrap(offsets.characterOffset(ofScalar: lines[2]))
        let wordEnd = try XCTUnwrap(offsets.characterOffset(ofScalar: spaces[4]))
        let highlight = HighlightEntry(setId: "test", ref: verse.ref, sc: wordStart, ec: wordEnd)
        let (window, textView, coordinator) = try await host([verse], highlights: [verse.ref: [highlight]])
        defer { window.isHidden = true }
        let attributed = textView.attributedText!
        let string = attributed.string as NSString
        let range = try XCTUnwrap(coordinator.verseTextRanges[verse.ref])
        XCTAssertEqual(string.substring(with: range), drawn(verse.text, linesAt: lines))
        XCTAssertEqual(range.length, verse.text.utf16.count)

        // TAHOT Psalm 1:1, in print order, including the repeated "not".
        // The maqaf, paseq and final punctuation are outside the tags.
        let expected: [(Int, String, String)] = [
            (0, "אַ֥שְֽׁרֵי", "H835"),
            (11, "הָאִ֗ישׁ", "H376"),
            (20, "אֲשֶׁ֤ר", "H834"),
            (29, "לֹ֥א", "H3808"),
            (34, "הָלַךְ֮", "H1980"),
            (42, "בַּעֲצַ֪ת", "H6098"),
            (52, "רְשָׁ֫עִ֥ים", "H7563"),
            (64, "וּבְדֶ֣רֶךְ", "H1870"),
            (76, "חַ֭טָּאִים", "H2400"),
            (87, "לֹ֥א", "H3808"),
            (92, "עָמָ֑ד", "H5975"),
            (99, "וּבְמוֹשַׁ֥ב", "H4186"),
            (112, "לֵ֝צִ֗ים", "H3887"),
            (121, "לֹ֣א", "H3808"),
            (126, "יָשָֽׁב", "H3427"),
        ]
        var drawnWords: [(Int, String, AnnotatedWord)] = []
        attributed.enumerateAttribute(.strongsWord, in: range) { value, run, _ in
            guard let word = value as? AnnotatedWord else { return }
            drawnWords.append((run.location - range.location, string.substring(with: run), word))
        }
        XCTAssertEqual(drawnWords.count, expected.count)
        for ((position, text, word), (start, spelling, key)) in zip(drawnWords, expected) {
            XCTAssertEqual(position, start)
            XCTAssertEqual(text, spelling)
            XCTAssertEqual(word.text, spelling)
            XCTAssertEqual(word.strongs, [key])
        }

        // The highlight is on the third line's first word, and only it
        let wordText = try XCTUnwrap(offsets.substring(fromScalar: lines[2], to: spaces[4]))
        let lineStart = range.location + (try XCTUnwrap(offsets.utf16Offset(ofScalar: lines[2])))
        var highlighted = NSRange()
        XCTAssertNotNil(attributed.attribute(.backgroundColor, at: lineStart, longestEffectiveRange: &highlighted, in: range))
        XCTAssertEqual(string.substring(with: highlighted), wordText)
        XCTAssertEqual(string.substring(with: NSRange(location: lineStart - 1, length: 1)), "\n")

        // A tap on a word of the second line opens that word
        let secondLine = range.location + (try XCTUnwrap(offsets.utf16Offset(ofScalar: lines[1])))
        var wordRange = NSRange()
        _ = try XCTUnwrap(attributed.attribute(.strongsWord, at: secondLine, effectiveRange: &wordRange) as? AnnotatedWord)
        let glyphs = textView.layoutManager.glyphRange(forCharacterRange: wordRange, actualCharacterRange: nil)
        let rect = textView.layoutManager.boundingRect(forGlyphRange: glyphs, in: textView.textContainer)
        XCTAssertGreaterThan(rect.midY, glyphRect(textView, at: range.location).maxY, "on a line below the first")
        let tapped = textView.layoutManager.characterIndex(tappedAt: CGPoint(x: rect.midX, y: rect.midY), in: textView.textContainer)
        let opened = attributed.attribute(.strongsWord, at: tapped, effectiveRange: nil) as? AnnotatedWord
        XCTAssertEqual(opened?.text, "לֹ֥א")
        XCTAssertEqual(opened?.strongs, ["H3808"])
    }
}

/// A commentary's and a quiz's annotated text counts code points, as the
/// reader's does: a range or marker inside a letter takes the whole letter,
/// never splitting it from its marks.
final class CommentaryTextOffsetTests: XCTestCase {
    /// "Résumé" spelt with combining accents: 8 code points, 6 Characters,
    /// then a reference.
    private static let text = "Re\u{0301}sume\u{0301} John 3:16."
    private static var reference: (start: Int, end: Int) {
        let scalars = text.unicodeScalars
        let start = scalars.distance(from: scalars.startIndex, to: text.range(of: "John")!.lowerBound)
        return (start, start + "John 3:16".unicodeScalars.count)
    }

    private func annotation(start: Int, end: Int) throws -> CommentaryAnnotation {
        let json = #"{"type":"scripture","start":\#(start),"end":\#(end),"data":{"sv":43003016}}"#
        return try JSONDecoder().decode(CommentaryAnnotation.self, from: Data(json.utf8))
    }

    func testAQuizReferenceIsFoundByItsCodePoints() throws {
        let reference = try annotation(start: Self.reference.start, end: Self.reference.end)
        let range = try XCTUnwrap(QuizText.range(of: reference, in: Self.text))
        XCTAssertEqual(String(Self.text[range]), "John 3:16")
        // A range ending inside a letter takes the letter whole
        let accented = try XCTUnwrap(QuizText.range(of: try annotation(start: 0, end: 1), in: Self.text))
        XCTAssertEqual(String(Self.text[accented]), "R")
        let inside = try XCTUnwrap(QuizText.range(of: try annotation(start: 0, end: 2), in: Self.text))
        XCTAssertEqual(String(Self.text[inside]), "Re\u{0301}")
    }

    func testAQuizReferenceKeepsItsSpacesTogetherByCodePoints() throws {
        let reference = try annotation(start: Self.reference.start, end: Self.reference.end)
        let kept = QuizSheetView.keepingReferencesTogether(Self.text, annotations: [reference])
        XCTAssertTrue(kept.contains("John\u{00A0}3:16"), kept)
        XCTAssertEqual(kept.unicodeScalars.count, Self.text.unicodeScalars.count)
    }

    /// The commentary views draw through the UIKit renderers: a footnote
    /// marker inside a letter goes after it, and an annotation ending inside
    /// one takes it whole, its words too.
    func testTheUIKitRenderersKeepALetterWhole() {
        let words = "Re\u{0301}sume\u{0301} today"
        let marked = AnnotatedText(text: words, footnoteRefs: [FootnoteRef(id: "1", offset: 2)])
        let drawn = CommentaryRenderer.renderUIKit(marked, holdsNumbersLeftToRight: false).string
        XCTAssertTrue(drawn.unicodeScalars.starts(with: "Re\u{0301}[1]sume".unicodeScalars), drawn.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        let reference = try! annotation(start: 0, end: 2)
        XCTAssertEqual(AnnotatedText(text: words).nsRange(of: reference), NSRange(location: 0, length: 3))
    }

    /// A reference reaching past the text draws no link, so changes no spaces.
    func testAQuizReferencePastTheTextChangesNoSpaces() throws {
        let past = try annotation(start: 0, end: Self.text.unicodeScalars.count + 5)
        XCTAssertEqual(QuizSheetView.keepingReferencesTogether(Self.text, annotations: [past]), Self.text)
    }

    /// A commentary's annotation ending inside a letter, and a footnote
    /// marker inside one, go after the whole letter.
    func testAnOffsetInsideALetterRoundsUpForAnEndOrAMarker() {
        let text = AttributedString("e\u{0301}x")
        let down = text.index(text.startIndex, offsetByUnicodeScalars: 1)
        let up = text.index(text.startIndex, offsetByUnicodeScalars: 1, roundingUp: true)
        XCTAssertEqual(text.characters.distance(from: text.startIndex, to: down), 0)
        XCTAssertEqual(text.characters.distance(from: text.startIndex, to: up), 1)
        // On a boundary both agree
        let boundary = text.index(text.startIndex, offsetByUnicodeScalars: 2, roundingUp: true)
        XCTAssertEqual(text.characters.distance(from: text.startIndex, to: boundary), 1)
    }
}

/// The chapter view redraws when what it draws changes: its key takes in
/// every heading's place, words and kind, not only the verses.
@MainActor
final class ChapterTextViewKeyTests: XCTestCase {
    private func key(_ headings: [TranslationHeading]) -> String {
        let reader = ChapterTextView(
            verses: [TranslationVerse(translationId: "test", ref: 19_119_001, book: 19, chapter: 119, verse: 1, text: "Blessed")],
            headings: headings, fontSize: 17, bookName: "Psalms", chapter: 119,
            showBookTitle: false, showStrongsHints: false, highlightsByVerse: [:],
            onAddNote: { _ in }, onShowStrongs: { _ in },
            scrollToVerseId: .constant(nil), positionTracker: VersePositionTracker(),
            onScrollToPosition: nil, onPositionsCalculated: nil, isUserScrolling: false
        )
        return reader.makeCoordinator().buildKey()
    }

    func testAHeadingsKindOrWordsChangeTheKey() {
        func heading(_ text: String, _ kind: String?) -> TranslationHeading {
            var heading = TranslationHeading(translationId: "test", book: 19, chapter: 119, beforeVerse: 1, text: text)
            heading.rawKind = kind
            return heading
        }
        let section = key([heading("Aleph", nil)])
        XCTAssertNotEqual(section, key([heading("Aleph", "acrostic")]), "a new kind redraws")
        XCTAssertNotEqual(section, key([heading("Alef", nil)]), "new words redraw")
        var moved = heading("Aleph", nil)
        moved.chapter = 120
        XCTAssertNotEqual(section, key([moved]), "a heading moved to another chapter redraws")
        XCTAssertEqual(section, key([heading("Aleph", nil)]))
    }
}

/// The process's footprint sampled every millisecond on a thread of its
/// own, from when it is made: how far above that it rose.
private final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64
    private var running = true
    private let start: UInt64
    private let thread: Thread
    private let finished = DispatchSemaphore(value: 0)

    init() {
        let now = Self.footprint()
        start = now
        peak = now
        var sample: (() -> Void)!
        thread = Thread { sample() }
        sample = { [unowned self] in
            while self.lock.withLock({ self.running }) {
                let now = Self.footprint()
                self.lock.withLock { self.peak = max(self.peak, now) }
                usleep(1000)
            }
            self.finished.signal()
        }
        thread.start()
    }

    /// Stops sampling and gives the rise above the footprint at the start.
    func stop() -> UInt64 {
        lock.withLock { running = false }
        finished.wait()
        let now = Self.footprint()
        return lock.withLock { max(peak, now) } - start
    }

    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

/// A 3.0 lexicon's sense outline, and the rule that keeps a Strong's number
/// out of a headword dictionary, as the phone reads them.
final class LexiconOutlineTests: XCTestCase {
    private let nested = """
    [
      {"label": "1.", "definition": "to be", "senses": [
        {"label": "a.", "definition": "to exist"},
        {"label": "b.", "definition": "to happen", "senses": [
          {"label": "(1)", "gloss": "come about"}
        ]}
      ]},
      {"label": "2.", "definition": "to become"}
    ]
    """

    func testANestedLexiconIsDrawnAsItsOutlineWithItsOwnLabels() {
        let outline = DictionarySense.outline(DictionarySense.senses(fromJSON: nested))
        XCTAssertEqual(outline.map(\.definitionText), ["to be", "to exist", "to happen", nil, "to become"])
        XCTAssertEqual(outline.map(\.depth), [0, 1, 1, 2, 0])
        XCTAssertEqual(DictionarySense.marks(for: outline), ["1.", "a.", "b.", "(1)", "2."])
    }

    func testALexiconWithoutLabelsIsNumberedAsBefore() {
        let flat = DictionarySense.outline(DictionarySense.senses(fromJSON: """
        [{"definition": "one"}, {"definition": "two"}, {"definition": "three"}]
        """))
        XCTAssertEqual(DictionarySense.marks(for: flat), ["1", "2", "3"])

        let nestedUnlabelled = DictionarySense.outline(DictionarySense.senses(fromJSON: """
        [{"definition": "one", "senses": [{"definition": "one a"}]}, {"definition": "two"}]
        """))
        XCTAssertEqual(DictionarySense.marks(for: nestedUnlabelled), ["1", nil, "2"])
    }

    func testAMalformedSenseIsDroppedAloneNotTheEntry() {
        let senses = DictionarySense.senses(fromJSON: """
        [
          {"label": "1.", "definition": "kept", "senses": [
            {"label": 5, "definition": "a child with a bad label"},
            "not a sense",
            {"label": "b.", "definition": "its sibling"}
          ]},
          {"definition": 7},
          {"label": "2.", "definition": "the next"}
        ]
        """)
        let outline = DictionarySense.outline(senses)
        XCTAssertEqual(outline.map(\.definitionText), ["kept", "its sibling", "the next"])
        XCTAssertEqual(outline.map(\.depth), [0, 1, 0])
    }

    func testAnOutlineIsReadNoDeeperThanALexiconMayNest() {
        var json = #"{"label": "deepest", "definition": "level 11"}"#
        for level in stride(from: 10, through: 1, by: -1) {
            json = #"{"label": "\#(level)", "definition": "level \#(level)", "senses": [\#(json)]}"#
        }
        let outline = DictionarySense.outline(DictionarySense.senses(fromJSON: "[\(json)]"))
        XCTAssertEqual(outline.count, LampLexiconOutline.deepestLevel)
        XCTAssertEqual(outline.last?.depth, LampLexiconOutline.deepestLevel - 1)
    }

    func testAnEntryWhoseTextIsAllInItsChildrenIsNotBlank() {
        let senses = parseUserSensesStatic("""
        [{"label": "I.", "senses": [{"label": "1.", "definition": "only here"}]}]
        """)
        XCTAssertEqual(senses.map(\.depth), [0, 1])
        XCTAssertEqual(senses.last?.definitionText, "only here")
    }

    func testASearchTextHoldsEveryLevelPartedAsCorePartsIt() {
        XCTAssertEqual(
            DictionarySearchText.text(fromSensesJSON: nested),
            "to be • to exist • to happen • come about • to become"
        )
    }

    func testGlossesAreGatheredFromEveryLevel() {
        let glosses = LampModuleSearch.glossNames(of: LampDictionarySense.everySense(fromJSON: """
        [{"gloss": "be", "senses": [{"gloss": "exist"}]}]
        """))
        XCTAssertEqual(glosses, ["be", "exist"])
    }

    func testBareNumbersNeedTheDictionaryToSupplyTheRightLanguage() throws {
        let database = try UserModulesFixture.empty(in: self)
        for (id, type) in [("greek", "strongs-greek"), ("unknown", "custom")] {
            try database.saveModule(Module(id: id, type: .dictionary, name: id, filePath: "\(id).lamp", keyType: type))
            try database.write { db in
                try DictionaryEntry(moduleId: id, key: "26", lemma: id).insert(db)
            }
        }
        XCTAssertTrue(LexiconLookup.userDictionaryEntries(for: "H26", database: database).isEmpty)
        XCTAssertEqual(LexiconLookup.userDictionaryEntries(for: "G26", database: database).map(\.lemma), ["greek"])
        try database.write { db in
            try DictionaryEntry(moduleId: "greek", key: "H26", lemma: "wrong language").insert(db)
            try DictionaryEntry(moduleId: "greek", key: "G0026", lemma: "prefixed").insert(db)
            try DictionaryEntry(moduleId: "greek", key: "G3588a", lemma: "the").insert(db)
        }
        XCTAssertTrue(LexiconLookup.userDictionaryEntries(for: "H26", database: database).isEmpty)
        XCTAssertEqual(LexiconLookup.userDictionaryEntries(for: "G26", database: database).map(\.lemma), ["prefixed"])
        XCTAssertFalse(DictionaryKeyRule.answers("g0026", keyType: " StrongS-Hebrew "))
        XCTAssertEqual(LexiconLookup.userDictionaryEntries(for: "G3588A", database: database).map(\.lemma), ["the"])
    }

    @MainActor
    func testLetteredStrongsLinksOpenDistinctEntriesBySuffixCase() async throws {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(id: "people", type: .dictionary, name: "People",
                                       filePath: "people.lamp", keyType: "strongs-hebrew"))
        try database.write { db in
            try DictionaryEntry(moduleId: "people", key: "H2148Z", lemma: "upper").insert(db)
            try DictionaryEntry(moduleId: "people", key: "H2148z", lemma: "lower").insert(db)
        }

        let loader = LexiconLoader()
        loader.load(strongs: [" H2148z ", "H2148Z"], restrictToLexicon: "user-people",
                    hebrewLexiconOrder: "", greekLexiconOrder: "", database: database)
        for await loading in loader.$isLoading.values where !loading {
            let entries = try XCTUnwrap(loader.cachedParsedData[LampExactID("user-people")]).map(\.entry)
            XCTAssertEqual(entries.map(\.strongsId), ["H2148z", "H2148Z"])
            XCTAssertEqual(entries.map(\.lemma), ["lower", "upper"])
            return
        }
        XCTFail("The loader finished without opening the links")
    }

    func testHeadwordsAndOtherNonStrongsKeysKeepTheirSpelling() throws {
        let database = try UserModulesFixture.empty(in: self)
        try database.saveModule(Module(id: "words", type: .dictionary, name: "Words", filePath: "words.lamp", keyType: "headword"))
        for key in ["λόγος", "love", "G0026-extra"] {
            try database.write { db in
                try DictionaryEntry(moduleId: "words", key: key, lemma: key).insert(db)
            }
            let entries = LexiconLookup.allEntries(for: key, database: database)
            XCTAssertEqual(entries.map(\.strongsId), [key])
            XCTAssertEqual(entries.map(\.lemma), [key])
        }
    }

    func testAHeadwordDictionaryIsNeverAskedForAStrongsNumber() {
        XCTAssertFalse(DictionaryKeyRule.answers("G26", keyType: "headword"))
        XCTAssertFalse(DictionaryKeyRule.answers("h0430", keyType: " Headword\n"))
        XCTAssertTrue(DictionaryKeyRule.answers("Aaron", keyType: "headword"))
        XCTAssertTrue(DictionaryKeyRule.answers("G26", keyType: "strongs-greek"))
        XCTAssertTrue(DictionaryKeyRule.answers("G26", keyType: nil))
    }

    private func annotation(_ json: String) throws -> CommentaryAnnotation {
        try JSONDecoder().decode(CommentaryAnnotation.self, from: Data(json.utf8))
    }

    func testALexiconReferenceOpensItsFirstKeyPastABlank() throws {
        XCTAssertEqual(try annotation("""
        {"type": "lexicon-ref", "start": 0, "end": 3, "data": {"strongs": "  ", "lexiconId": "EX2"}}
        """).lexiconTarget, "EX2")
        XCTAssertEqual(try annotation("""
        {"type": "lexicon-ref", "start": 0, "end": 3, "data": {"key": "G26", "lexiconId": "EX2"}}
        """).lexiconTarget, "G26")
        XCTAssertNil(try annotation("""
        {"type": "lexicon-ref", "start": 0, "end": 3, "data": {"lexiconId": ""}}
        """).lexiconTarget)
    }

    func testAPassageListIsOneLinkPerPassageCountedAsItIsLaidOn() throws {
        let list = try annotation("""
        {"type": "scripture", "start": 0, "end": 8,
         "data": {"sv": 40007021, "refs": [{"sv": 40007021}, {"sv": 40007028}, {"sv": 40007030, "ev": 40007031}]}}
        """)
        XCTAssertEqual(list.lexiconPassages.map(\.start), [40007021, 40007028, 40007030])
        XCTAssertEqual(list.lexiconPassages.map(\.end), [nil, nil, 40007031])

        let sense = DictionarySense.senses(fromJSON: """
        [{"definition": {"text": "7:21, 28, 30-31", "annotations": [
          {"type": "scripture", "start": 0, "end": 15,
           "data": {"refs": [{"sv": 40007021}, {"sv": 40007028}, {"sv": 40007030, "ev": 40007031}]}}
        ]}}]
        """)
        XCTAssertEqual(sense.count, 1)
        XCTAssertEqual(countPopoverItemsInSense(sense[0]), 3)
    }

    func testAPointThatIsOnlyAShortDefinitionCountsItsLinks() {
        let senses = DictionarySense.senses(fromJSON: """
        [{"label": "b.", "shortDefinition": {"text": "as in v. 28", "annotations": [
          {"type": "scripture", "start": 6, "end": 11, "data": {"sv": 40007028}}
        ]}, "derivation": {"text": "from G26", "annotations": [
          {"type": "strongs", "start": 5, "end": 8, "data": {"strongs": "G26"}}
        ]}}]
        """)
        XCTAssertEqual(senses.first?.leadText?.plainText, "as in v. 28")
        XCTAssertEqual(countPopoverItemsInSense(senses[0]), 2)
        XCTAssertEqual(countPopoverItemsInField(senses[0].leadText), 1)
    }

    func testALexiconsKeyIsFoundInAnyCaseTheExactSpellingFirst() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE dictionary_entries (id TEXT PRIMARY KEY, module_id TEXT, key TEXT, lemma TEXT,
                    transliteration TEXT, pronunciation TEXT, senses_json TEXT, metadata_json TEXT);
                INSERT INTO dictionary_entries (id, module_id, key, lemma) VALUES
                    ('a', 'lex', 'EX2', 'upper'), ('b', 'lex', 'ex2', 'lower'), ('c', 'other', 'Ex3', 'other');
                """)
        }
        try queue.read { db in
            XCTAssertEqual(try DictionaryEntry.matching(key: "ex2", in: "lex").fetchOne(db)?.lemma, "lower")
            XCTAssertEqual(try DictionaryEntry.matching(key: "EX2", in: "lex").fetchOne(db)?.lemma, "upper")
            XCTAssertEqual(try DictionaryEntry.matching(key: "eX2", in: "lex").fetchOne(db)?.key.uppercased(), "EX2")
            XCTAssertNil(try DictionaryEntry.matching(key: "ex3", in: "lex").fetchOne(db))
        }
    }

    func testEachPassageOfAListIsTitledByItsOwnReference() {
        XCTAssertEqual(passageTitle(start: 40007028, end: nil), "Matt. 7:28")
        XCTAssertEqual(passageTitle(start: 40007030, end: 40007031), "Matt. 7:30–31")
        XCTAssertEqual(passageTitle(start: 40007029, end: 40008001), "Matt. 7:29–Matt. 8:1")
    }

    func testAReferenceIsLookedUpInItsOwnLexiconFirst() {
        XCTAssertEqual(LexiconLookup.sourceFirst(["a", "b", "c"], source: "user-c"), ["c", "a", "b"])
        XCTAssertEqual(LexiconLookup.sourceFirst(["a", "b", "c"], source: "b"), ["b", "a", "c"])
        XCTAssertEqual(LexiconLookup.sourceFirst(["a", "b"], source: nil), ["a", "b"])
        XCTAssertEqual(LexiconLookup.installedModuleID(namedBy: "user-bdb"), "bdb")
    }
}

/// The writing editor's host sends the view mode, theme and font size on
/// every SwiftUI update. The page takes each only when it changes: setting
/// the mode again restyled the page and had the editor redraw, so anything
/// that redrew the screen around a presented writing relaid it out.
@MainActor
final class TipTapEditorCoordinatorTests: XCTestCase {
    private final class CountingWebView: WKWebView {
        var scripts: [String] = []
        override func evaluateJavaScript(_ javaScriptString: String, completionHandler: (@MainActor (Any?, (any Error)?) -> Void)? = nil) {
            scripts.append(javaScriptString)
            completionHandler?(nil, nil)
        }
    }

    private final class Message: WKScriptMessage {
        private let sent: [String: Any]
        init(_ sent: [String: Any]) { self.sent = sent }
        override var body: Any { sent }
        override var name: String { "tiptapBridge" }
    }

    private func loaded() -> (TipTapEditorCoordinator, CountingWebView) {
        let coordinator = TipTapEditorCoordinator()
        let webView = CountingWebView(frame: .zero)
        coordinator.webView = webView
        coordinator.userContentController(WKUserContentController(), didReceive: Message(["type": "ready"]))
        webView.scripts = []
        return (coordinator, webView)
    }

    func testAHostUpdateWithNothingChangedSendsNoScript() {
        let (coordinator, webView) = loaded()
        for _ in 0..<3 {
            coordinator.setFontSize(36)
            coordinator.setTheme(isDark: false)
            coordinator.switchToRichText()
            coordinator.setMode("present")
        }
        XCTAssertEqual(webView.scripts.count, 3, "font size, theme and mode, once each: \(webView.scripts)")

        coordinator.setFontSize(45)
        coordinator.setMode("read")
        XCTAssertEqual(webView.scripts.count, 5, "a change is sent")
    }

    func testAPageLoadedAgainTakesEverythingAgain() {
        let (coordinator, webView) = loaded()
        coordinator.setMode("present")
        coordinator.setTheme(isDark: true)
        coordinator.userContentController(WKUserContentController(), didReceive: Message(["type": "ready"]))
        webView.scripts = []

        coordinator.setMode("present")
        coordinator.setTheme(isDark: true)
        XCTAssertEqual(webView.scripts.count, 2, "a new page holds none of what was sent before")
    }

    func testLeavingMarkdownStillRebuildsTheRichText() {
        let (coordinator, webView) = loaded()
        coordinator.switchToMarkdown()
        coordinator.switchToRichText()
        XCTAssertEqual(webView.scripts.filter { $0.contains("switchToRichText") }.count, 1)
    }
}

// MARK: - Sharing a module from the library

extension CompiledModuleLandingTests {
    /// A library holding `<folder>/<id>.lamp`, a book compiled without its
    /// pictures as the library keeps it, or carrying `carried` as a phone
    /// may have left it, and the pictures `inLibrary` beside it, under
    /// `root`.
    private static func sharedBook(
        id: String, inLibrary: [(String, Data)], carried: [(String, Data)] = [], json: String? = nil, in root: URL
    ) throws -> (store: LampSyncDirectoryStore, path: String, held: URL) {
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let heavy = try carrying(json ?? bookNamingPictures(id: id), id: id, files: carried, in: source)
        let library = root.appendingPathComponent("library", isDirectory: true)
        let path = "\(ModuleType.book.libraryFolder)/\(id).lamp"
        let held = library.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: held.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: carried.isEmpty ? source.appendingPathComponent("plain/\(id).lamp") : heavy, to: held)
        for (name, bytes) in inLibrary {
            let place = library.appendingPathComponent(try LampSyncFolderLayout.bookMediaPath(moduleID: id, path: name))
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: place)
        }
        return (LampSyncDirectoryStore(root: library), path, held)
    }

    /// A library on a store that ignores case, as an iCloud folder or some
    /// WebDAV servers do: a file is read under any spelling of its name.
    private struct CaseBlindStore: LampSyncRemoteStore {
        let inner: LampSyncDirectoryStore

        private func spelled(_ path: String) async throws -> String {
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            return try await inner.list(directory: parent)?
                .first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.path ?? path
        }

        func list(directory: String) async throws -> [LampSyncRemoteEntry]? { try await inner.list(directory: directory) }
        func read(path: String) async throws -> LampSyncRemoteFile? { try await inner.read(path: spelled(path)) }
        func read(path: String, into url: URL) async throws -> LampSyncDownloadedFile? {
            try await inner.read(path: spelled(path), into: url)
        }
        func revision(path: String) async throws -> String? { try await inner.revision(path: spelled(path)) }
        func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
            try await inner.write(data, to: path, condition: condition)
        }
        func write(fileAt url: URL, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
            try await inner.write(fileAt: url, to: path, condition: condition)
        }
        func delete(path: String, condition: LampSyncWriteCondition) async throws {
            try await inner.delete(path: path, condition: condition)
        }
        func readPrefix(path: String, count: Int) async throws -> LampSyncRemoteFile? {
            try await inner.readPrefix(path: spelled(path), count: count)
        }
    }

    private static func scratchFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The library keeps a book's pictures beside it, so the copy shared
    /// carries those the library holds, in folders too, for whoever imports
    /// it to get them; one not there is left out.
    func testASharedBookCarriesThePicturesTheLibraryKeeps() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(id: id, inLibrary: [("figures/one.png", Self.firstPicture)], in: root)

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .book, name: "B", libraryPath: library.path, from: library.store,
            into: root.appendingPathComponent("out", isDirectory: true)
        )

        XCTAssertEqual(prepared.file.lastPathComponent, "\(id).lamp")
        XCTAssertEqual(prepared.media?.files, 1)
        XCTAssertEqual(prepared.media?.missing, 1)
        // The one the library lacks is said before the file goes.
        XCTAssertEqual(prepared.leftOut, prepared.media.map { .notAll($0) })
        let unpacked = root.appendingPathComponent("check.sqlite")
        try LampZlib.decompress(fileAt: prepared.file, to: unpacked)
        let queue = try DatabaseQueue(path: unpacked.path)
        let rows = try await queue.read { try Row.fetchAll($0, sql: "SELECT path, bytes FROM module_media") }
        try queue.close()
        XCTAssertEqual(rows.map { $0["path"] as String }, ["figures/one.png"])
        XCTAssertEqual(rows.map { $0["bytes"] as Data }, [Self.firstPicture])
    }

    /// A picture the library can't give, a folder in its place, is left out
    /// and the module still goes with the rest.
    func testAPictureTheLibraryCantGiveIsLeftOut() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(id: id, inLibrary: [("figures/one.png", Self.firstPicture)], in: root)
        let folder = library.store.root.appendingPathComponent(try LampSyncFolderLayout.bookMediaPath(moduleID: id, path: "two.png"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("inside"), withIntermediateDirectories: true)

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .book, name: "B", libraryPath: library.path, from: library.store,
            into: root.appendingPathComponent("out")
        )

        XCTAssertEqual(prepared.media?.files, 1)
        // Said as one that couldn't be downloaded, not as one the library
        // lacks: syncing wouldn't bring it.
        XCTAssertEqual(prepared.leftOut, prepared.media.map { .notAll($0, failed: 1) })
    }

    /// A book whose every picture is one an import would refuse has
    /// nothing fetched for it, and still says it goes without them.
    func testABookNamingOnlyPicturesAnImportRefusesSaysSo() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        // Longer than the 1,024 bytes a carried path may be.
        let long = (0..<5).map { _ in String(repeating: "d", count: 240) }.joined(separator: "/") + "/p.png"
        let json = #"""
            {"meta": {"schemaVersion": "1.0", "id": "\#(id)", "type": "book", "title": "B", "language": "en"},
             "sections": [{"id": "one", "type": "chapter", "title": "One",
               "content": [{"type": "paragraph", "content": {"text": "T."}}]}],
             "media": [{"id": "one", "type": "image", "filename": "\#(long)", "mimeType": "image/png"}]}
            """#
        let library = try Self.sharedBook(id: id, inLibrary: [], json: json, in: root)

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .book, name: "B", libraryPath: library.path, from: library.store,
            into: root.appendingPathComponent("out")
        )

        guard case .notAll(let count, let failed)? = prepared.leftOut else {
            return XCTFail("A copy going without a refused picture wasn't said: \(String(describing: prepared.leftOut))")
        }
        XCTAssertEqual(count.notCarried, 1)
        XCTAssertEqual(count.missing, 0)
        XCTAssertEqual(failed, 0)
    }

    /// With none of its pictures in the library, its copy goes as it is,
    /// and the sender is told that none go with it.
    func testASharedBookWithNoPicturesInTheLibraryIsTheLibrarysCopy() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(id: id, inLibrary: [], in: root)

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .book, name: "B", libraryPath: library.path, from: library.store,
            into: root.appendingPathComponent("out")
        )

        XCTAssertNil(prepared.media)
        XCTAssertEqual(try Data(contentsOf: prepared.file), try Data(contentsOf: library.held))
        guard case .notAll(let count, _)? = prepared.leftOut else {
            return XCTFail("A copy going without every picture it names wasn't said: \(String(describing: prepared.leftOut))")
        }
        XCTAssertEqual(count.files, 0)
        XCTAssertEqual(count.missing, 2)
    }

    /// With every picture it names in the library, nothing is asked.
    func testASharedBookWithAllItsPicturesLeavesNothingOut() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(
            id: id, inLibrary: [("figures/one.png", Self.firstPicture), ("two.png", Self.secondPicture)], in: root
        )

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .book, name: "B", libraryPath: library.path, from: library.store,
            into: root.appendingPathComponent("out")
        )

        XCTAssertEqual(prepared.media?.files, 2)
        XCTAssertNil(prepared.leftOut)
        // The pictures are in the file; their fetched copies are gone.
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: prepared.folder.path).sorted(), ["out"]
        )
    }

    /// What the sender is asked, by how much goes without.
    func testWhatASenderIsAskedOfACopyGoingWithoutMediaFiles() {
        func count(files: Int = 0, bytes: Int64 = 0, missing: Int = 0, notCarried: Int = 0) -> LampModuleMediaExport {
            var count = LampModuleMediaExport()
            count.files = files
            count.bytes = bytes
            count.missing = missing
            count.notCarried = notCarried
            return count
        }
        let locale = Locale(identifier: "en_US")
        let sync = "Media files imported here reach your library when it syncs. Sync, then share again to include them."

        let none = ModuleSharing.question(.notAll(count(missing: 393)), locale: locale)
        XCTAssertEqual(none.title, "Share Without Its Media Files?")
        XCTAssertEqual(none.message, "None of the 393 media files it names are in your library, so they won’t be included.\n\n\(sync)")

        let some = ModuleSharing.question(.notAll(count(files: 381, missing: 12)), locale: locale)
        XCTAssertEqual(some.title, "Share Without Some Media Files?")
        XCTAssertEqual(some.message, "12 of the 393 media files it names aren’t in your library, so they won’t be included.\n\n\(sync)")

        let one = ModuleSharing.question(.notAll(count(missing: 1)), locale: locale)
        XCTAssertEqual(one.message, "The 1 media file it names isn’t in your library, so it won’t be included.\n\n\(sync)")

        let refused = ModuleSharing.question(.notAll(count(files: 4, notCarried: 2)), locale: locale)
        XCTAssertEqual(refused.title, "Share Without Some Media Files?")
        XCTAssertEqual(refused.message, "2 media files won’t be included, because an import would refuse them.")

        let both = ModuleSharing.question(.notAll(count(files: 1, missing: 2), failed: 1), locale: locale)
        XCTAssertEqual(both.message, "1 of the 3 media files it names isn’t in your library, so it won’t be included.\n\n1 media file couldn’t be downloaded from your library. Share again to try it again.\n\n\(sync)")

        let failed = ModuleSharing.question(.notAll(count(files: 1, missing: 2), failed: 2), locale: locale)
        XCTAssertEqual(failed.title, "Share Without Some Media Files?")
        XCTAssertEqual(failed.message, "2 media files couldn’t be downloaded from your library. Share again to try them again.")

        let tooMany = ModuleSharing.question(.tooMany(count(files: 25_000, bytes: 5_000_000_000)), locale: locale)
        XCTAssertEqual(tooMany.title, "Share Without Its Media Files?")
        XCTAssertTrue(tooMany.message.hasPrefix("Its media files (25,000 media files, "), tooMany.message)
    }

    /// A library copy that still carries its pictures, as one a phone took
    /// in before a Mac republished it without, goes as it is: never rebuilt
    /// from the files beside it.
    func testALibraryCopyCarryingItsPicturesGoesAsItIs() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(
            id: id, inLibrary: [("two.png", Self.secondPicture)],
            carried: [("figures/one.png", Self.firstPicture), ("two.png", Self.secondPicture)], in: root
        )

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .book, name: "B", libraryPath: library.path, from: library.store,
            into: root.appendingPathComponent("out")
        )

        XCTAssertNil(prepared.media)
        XCTAssertNil(prepared.leftOut)
        XCTAssertEqual(try Data(contentsOf: prepared.file), try Data(contentsOf: library.held))
    }

    /// A commentary's picture goes only under the spelling the library
    /// holds it by, as its sync takes it: one named `plate.png` is not sent
    /// with the bytes of `Plate.png`, which a store that ignores case gives
    /// for it.
    func testACommentarysPictureIsSentOnlyUnderItsOwnSpelling() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let json = #"""
        {"meta": {"schemaVersion": "2.3", "id": "\#(id)", "type": "commentary", "seriesAbbrev": "S",
                  "seriesFull": "S", "title": "C"},
         "book": "John", "bookNumber": 43,
         "media": [
           {"id": "kept", "type": "image", "filename": "kept.png", "mimeType": "image/png"},
           {"id": "plate", "type": "image", "filename": "plate.png", "mimeType": "image/png"}],
         "chapters": [{"chapter": 1, "verses": [{"sv": 43001001, "commentary": {"text": "T."}}]}]}
        """#
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let compiled = source.appendingPathComponent("\(id).lamp")
        _ = try LampModuleCompiler().compile(data: Data(json.utf8), sourceFilename: "\(id).json", destinationURL: compiled)
        let library = root.appendingPathComponent("library", isDirectory: true)
        let path = "\(ModuleType.commentary.libraryFolder)/\(id).lamp"
        try FileManager.default.createDirectory(
            at: library.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: compiled, to: library.appendingPathComponent(path))
        for (name, bytes) in [("kept.png", Self.firstPicture), ("Plate.png", Self.secondPicture)] {
            let place = library.appendingPathComponent(try LampSyncFolderLayout.commentaryMediaPath(moduleID: id, filename: name))
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: place)
        }

        let prepared = try await ModuleSharing.write(
            moduleID: id, type: .commentary, name: "C", libraryPath: path,
            from: CaseBlindStore(inner: LampSyncDirectoryStore(root: library)), into: root.appendingPathComponent("out")
        )

        XCTAssertEqual(prepared.media?.files, 1)
        XCTAssertEqual(prepared.media?.missing, 1)
    }

    /// The file sync recorded is the one fetched: by this device's spelling,
    /// or a server's that keeps another case; none where sync never took it
    /// from this library, or where two spellings leave no telling which.
    func testASharedModuleIsFetchedFromThePathSyncRecorded() {
        XCTAssertEqual(ModuleSharing.recordedPath("Books/study.lamp", among: ["Books/study.lamp"]), "Books/study.lamp")
        XCTAssertEqual(ModuleSharing.recordedPath("Books/study.lamp", among: ["Books/Study.LAMP"]), "Books/Study.LAMP")
        XCTAssertEqual(
            ModuleSharing.recordedPath("Books/study.lamp", among: ["Books/study.lamp", "Books/Study.lamp"]),
            "Books/study.lamp"
        )
        XCTAssertNil(ModuleSharing.recordedPath("Books/study.lamp", among: ["Books/Study.lamp", "Books/STUDY.lamp"]))
        XCTAssertNil(ModuleSharing.recordedPath("Books/study.lamp", among: ["Commentaries/study.lamp"]))
    }

    /// A module the library doesn't hold is refused, and nothing is left
    /// behind.
    func testAModuleNotInTheLibraryIsNotSharedAndLeavesNothing() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(id: id, inLibrary: [], in: root)
        let out = root.appendingPathComponent("out", isDirectory: true)

        do {
            _ = try await ModuleSharing.write(
                moduleID: "other", type: .book, name: "Other",
                libraryPath: "\(ModuleType.book.libraryFolder)/other.lamp", from: library.store, into: out
            )
            XCTFail("shared a module the library doesn't hold")
        } catch {
            XCTAssertEqual(error as? ModuleSharing.Failure, .notInLibrary("Other"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
    }

    /// The library's file at the module's path holding another module is
    /// never sent in its name.
    func testTheLibrarysCopyOfAnotherModuleIsNotShared() async throws {
        let id = "shared-\(UUID().uuidString.prefix(8).lowercased())"
        let root = try Self.scratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.sharedBook(id: id, inLibrary: [], in: root)
        let out = root.appendingPathComponent("out", isDirectory: true)

        do {
            _ = try await ModuleSharing.write(
                moduleID: "else", type: .book, name: "Else", libraryPath: library.path, from: library.store, into: out
            )
            XCTFail("shared another module under this one's name")
        } catch {
            XCTAssertEqual(error as? ModuleSharing.Failure, .notThisModule("Else"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
    }
}

final class ModuleShareSelectionTests: XCTestCase {
    private func module(_ type: ModuleType, _ id: String, bundled: Bool = false) -> DisplayModule {
        if bundled { return DisplayModule(id: id, name: id, type: type, description: nil) }
        return DisplayModule(from: Module(id: id, type: type, name: id, filePath: "\(id).lamp"))
    }

    private func dictionaries(_ id: String, _ members: [DisplayModule]) -> DictionarySeriesGroup {
        DictionarySeriesGroup(id: "user-\(id)", seriesName: id, modules: members)
    }

    private func commentaries(_ id: String, _ files: [String], bundled: Bool = false) -> CommentarySeriesGroup {
        let books = files.enumerated().map { CommentaryBook(moduleId: $0.element, bookNumber: $0.offset + 1) }
        return CommentarySeriesGroup(
            id: "user-legacy-\(id)", seriesFull: id, seriesAbbrev: nil, books: books,
            isBundled: bundled, bookNamesByNumber: [:]
        )
    }

    private func quiz(_ id: String) -> QuizModule {
        QuizModule(id: id, planId: "some-plan", name: "Quiz", ageGroupsJson: "[]")
    }

    private var highlight: HighlightSetDisplay {
        HighlightSetDisplay(
            id: "set", set: HighlightSet(id: "set", moduleId: "h", name: "Set", translationId: "t"),
            module: Module(id: "h", type: .highlights, name: "Highlights", filePath: "h.lamp"),
            translationName: "Translation", highlightCount: 1
        )
    }

    func testEligibility() {
        let builtIn = module(.dictionary, "Built In", bundled: true)
        let mixed = dictionaries("Mixed", [builtIn, module(.dictionary, "mine")])
        let plan = Plan(id: "reading", name: "Plan")
        let library = ModuleLibrarySnapshot(
            modules: [
                module(.translation, "translation-t"), module(.dictionary, "d"), module(.book, "b"),
                module(.translation, "translation-t", bundled: true), module(.dictionary, "d", bundled: true),
                module(.book, "b", bundled: true),
                module(.notes, "n"), module(.devotional, "w"),
                module(.notes, LampSyncLocalDeletion.notesCollectionID),
                module(.devotional, LampSyncLocalDeletion.writingCollectionID)
            ],
            commentarySeriesGroups: [
                commentaries("Series", ["c"]), commentaries("Empty", []), commentaries("Bundled", ["bc"], bundled: true)
            ],
            dictionarySeriesGroups: [mixed, dictionaries("Empty", []), dictionaries("Bundled", [builtIn])],
            highlightSets: [highlight],
            bundledPlans: [plan], userPlans: [plan], bundledQuizzes: [quiz("q")], userQuizzes: [quiz("q")]
        )
        let sections = library.sections()
        let rows = sections.flatMap(\.rows)
        XCTAssertEqual(rows.count, 21)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        var selection = ModuleShareSelection()
        for row in rows { selection.toggle(row) }
        let checked = rows.filter { selection.contains($0) }
        XCTAssertEqual(checked.map(\.id), [
            .highlight(LampExactID("set")),
            .module(.translation, LampExactID("translation-t"), bundled: false),
            .dictionaries(LampExactID("user-Mixed")),
            .module(.dictionary, LampExactID("d"), bundled: false),
            .commentaries(LampExactID("user-legacy-Series"), legacy: true),
            .module(.book, LampExactID("b"), bundled: false),
            .plan(LampExactID("reading"), bundled: false),
            .module(.devotional, LampExactID("w"), bundled: false),
            .quiz(LampExactID("q"), bundled: false),
            .module(.notes, LampExactID("n"), bundled: false)
        ])
        let batch = selection.batch(in: sections)
        let requests = batch.requests
        XCTAssertEqual(requests.map(\.type), [.translation, .dictionary, .dictionary, .commentary, .book, .plan, .quiz])
        XCTAssertEqual(requests.map(\.moduleID), ["t", "mine", "d", "c", "b", "reading", "q"])
        XCTAssertEqual(batch.deletions.map(\.type), [
            .highlights, .translation, .dictionary, .dictionary, .commentary, .book, .plan, .devotional, .notes
        ])
        XCTAssertEqual(batch.deletions.map(\.moduleID), ["h", "t", "mine", "d", "c", "b", "reading", "w", "n"])
        XCTAssertFalse(batch.canShare)
        XCTAssertFalse(batch.canDelete)
        for row in checked { selection.toggle(row) }
        XCTAssertFalse(selection.batch(in: sections).canShare)
        XCTAssertFalse(selection.batch(in: sections).canDelete)
    }

    func testActionsRequireEveryVisibleSelectionToSupportThem() {
        let book = ModuleListRow.module(module(.book, "book"))
        let questions = ModuleListRow.quiz(quiz("q"), isBundled: false)
        let personal: [ModuleListRow] = [
            .highlight(highlight), .module(module(.notes, "n")), .module(module(.devotional, "w"))
        ]
        let sections = [ModuleListSection(title: "All", rows: [book, questions] + personal)]
        var selection = ModuleShareSelection()
        selection.toggle(book)
        selection.toggle(questions)
        let withQuiz = selection.batch(in: sections)
        XCTAssertTrue(withQuiz.canShare)
        XCTAssertFalse(withQuiz.canDelete)
        selection.toggle(questions)
        for row in personal {
            selection.toggle(row)
            let mixed = selection.batch(in: sections)
            XCTAssertFalse(mixed.canShare)
            XCTAssertTrue(mixed.canDelete)
            XCTAssertEqual(mixed.title, "2 Selected")
            let filtered = selection.batch(in: [ModuleListSection(title: "Books", rows: [book])])
            XCTAssertTrue(filtered.canShare)
            XCTAssertEqual(filtered.deletions.map(\.moduleID), ["book"])
            selection.toggle(row)
        }
        selection.toggle(book)
        selection.toggle(.highlight(highlight))
        let onlySet = selection.batch(in: sections)
        XCTAssertFalse(onlySet.canShare)
        XCTAssertTrue(onlySet.canDelete)
        XCTAssertEqual(onlySet.title, "1 Selected")
        XCTAssertEqual(onlySet.deleteTitle, "Delete “Set”?")
    }

    func testExactRowAndFileIdentity() {
        let first = "café"
        let second = "cafe\u{301}"
        let legacy = commentaries("A", ["legacy"])
        let modern = CommentarySeriesGroup(
            id: legacy.id, series: CommentarySeries(id: "legacy-A", name: "A", abbreviation: "A"),
            books: [CommentaryBook(moduleId: "modern", bookNumber: 1)], isBundled: false, bookNamesByNumber: [:]
        )
        let library = ModuleLibrarySnapshot(
            modules: [
                module(.translation, "translation-\u{301}t"), module(.book, "translation-\u{301}t"),
                module(.dictionary, first), module(.dictionary, second), module(.book, first)
            ],
            commentarySeriesGroups: [legacy, modern],
            dictionarySeriesGroups: [dictionaries("legacy-A", [module(.dictionary, "member")])],
            userPlans: [Plan(id: first, name: "Plan")], userQuizzes: [quiz(first)]
        )
        let sections = library.sections()
        let rows = sections.flatMap(\.rows)
        XCTAssertEqual(Set(rows.map(\.id)).count, 10)
        var selection = ModuleShareSelection()
        for row in rows {
            XCTAssertFalse(selection.contains(row))
            selection.toggle(row)
        }
        let requests = selection.batch(in: sections).requests
        let ids = ["\u{301}t", "member", first, second, "legacy", "modern", "translation-\u{301}t", first, first, first]
        XCTAssertEqual(requests.map { LampExactID($0.moduleID) }, ids.map { LampExactID($0) })
        XCTAssertEqual(requests.suffix(3).map(\.type), [.book, .plan, .quiz])
    }

    func testBatchFollowsListOrderAndTargetsEachFileOncePerKind() {
        let member = module(.dictionary, "café")
        let builtIn = module(.dictionary, "built-in", bundled: true)
        let library = ModuleLibrarySnapshot(
            modules: [
                module(.book, member.id), module(.dictionary, "cafe\u{301}"), member,
                module(.translation, "translation-t")
            ],
            commentarySeriesGroups: [commentaries("A", ["z", "z", "a"]), commentaries("B", ["a", "a", "b"])],
            dictionarySeriesGroups: [
                dictionaries("First", [builtIn, member, member]), dictionaries("Second", [member, module(.dictionary, "d")])
            ],
            userPlans: [Plan(id: "reading", name: "Plan")], userQuizzes: [quiz("quiz")]
        )
        let sections = library.sections()
        let rows = sections.flatMap(\.rows)
        XCTAssertEqual(rows.count, 9)
        var selection = ModuleShareSelection()
        for row in rows.reversed() { selection.toggle(row) }
        let batch = selection.batch(in: sections)
        let requests = batch.requests
        let ids = ["t", "café", "d", "cafe\u{301}", "z", "a", "b", "café", "reading", "quiz"]
        XCTAssertEqual(requests.map { LampExactID($0.moduleID) }, ids.map { LampExactID($0) })
        XCTAssertEqual(requests.first { $0.moduleID == "a" }?.name, "a")
        XCTAssertEqual(batch.deletions.map { LampExactID($0.moduleID) }, ids.dropLast().map { LampExactID($0) })
        XCTAssertEqual(batch.deletions.map(\.type), [
            .translation, .dictionary, .dictionary, .dictionary, .commentary, .commentary, .commentary, .book, .plan
        ])
    }

    func testFiltersKeepChecksAndReloadUsesCurrentMembers() throws {
        let builtIn = module(.dictionary, "bundled", bundled: true)
        var library = ModuleLibrarySnapshot(
            modules: [module(.book, "book")],
            dictionarySeriesGroups: [dictionaries("Mixed", [builtIn, module(.dictionary, "old")])]
        )
        let original = library.sections()
        var selection = ModuleShareSelection()
        for row in original.flatMap(\.rows) { selection.toggle(row) }
        let hidden = library.sections(source: .bundled)
        let disabled = try XCTUnwrap(hidden.first?.rows.first)
        XCTAssertFalse(selection.contains(disabled))
        selection.toggle(disabled)
        XCTAssertFalse(selection.batch(in: hidden).canShare)
        XCTAssertFalse(selection.batch(in: hidden).canDelete)
        XCTAssertEqual(selection.batch(in: hidden).title, "Select Modules")
        XCTAssertEqual(selection.batch(in: library.sections(type: .book)).requests.map(\.moduleID), ["book"])
        XCTAssertEqual(selection.batch(in: library.sections(source: .user)).requests.map(\.moduleID), ["old", "book"])
        XCTAssertTrue(original.flatMap(\.rows).allSatisfy { selection.contains($0) })

        library.modules = []
        library.dictionarySeriesGroups = [dictionaries("Mixed", [builtIn, module(.dictionary, "new")])]
        selection.reconcile(with: library)
        let updated = selection.batch(in: library.sections())
        XCTAssertEqual(updated.requests.map(\.moduleID), ["new"])
        XCTAssertEqual(updated.deletions.map(\.moduleID), ["new"])
        XCTAssertEqual(updated.deleteTitle, "Delete “Mixed”?")
        XCTAssertEqual(selection.batch(in: original).requests.map(\.moduleID), ["old"])
        library.dictionarySeriesGroups = [dictionaries("Mixed", [builtIn])]
        selection.reconcile(with: library)
        XCTAssertFalse(selection.batch(in: original).canShare)
    }

    func testTitleCountsVisibleRowsAndShareCountsDistinctFiles() throws {
        let library = ModuleLibrarySnapshot(
            commentarySeriesGroups: [commentaries("Whole", ["one", "one", "one"]), commentaries("Parts", ["a", "b"])]
        )
        let sections = library.sections()
        let rows = try XCTUnwrap(sections.first?.rows)
        var selection = ModuleShareSelection()
        let empty = selection.batch(in: sections)
        XCTAssertEqual(empty.title, "Select Modules")
        XCTAssertFalse(empty.canShare)
        XCTAssertFalse(empty.canDelete)
        selection.toggle(try XCTUnwrap(rows.first))
        let single = selection.batch(in: sections)
        XCTAssertEqual(single.title, "1 Selected")
        XCTAssertEqual(single.deleteTitle, "Delete “Whole”?")
        XCTAssertEqual(single.name, "Whole")
        XCTAssertTrue(single.canShare)
        selection.toggle(try XCTUnwrap(rows.last))
        let many = selection.batch(in: sections)
        XCTAssertEqual(many.title, "2 Selected")
        XCTAssertEqual(many.deleteTitle, "Delete 2 Modules?")
        XCTAssertEqual(many.name, "3 modules")
        XCTAssertTrue(many.canShare)
        XCTAssertTrue(many.canDelete)
        XCTAssertEqual(selection.batch(in: library.sections(type: .book)).title, "Select Modules")
    }

    func testDeletionReportsEachFailureAndContinuesInOrder() async {
        let targets = ["A", "B", "C", "D"].map { ModuleDeletion(type: .book, moduleID: "id-\($0)", name: $0) }
        var attempted: [String] = []
        let failures = await ModuleDeletion.run(targets) { target in
            attempted.append(target.moduleID)
            if target.name == "A" || target.name == "C" {
                throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed \(target.moduleID)"])
            }
        }
        XCTAssertEqual(attempted, ["id-A", "id-B", "id-C", "id-D"])
        XCTAssertEqual(failures, ["Couldn't delete “A”: Failed id-A", "Couldn't delete “C”: Failed id-C"])
    }
}

/// Compile into a private library. No fixture is installed or synced.
final class ModuleSharingTests: XCTestCase {
    private struct Installed: ModuleSharing.InstalledFiles {
        func installedPlanFiles() -> [(id: String, filePath: String, fileHash: String?)] {
            [("reading", "recorded.lamp", nil), ("café", "first.lamp", nil), ("cafe\u{301}", "second.lamp", nil)]
        }
        func getAllTranslations(bundledOnly: Bool?) -> [TranslationModule] { [] }
        func getModule(id: String) -> Module? {
            // A module with a matching ID must not determine a quiz's filename.
            id == "questions" ? Module(id: id, type: .book, name: "Other", filePath: "other.lamp") : nil
        }
    }

    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: LampSyncDirectoryStore { LampSyncDirectoryStore(root: root.appendingPathComponent("library")) }
    private var out: URL { root.appendingPathComponent("out", isDirectory: true) }
    private let planPath = "Plans/recorded.lamp"
    private let quizPath = "Quizzes/questions.lamp"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        addTeardownBlock { [root] in try FileManager.default.removeItem(at: root) }
    }

    private func library(recorded: [String], from source: (any LampSyncRemoteStore)? = nil) -> ModuleSharing.Library {
        ModuleSharing.Library(store: source ?? store, recorded: recorded, installed: Installed(), folder: out)
    }

    @discardableResult
    private func compile(_ type: ModuleType, id: String, at path: String) throws -> Data {
        let source: String
        if type == .book {
            source = CompiledModuleLandingTests.bookNamingPictures(id: id)
        } else {
            source = try XCTUnwrap(CompiledModuleLandingTests.minimalSource(type, id: id))
        }
        let url = store.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The compiler requires an ID-based filename. Sync may record a different one.
        let compiled = root.appendingPathComponent("\(id).lamp")
        _ = try LampModuleCompiler().compile(data: Data(source.utf8), sourceFilename: "\(id).json", destinationURL: compiled)
        let bytes = try Data(contentsOf: compiled)
        try bytes.write(to: url)
        return bytes
    }

    @MainActor
    func testShareActions() {
        let allowed: Set<ModuleType> = [.translation, .dictionary, .commentary, .book, .plan, .quiz]
        XCTAssertEqual(Set(ModuleType.allCases.filter(ModuleSharing.canShare)), allowed)
        XCTAssertEqual(Set(ModuleType.allCases).subtracting(allowed), [.devotional, .notes, .highlights])
        for type in ModuleType.allCases {
            XCTAssertNil(ModuleSharePresenter.action(moduleID: "id", type: type, name: "Name", isBundled: true))
            let action = ModuleSharePresenter.action(moduleID: "id", type: type, name: "Name", isBundled: false)
            XCTAssertEqual(action != nil, allowed.contains(type), type.rawValue)
        }
    }

    func testPlanAndQuizFiles() async throws {
        let library = library(recorded: [planPath, quizPath, "Plans/first.lamp", "Plans/second.lamp"])
        XCTAssertEqual(try library.path(moduleID: "cafe\u{301}", type: .plan, name: "P"), "Plans/second.lamp")
        // The quiz names shape_plan as its plan, but lives under questions.
        for (type, id, path) in [(ModuleType.plan, "reading", planPath), (ModuleType.quiz, "questions", quizPath)] {
            let bytes = try compile(type, id: id, at: path)
            let result = try await ModuleSharing.prepare(moduleID: id, type: type, name: id, in: library)
            XCTAssertEqual(result.file.lastPathComponent, "\(id).lamp")
            let shared = try Data(contentsOf: result.file)
            XCTAssertEqual(shared, bytes)
            let identity = try LampPortableModuleInspector.inspect(compressedData: shared)
            XCTAssertEqual(identity.kind, type)
            XCTAssertEqual(identity.id, id)
            XCTAssertNil(result.media)
            XCTAssertNil(result.leftOut)
        }
    }

    private var requests: [ModuleSharing.Request] {
        [.init(moduleID: "reading", type: .plan, name: "Plan"),
         .init(moduleID: "questions", type: .quiz, name: "Quiz")]
    }

    func testOrderedBatchAndCleanup() async throws {
        try compile(.plan, id: "reading", at: planPath)
        try compile(.quiz, id: "questions", at: quizPath)
        let batch = try await ModuleSharing.prepare(requests, in: library(recorded: [quizPath, planPath]))
        XCTAssertEqual(batch.files.map(\.lastPathComponent), ["reading.lamp", "questions.lamp"])
        XCTAssertEqual(Set(batch.members.map { $0.prepared.folder }).count, 2)
        for (file, request) in zip(batch.files, requests) {
            let identity = try LampPortableModuleInspector.inspect(compressedData: Data(contentsOf: file))
            XCTAssertEqual(identity.id, request.moduleID)
            XCTAssertEqual(identity.kind, request.type)
        }
        batch.cleanup()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
    }

    func testBatchQuestion() throws {
        func member(_ name: String, _ omission: ModuleSharing.LeftOut?) -> (ModuleSharing.Request, ModuleSharing.Prepared) {
            (.init(moduleID: name, type: .commentary, name: name),
             .init(file: out.appendingPathComponent(name), folder: out, media: nil, leftOut: omission))
        }
        var count = LampModuleMediaExport()
        count.missing = 2
        count.notCarried = 1
        let loss = ModuleSharing.LeftOut.notAll(count, failed: 1)
        let original = ModuleSharing.question(loss)
        let first = member("Genesis", loss)
        let unaffected = member("Exodus", nil)
        let last = member("Leviticus", .unreadable)
        let single = try XCTUnwrap(ModuleSharing.PreparedBatch(members: [first]).question)
        XCTAssertEqual(single.title, original.title)
        XCTAssertEqual(single.message, original.message)
        XCTAssertNil(ModuleSharing.PreparedBatch(members: [unaffected, member("Numbers", nil)]).question)
        let one = try XCTUnwrap(ModuleSharing.PreparedBatch(members: [first, unaffected]).question)
        XCTAssertEqual(one.title, "Share Without Some Media Files?")
        XCTAssertEqual(one.message, "Genesis\n\(original.message)")
        let two = try XCTUnwrap(ModuleSharing.PreparedBatch(members: [first, unaffected, last]).question)
        XCTAssertEqual(two.title, one.title)
        XCTAssertEqual(two.message, "\(one.message)\n\nLeviticus\n\(ModuleSharing.question(.unreadable).message)")
    }

    @MainActor
    func testPresenterSharesAllFilesOrCleansUpOnCancel() async throws {
        let bookPath = "Books/pictures.lamp"
        try compile(.book, id: "pictures", at: bookPath)
        try compile(.plan, id: "reading", at: planPath)
        try compile(.quiz, id: "questions", at: quizPath)
        let library = library(recorded: [bookPath, planPath, quizPath])
        for decision in [nil, true, false] as [Bool?] {
            var selection = requests
            if decision != nil {
                selection[0] = .init(moduleID: "pictures", type: .book, name: "Pictures")
            }
            let batch = try await ModuleSharing.prepare(selection, in: library)
            let expected = selection.map { "\($0.moduleID).lamp" }
            var questions = 0
            var sheets = 0
            var finish: ((Bool, Error?) -> Void)?
            var shared = 0
            ModuleSharePresenter.offer(batch, onShared: { shared += 1 }) { question, answer in
                questions += 1
                XCTAssertTrue(question.message.hasPrefix("Pictures\n"))
                answer(decision == true)
            } present: { files, completion in
                sheets += 1
                XCTAssertEqual(files.map(\.lastPathComponent), expected)
                finish = completion
            }
            XCTAssertEqual(questions, decision == nil ? 0 : 1)
            XCTAssertEqual(sheets, decision == false ? 0 : 1)
            XCTAssertEqual(shared, 0)
            if decision != false {
                XCTAssertTrue(batch.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                finish?(true, nil)
                XCTAssertEqual(shared, 1)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
        }
    }

    @MainActor
    func testOfferReportsSuccessExactlyOnceAndCleansUpEveryOutcome() throws {
        let failure = ModuleSharing.Failure.noLibrary
        let outcomes: [(agreed: Bool, completed: Bool, error: Error?, successes: Int)] = [
            (false, false, nil, 0), (true, false, nil, 0), (true, false, failure, 0),
            (true, true, failure, 0), (true, true, nil, 1)
        ]
        for outcome in outcomes {
            var batch = ModuleSharing.PreparedBatch()
            for request in requests {
                let folder = out.appendingPathComponent(request.moduleID)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("\(request.moduleID).lamp")
                try Data().write(to: file)
                batch.members.append((request, .init(file: file, folder: folder, media: nil, leftOut: .unreadable)))
            }
            var questions = 0
            var sheets = 0
            var shared = 0
            var finish: ((Bool, Error?) -> Void)?
            ModuleSharePresenter.offer(batch, onShared: { shared += 1 }) { question, answer in
                questions += 1
                for request in requests { XCTAssertTrue(question.message.contains(request.name)) }
                answer(outcome.agreed)
                answer(true)
            } present: { files, completion in
                sheets += 1
                XCTAssertEqual(files, batch.files)
                finish = completion
            }
            XCTAssertEqual(questions, 1)
            XCTAssertEqual(sheets, outcome.agreed ? 1 : 0)
            XCTAssertEqual(shared, 0)
            if outcome.agreed {
                XCTAssertTrue(batch.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                let complete = try XCTUnwrap(finish)
                complete(outcome.completed, outcome.error)
                XCTAssertEqual(shared, outcome.successes)
                complete(true, nil)
            }
            XCTAssertEqual(shared, outcome.successes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
        }
    }

    private func dictionary(_ id: String, name: String) -> DisplayModule {
        DisplayModule(from: Module(id: id, type: .dictionary, name: name, filePath: "\(id).lamp"))
    }

    @MainActor
    func testDictionarySeriesRequests() {
        let first = dictionary("z", name: "First")
        let second = dictionary("a", name: "Second")
        let bundled = DisplayModule(id: "built-in", name: "Bundled", type: .dictionary, description: nil)
        func group(_ modules: [DisplayModule]) -> DictionarySeriesGroup {
            DictionarySeriesGroup(id: "user-group", seriesName: "Group", modules: modules)
        }
        for modules in [[first, second], [bundled, first, second, first]] {
            let series = group(modules)
            let requests = series.shareRequests
            XCTAssertEqual(requests.map(\.moduleID), ["z", "a"])
            XCTAssertEqual(requests.map(\.name), ["First", "Second"])
            XCTAssertEqual(requests.map(\.type), [.dictionary, .dictionary])
            XCTAssertNotNil(ModuleSharePresenter.seriesAction(name: series.displayName, requests: requests))
        }
        let builtIn = group([bundled])
        XCTAssertTrue(builtIn.shareRequests.isEmpty)
        XCTAssertNil(ModuleSharePresenter.seriesAction(name: builtIn.displayName, requests: builtIn.shareRequests))
    }

    func testCommentarySeriesRequests() {
        func series(_ ids: [String], bundled: Bool = false) -> CommentarySeriesGroup {
            let books = ids.enumerated().map { index, id in
                CommentaryBook(moduleId: id, bookNumber: index + 1)
            }
            return CommentarySeriesGroup(
                id: "user-group", seriesFull: "Group", seriesAbbrev: nil, books: books, isBundled: bundled,
                bookNamesByNumber: [1: "Genesis", 2: "Exodus", 3: "Leviticus"]
            )
        }
        let one = series(["whole", "whole"])
        XCTAssertEqual(one.shareRequests.map(\.moduleID), ["whole"])
        // One file of several volumes goes by the series' name.
        XCTAssertEqual(one.shareRequests.map(\.name), ["Group"])
        XCTAssertEqual(one.bookNames, "Genesis, Exodus")
        XCTAssertEqual(one.bookName(for: one.books[1]), "Exodus")
        let several = series(["z", "z", "a", "z"]).shareRequests
        XCTAssertEqual(several.map(\.moduleID), ["z", "a"])
        XCTAssertEqual(several.map(\.type), [.commentary, .commentary])
        XCTAssertEqual(several.map(\.name), ["Group", "Leviticus"])
        XCTAssertTrue(series(["built-in"], bundled: true).shareRequests.isEmpty)

        let spellings = ["café", "cafe\u{301}"]
        let distinct = series(spellings).shareRequests
        XCTAssertEqual(distinct.map { LampExactID($0.moduleID) }, spellings.map { LampExactID($0) })
        let anotherKind = ModuleSharing.Request(moduleID: "café", type: .dictionary, name: "Dictionary")
        XCTAssertEqual(ModuleSharing.Request.distinct(distinct + [anotherKind]).count, 3)
    }

    func testMissingSeriesMemberFailsTheShare() async throws {
        let series = DictionarySeriesGroup(id: "user-group", seriesName: "Group", modules: [
            dictionary("present", name: "First"), dictionary("missing", name: "Second")
        ])
        let path = "Dictionaries/present.lamp"
        try compile(.dictionary, id: "present", at: path)
        do {
            _ = try await ModuleSharing.prepare(series.shareRequests, in: library(recorded: [path]))
            XCTFail("Shared only the member still in the library")
        } catch {
            XCTAssertEqual(error as? ModuleSharing.Failure, .notInLibrary("Second"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
    }

    func testSecondFileFailureRemovesBothFolders() async throws {
        try compile(.plan, id: "reading", at: planPath)
        let library = library(recorded: [planPath, quizPath])
        func expectFailure(_ expected: ModuleSharing.Failure?) async throws {
            do {
                _ = try await ModuleSharing.prepare(requests, in: library)
                XCTFail("Shared an incomplete batch")
            } catch {
                if let expected {
                    XCTAssertEqual(error as? ModuleSharing.Failure, expected)
                } else {
                    XCTAssertTrue(error.localizedDescription.contains("Quiz"))
                }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
        }

        try await expectFailure(.notInLibrary("Quiz"))
        try compile(.quiz, id: "other", at: quizPath)
        try await expectFailure(.notThisModule("Quiz"))
        try Data("broken".utf8).write(to: store.root.appendingPathComponent(quizPath))
        try await expectFailure(nil)
    }

    private struct CancellingStore: LampSyncRemoteStore {
        let inner: LampSyncDirectoryStore
        let cancelAt: String

        func read(path: String, into url: URL) async throws -> LampSyncDownloadedFile? {
            let result = try await inner.read(path: path, into: url)
            if path == cancelAt {
                let parent = url.deletingLastPathComponent().deletingLastPathComponent()
                let folders = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                XCTAssertEqual(folders.count, 2)
                XCTAssertTrue(folders.contains {
                    FileManager.default.fileExists(atPath: $0.appendingPathComponent("out/reading.lamp").path)
                })
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return result
        }

        func list(directory: String) async throws -> [LampSyncRemoteEntry]? { try await inner.list(directory: directory) }
        func read(path: String) async throws -> LampSyncRemoteFile? { try await inner.read(path: path) }
        func revision(path: String) async throws -> String? { try await inner.revision(path: path) }
        func write(_ data: Data, to path: String, condition: LampSyncWriteCondition) async throws -> String? {
            try await inner.write(data, to: path, condition: condition)
        }
    }

    func testCancellationDuringSecondDownload() async throws {
        try compile(.plan, id: "reading", at: planPath)
        try compile(.quiz, id: "questions", at: quizPath)
        let source = CancellingStore(inner: store, cancelAt: quizPath)
        let library = library(recorded: [planPath, quizPath], from: source)
        let task = Task { [requests] in try await ModuleSharing.prepare(requests, in: library) }
        do {
            _ = try await task.value
            XCTFail("Shared after cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
    }

    func testUnrecordedOrMismatchedFiles() async throws {
        func expect(_ failure: ModuleSharing.Failure, recorded: [String]) async throws {
            do {
                _ = try await ModuleSharing.prepare(
                    moduleID: "questions", type: .quiz, name: "Quiz", in: library(recorded: recorded)
                )
                XCTFail("Shared a file without a matching library record and identity")
            } catch {
                XCTAssertEqual(error as? ModuleSharing.Failure, failure)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
        }

        try compile(.quiz, id: "questions", at: quizPath)
        try await expect(.notInLibrary("Quiz"), recorded: [])
        try compile(.plan, id: "questions", at: quizPath)
        try await expect(.notThisModule("Quiz"), recorded: [quizPath])
        try compile(.quiz, id: "another", at: quizPath)
        try await expect(.notThisModule("Quiz"), recorded: [quizPath])
    }
}

/// Pull to refresh waits for a pass that began after the pull, so the list
/// read after it has what other devices changed.
@MainActor
final class PullToRefreshSyncTests: XCTestCase {
    private final class Passes {
        var ended = 0
        var running = false
        var queued = 0
    }

    /// With no pass running, the pull's own pass is the one, and nothing more
    /// is asked for.
    func testAPullWithNoPassRunningRunsOne() async {
        let passes = Passes()
        var ran = 0
        await SyncCoordinator.passForRefresh(
            run: { ran += 1; passes.ended += 1 },
            queueAnother: { passes.queued += 1 },
            isRunning: { passes.running },
            passesEnded: { passes.ended },
            limit: .seconds(5), poll: .milliseconds(10)
        )
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(passes.queued, 0)
    }

    /// A poll's pass running when the pull comes may have read the library
    /// before the change: the pull asks for the one after it and waits for
    /// that one too, not just the one running.
    func testAPullDuringAPassWaitsForTheOneAfterIt() async {
        let passes = Passes()
        passes.running = true
        let ending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            passes.ended += 1
            try? await Task.sleep(for: .milliseconds(200))
            passes.ended += 1
            passes.running = false
        }
        await SyncCoordinator.passForRefresh(
            run: { throw SyncError.alreadyRunning },
            queueAnother: { passes.queued += 1 },
            isRunning: { passes.running },
            passesEnded: { passes.ended },
            limit: .seconds(5), poll: .milliseconds(10)
        )
        XCTAssertEqual(passes.queued, 1)
        XCTAssertEqual(passes.ended, 2, "The pull ended before the pass after the running one")
        await ending.value
    }

    /// Another sync starting, with no pass yet running, is one that began
    /// after the pull: its end is enough.
    func testAPullDuringASyncNotYetPassingWaitsForItsPass() async {
        let passes = Passes()
        let ending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            passes.ended += 1
        }
        let start = ContinuousClock.now
        await SyncCoordinator.passForRefresh(
            run: { throw SyncError.backendTransitionInProgress },
            queueAnother: { passes.queued += 1 },
            isRunning: { passes.running },
            passesEnded: { passes.ended },
            limit: .seconds(5), poll: .milliseconds(10)
        )
        XCTAssertEqual(passes.ended, 1)
        // Its pass's end let the pull go, not the limit.
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        await ending.value
    }

    /// A pass that never ends holds the pull only so long.
    func testAPullGivesUpWaitingAfterItsLimit() async {
        let passes = Passes()
        passes.running = true
        let start = ContinuousClock.now
        await SyncCoordinator.passForRefresh(
            run: { throw SyncError.alreadyRunning },
            queueAnother: { passes.queued += 1 },
            isRunning: { passes.running },
            passesEnded: { passes.ended },
            limit: .milliseconds(200), poll: .milliseconds(10)
        )
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(passes.queued, 1)
    }

    /// A pass that fails isn't waited out again.
    func testAPullWhosePassFailsDoesNotWait() async {
        let passes = Passes()
        await SyncCoordinator.passForRefresh(
            run: { throw SyncError.notConfigured },
            queueAnother: { passes.queued += 1 },
            isRunning: { passes.running },
            passesEnded: { passes.ended },
            limit: .seconds(5), poll: .milliseconds(10)
        )
        XCTAssertEqual(passes.queued, 0)
    }
}

/// A writing's saves, one after another.
@MainActor
final class WritingSaveLineTests: XCTestCase {
    /// A save asked for while another runs waits for it, then runs: it used
    /// to be dropped, and with it what was typed after the running save took
    /// its text.
    func testASaveAskedForWhileAnotherRunsRunsAfterIt() async {
        let line = WritingSaveLine()
        var order: [String] = []
        let (gate, open) = AsyncStream<Void>.makeStream()
        let first = line.enqueue {
            order.append("first began")
            for await _ in gate { break }
            order.append("first ended")
            return .saved(1)
        }
        while order.isEmpty { await Task.yield() }
        // In line, asked for while the first is held.
        let second = line.enqueue {
            order.append("second")
            return .saved(2)
        }
        XCTAssertTrue(line.isBusy)
        XCTAssertEqual(order, ["first began"])

        open.yield(())
        let secondOutcome = await second.value
        let firstOutcome = await first.value
        XCTAssertEqual(order, ["first began", "first ended", "second"])
        XCTAssertEqual(firstOutcome, .saved(1))
        XCTAssertEqual(secondOutcome, .saved(2))
        XCTAssertFalse(line.isBusy)
    }

    /// The write as the view goes isn't made over text a save took later and
    /// has stored: it would put the older text back.
    func testAnEarlierSnapshotIsSupersededByALaterOneStored() {
        let line = WritingSaveLine()
        let asTheViewWent = line.takeSnapshot()
        let autosave = line.takeSnapshot()
        XCTAssertFalse(line.isSuperseded(asTheViewWent))

        line.stored(autosave, as: 90)
        XCTAssertTrue(line.isSuperseded(asTheViewWent))
        XCTAssertFalse(line.isSuperseded(autosave))
        XCTAssertEqual(line.storedRevision, 90)
        // An older save finishing last doesn't move either back.
        line.stored(asTheViewWent, as: 80)
        XCTAssertEqual(line.storedRevision, 90)
        XCTAssertTrue(line.isSuperseded(asTheViewWent))
    }

    /// Waiting for the line waits for every save in it.
    func testDrainedWaitsForEverySaveInLine() async {
        let line = WritingSaveLine()
        let (gate, open) = AsyncStream<Void>.makeStream()
        var done = 0
        line.enqueue {
            for await _ in gate { break }
            done += 1
            return .saved(1)
        }
        line.enqueue {
            done += 1
            return .saved(2)
        }
        let waiter = Task { @MainActor in
            await line.drained()
            return done
        }
        open.yield(())
        let doneWhenDrained = await waiter.value
        XCTAssertEqual(doneWhenDrained, 2)
        XCTAssertFalse(line.isBusy)
    }
}

/// A writing's controls in the reader's More menu, beside a tool panel.
@MainActor
final class PanelWritingMenuTests: XCTestCase {
    /// Switching writings, the old view goes after the new one has put its
    /// controls up: its going mustn't take the new one's with it.
    func testAWritingGoingAwayLeavesTheNextOnesControls() {
        let menu = PanelWritingMenu()
        let first = UUID(), second = UUID()
        var left: [String] = []
        menu.publish([.init(id: "first", items: [])], leave: { left.append("first") }, by: first)
        menu.publish([.init(id: "second", items: [])], leave: { left.append("second") }, by: second)

        menu.withdraw(by: first)
        XCTAssertEqual(menu.sections.map(\.id), ["second"])
        // The panel's back button leaves the writing in front.
        menu.leave?()
        XCTAssertEqual(left, ["second"])

        menu.withdraw(by: second)
        XCTAssertTrue(menu.sections.isEmpty)
        XCTAssertNil(menu.leave)
    }
}

/// A note saved, deleted or chosen on the phone is dated by core's stamp,
/// as on the Mac: after the copy and any deletion it follows, and recorded
/// in the deletion ledger as itself. A note dated ten minutes ahead of the
/// clock stands in for one synced from a device whose clock is fast.
final class NoteSaveStampTests: XCTestCase {
    private let database = ModuleDatabase.shared
    private let ahead = Int(Date().timeIntervalSince1970) + 600
    private let verse = 43_011_035
    private var moduleID = ""

    override func setUpWithError() throws {
        moduleID = "note-stamp-\(UUID().uuidString)"
        try database.saveModule(Module(
            id: moduleID, type: .notes, name: "My Notes", filePath: "\(moduleID).lamp", isEditable: true
        ))
        let moduleID = moduleID
        addTeardownBlock {
            try? ModuleDatabase.shared.write { db in
                try db.execute(sql: "DELETE FROM note_entries WHERE module_id = ?", arguments: [moduleID])
            }
            try? ModuleDatabase.shared.deleteModule(id: moduleID)
        }
    }

    private func note(_ text: String, id: String? = nil, modified: Int? = nil) -> NoteEntry {
        NoteEntry(
            id: id ?? NoteEntry.panelID(moduleId: moduleID, verseId: verse), moduleId: moduleID, verseId: verse,
            title: nil, content: text, verseRefs: nil, lastModified: modified, footnotes: nil
        )
    }

    /// Stored as sync carries it in: its own second, and no presence here.
    private func carriedIn(_ entry: NoteEntry) throws {
        try database.write { db in try entry.insert(db) }
    }

    private func stored(_ id: String) throws -> NoteEntry? {
        try database.read { db in try NoteEntry.fetchOne(db, key: id) }
    }

    private func ledgerEntry(_ id: String) throws -> LampPersonalDeletionLedger.Entry? {
        try database.read { try ModuleDatabase.personalDeletionLedger(in: $0) }.entry(.note, id)
    }

    /// Dated by the clock alone, an edit of a note dated ahead went in older
    /// than it, and a device still holding it kept it at the merge.
    func testAPanelEditOfANoteDatedAheadIsStoredAfterIt() throws {
        let theirs = note("Theirs.", modified: ahead)
        try carriedIn(theirs)
        var mine = theirs
        mine.content = "Mine."
        try database.saveChapterNotes([mine], base: [theirs], moduleId: moduleID, book: 43, chapter: 11)

        let saved = try XCTUnwrap(stored(theirs.id))
        XCTAssertEqual(saved.content, "Mine.")
        XCTAssertEqual(saved.lastModified, ahead + 1)
        let presence = try XCTUnwrap(ledgerEntry(theirs.id)?.presentSince)
        XCTAssertGreaterThanOrEqual(presence, Int64(ahead + 1) * 1_000, "recorded as the second it is stored as")
    }

    /// A note dated ahead and taken out of the panel is deleted by the ledger:
    /// by the clock alone, the deletion fell inside that note's second, which
    /// the ledger reads as before the save.
    func testANoteDatedAheadTakenOutIsDeletedByTheLedger() throws {
        let theirs = note("Theirs.", modified: ahead)
        try carriedIn(theirs)
        try database.saveChapterNotes([], base: [theirs], moduleId: moduleID, book: 43, chapter: 11)

        XCTAssertNil(try stored(theirs.id))
        XCTAssertEqual(try ledgerEntry(theirs.id)?.isDeleted(itemModified: ahead), true)
    }

    /// A note imported from Markdown, which gives it no time, is dated as a
    /// save made here, after the note it replaces. Dated by the clock, as
    /// before, a re-import over a note dated ahead went in older than it.
    func testAMarkdownImportOverANoteDatedAheadIsStoredAfterIt() async throws {
        try carriedIn(note("Theirs.", modified: ahead))
        let markdown = """
        # My Notes

        ## John

        ### Chapter 11

        #### 11:35

        Mine.
        """
        _ = try await NotesImportExportManager.shared.importNotesFromMarkdownString(markdown, moduleId: moduleID)
        let saved = try XCTUnwrap(stored(NoteEntry.panelID(moduleId: moduleID, verseId: verse)))
        XCTAssertTrue(saved.content.contains("Mine."))
        XCTAssertEqual(saved.lastModified, ahead + 1)
    }

    /// A note the panel adds where its module has none is inserted, never
    /// saved over: a note in another module can hold the same id (two
    /// modules both called "Personal Notes"), and it is not this one.
    func testANewPanelNoteNeverWritesOverAnotherModulesNote() throws {
        let otherModule = "note-stamp-other-\(UUID().uuidString)"
        let id = NoteEntry.panelID(moduleId: moduleID, verseId: verse)
        try database.saveModule(Module(
            id: otherModule, type: .notes, name: "Personal Notes", filePath: "\(otherModule).lamp", isEditable: true
        ))
        addTeardownBlock {
            try? ModuleDatabase.shared.write { db in
                try db.execute(sql: "DELETE FROM note_entries WHERE module_id = ?", arguments: [otherModule])
            }
            try? ModuleDatabase.shared.deleteModule(id: otherModule)
        }
        var theirs = note("In another module.", id: id, modified: 1_700_000_000)
        theirs.moduleId = otherModule
        try carriedIn(theirs)

        XCTAssertThrowsError(try database.saveChapterNotes(
            [note("Mine.", id: id)], base: [], moduleId: moduleID, book: 43, chapter: 11
        ))
        let kept = try XCTUnwrap(stored(id))
        XCTAssertEqual(kept.moduleId, otherModule)
        XCTAssertEqual(kept.content, "In another module.")
    }

    /// Each conflict choice is dated now, after both copies, and recorded
    /// present at that time, so a deletion made just after it, even by the
    /// clock alone, deletes it. Dated a second ahead with its presence at
    /// the clock, as before, such a deletion lost.
    func testEachNoteChoiceIsDatedNowAndDeletedByALaterDeletion() throws {
        for resolution in [ConflictResolution.keepLocal, .keepCloud, .keepBoth] {
            // Both copies dated ahead of the clock and of the row stored
            // here: the choice comes after them, or the next pass raises the
            // same disagreement again.
            let id = NoteEntry.panelID(moduleId: moduleID, verseId: verse)
            try database.write { db in try db.execute(sql: "DELETE FROM note_entries WHERE id = ?", arguments: [id]) }
            try carriedIn(note("Stored here.", modified: 1_700_000_000))
            let aheadConflict = NoteConflict(
                id: String(verse), verseId: verse,
                localEntry: note("Written here.", modified: ahead), cloudEntry: note("Written there.", modified: ahead)
            )
            try ModuleSyncManager.shared.saveNoteChoice(aheadConflict, resolution: resolution, moduleId: moduleID)
            XCTAssertEqual(try stored(id)?.lastModified, ahead + 1, "after both copies: \(resolution)")
        }
        for (index, resolution) in [ConflictResolution.keepLocal, .keepCloud, .keepBoth].enumerated() {
            // A verse of its own, so no earlier case's presence stands in.
            let verse = self.verse + 100 + index
            let id = NoteEntry.panelID(moduleId: moduleID, verseId: verse)
            func note(_ text: String, modified: Int) -> NoteEntry {
                NoteEntry(id: id, moduleId: moduleID, verseId: verse, title: nil, content: text,
                          verseRefs: nil, lastModified: modified, footnotes: nil)
            }
            let here = note("Written here.", modified: 1_700_000_000)
            try carriedIn(here)
            let conflict = NoteConflict(
                id: String(verse), verseId: verse,
                localEntry: here, cloudEntry: note("Written there.", modified: 1_700_000_000)
            )
            let before = Int(Date().timeIntervalSince1970)
            try ModuleSyncManager.shared.saveNoteChoice(conflict, resolution: resolution, moduleId: moduleID)
            let after = Int(Date().timeIntervalSince1970)

            let second = try XCTUnwrap(stored(id)?.lastModified, "\(resolution)")
            if before == after {
                XCTAssertEqual(second, before, "dated now, not ahead of the clock: \(resolution)")
            } else {
                XCTAssertLessThanOrEqual(second, after, "dated now, not ahead of the clock: \(resolution)")
            }
            var ledger = try database.read { try ModuleDatabase.personalDeletionLedger(in: $0) }
            let presence = try XCTUnwrap(ledger.entry(.note, id)?.presentSince)
            XCTAssertGreaterThanOrEqual(presence, Int64(second) * 1_000, "\(resolution)")
            // A deletion by the clock just after the choice deletes it.
            ledger.recordDeletion(.note, id, at: max(presence, ModuleDatabase.nowMilliseconds()) + 1)
            XCTAssertTrue(ledger.isDeleted(.note, id, itemModified: second), "\(resolution)")
        }
    }
}

/// The held payload is just a token. No file, installed library or sync
/// service participates in these tests.
final class ModuleImportQueueTests: XCTestCase {
    private typealias Queue = ModuleImportQueue<Int>
    private let a = URL(fileURLWithPath: "/A.lamp")
    private let b = URL(fileURLWithPath: "/B.json")
    private let c = URL(fileURLWithPath: "/C.lamp")
    private var queue = Queue()

    private func read(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        guard case .read(let next) = queue.next() else {
            return XCTFail("Expected a read", file: file, line: line)
        }
        XCTAssertEqual(next, url, file: file, line: line)
    }

    private func question(file: StaticString = #filePath, line: UInt = #line) throws -> ModuleReplacementQuestion {
        let action = queue.next()
        guard case .ask(let prompt) = action else {
            throw MissingAction.expectedQuestion
        }
        XCTAssertNil(queue.next(), "Only one question at a time", file: file, line: line)
        return prompt
    }

    private func replace(_ token: Int, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case .replace(let held, let label) = queue.next() else {
            return XCTFail("Expected a replacement", file: file, line: line)
        }
        XCTAssertEqual(held, token, file: file, line: line)
        XCTAssertEqual(label, name, file: file, line: line)
        XCTAssertNil(queue.next(), "Replacement still in flight", file: file, line: line)
    }

    private enum MissingAction: Error { case expectedQuestion, expectedSummary }

    private func finish() throws -> ModuleImportSummary {
        guard case .finished(let result) = queue.next() else { throw MissingAction.expectedSummary }
        XCTAssertNil(queue.next(), "Report the batch just once")
        return result
    }

    func testFIFOIncludesMidReadArrivalsAndRepeatedURLs() throws {
        XCTAssertNil(queue.next())
        queue.enqueue(a)
        queue.enqueue(b)
        read(a)
        queue.enqueue(a)
        XCTAssertNil(queue.next())
        queue.record(.imported("First", type: "Book", media: .init()))
        read(b)
        queue.record(.imported("Second", type: "Book", media: .init()))
        read(a)
        queue.record(.imported("Third", type: "Book", media: .init()))
        let summary = try finish()
        XCTAssertEqual(summary.confirmation?.title, "Imported 3 Modules")
        XCTAssertEqual(summary.confirmation?.message, "First, Second, Third")
        XCTAssertNil(summary.failureMessage)
    }

    func testLaunchStaggerCannotSplitOrReorderABatch() throws {
        let first = queue.reserve(a)
        let second = queue.reserve(b)
        queue.enqueue(c) // Already open, before the first staggered callback.
        XCTAssertNil(queue.next())
        queue.deliver(first)
        read(a)
        queue.record(.duplicate("A", 1))
        XCTAssertNil(queue.next())
        queue.deliver(second)
        read(b)
        queue.record(.duplicate("B", 2))
        read(c)
        queue.record(.duplicate("C", 3))
        let prompt = try question()
        XCTAssertTrue(prompt.multiple)
        XCTAssertEqual(prompt.title, "Replace 3 Modules?")
        XCTAssertEqual(prompt.message, "Already installed: A, B and C. Replace them with the copies you received?")
        XCTAssertEqual(prompt.replaceTitle, "Replace All")
        queue.answer(.keep)
        XCTAssertNil(try finish().confirmation)
    }

    func testOneDuplicateAndSingleFileConfirmations() throws {
        queue.enqueue(a)
        read(a)
        queue.record(.duplicate("Atlas", 7))
        let prompt = try question()
        XCTAssertFalse(prompt.multiple)
        XCTAssertEqual(prompt.title, "Replace “Atlas”?")
        XCTAssertEqual(prompt.message, "It's already installed. Replace it with the copy you received?")
        XCTAssertEqual(prompt.replaceTitle, "Replace")
        queue.answer(.replace)
        replace(7, "Atlas")
        queue.record(.replaced("Atlas", type: "Book", media: .init()))
        let replaced = try finish()
        XCTAssertEqual(replaced.confirmation?.title, "Updated “Atlas”")
        XCTAssertEqual(replaced.confirmation?.message, "Book · ready to use")

        queue.enqueue(b)
        read(b)
        queue.record(.imported("Maps", type: "Book", media: .init()))
        XCTAssertEqual(try finish().confirmation?.title, "Imported “Maps”")
        queue.enqueue(c)
        read(c)
        queue.record(.imported(nil, type: "Commentary", media: .init()))
        XCTAssertEqual(try finish().confirmation?.title, "Commentary Imported")
    }

    func testChooseEachWalksHeldCopiesAndCountsOnlyReplacements() throws {
        queue.enqueue(a)
        queue.enqueue(b)
        queue.enqueue(c)
        read(a)
        queue.record(.duplicate("A", 1))
        read(b)
        queue.record(.duplicate("B", 2))
        read(c)
        queue.record(.duplicate("C", 3))
        XCTAssertEqual(try question().names, ["A", "B", "C"])
        queue.answer(.chooseEach)
        XCTAssertEqual(try question().title, "Replace “A”?")
        queue.answer(.replace)
        replace(1, "A")
        queue.record(.replaced("A", type: "Book", media: .init()))
        XCTAssertEqual(try question().title, "Replace “B”?")
        queue.enqueue(a)
        queue.enqueue(b)
        queue.answer(.keep)
        read(a)
        queue.record(.duplicate("D", 4))
        read(b)
        queue.record(.duplicate("E", 5))
        XCTAssertEqual(try question().title, "Replace “C”?")
        queue.answer(.replace)
        replace(3, "C")
        queue.record(.replaced("C", type: "Book", media: .init()))
        XCTAssertEqual(try question().names, ["D", "E"], "Later files get their own group")
        queue.answer(.keep)
        let summary = try finish()
        XCTAssertEqual(summary.confirmation?.title, "Updated 2 Modules")
        XCTAssertEqual(summary.confirmation?.message, "A, C")
    }

    func testReplaceAllCoversOnlyTheQuestionAndNewArrivalsJoinTheSummary() throws {
        queue.enqueue(a)
        queue.enqueue(b)
        read(a)
        queue.record(.duplicate("A", 1))
        read(b)
        queue.record(.duplicate("B", 2))
        XCTAssertEqual(try question().message, "Already installed: A and B. Replace them with the copies you received?")
        queue.enqueue(a)
        XCTAssertNil(queue.next())
        queue.answer(.replace)
        replace(1, "A")
        queue.enqueue(c)
        queue.record(.replaced("A", type: "Book", media: .init()))
        replace(2, "B")
        queue.record(.replaced("B", type: "Book", media: .init()))
        read(a)
        queue.record(.duplicate("Another A", 3))
        read(c)
        queue.record(.imported("C", type: "Book", media: .init()))
        XCTAssertEqual(try question().title, "Replace “Another A”?")
        queue.answer(.keep)
        let summary = try finish()
        XCTAssertEqual(summary.confirmation?.title, "Imported 1, updated 2")
        XCTAssertEqual(summary.confirmation?.message, "A, B, C")
    }

    func testWritingPausesReadsAndQuestionsUntilDismissal() throws {
        queue.enqueue(a)
        queue.enqueue(b)
        read(a)
        queue.record(.writingShown)
        XCTAssertNil(queue.next())
        queue.writingDismissed()
        read(b)
        queue.record(.duplicate("B", 2))
        queue.enqueue(c)
        read(c)
        queue.record(.writingShown)
        XCTAssertNil(queue.next())
        queue.writingDismissed(imported: 1, into: "Journal")
        XCTAssertEqual(try question().title, "Replace “B”?")
        queue.answer(.keep)
        let summary = try finish()
        XCTAssertEqual(summary.confirmation?.title, "Writing imported")
        XCTAssertEqual(summary.confirmation?.message, "Now in Journal")
    }

    func testReadWritingAndReplacementFailuresAreReportedOnceAndDoNotStopWork() throws {
        for url in [a, b, c, a, b] { queue.enqueue(url) }
        read(a)
        queue.record(.failed("Bad\ndata"))
        read(b)
        queue.record(.duplicate("B", 2))
        read(c)
        queue.record(.writingShown)
        queue.writingDismissed(failure: "Save failed")
        read(a)
        queue.record(.duplicate("A", 4))
        read(b)
        queue.record(.imported("New", type: "Book", media: .init()))
        _ = try question()
        queue.answer(.replace)
        replace(2, "B")
        queue.record(.failed("No space"))
        replace(4, "A")
        queue.record(.replaced("A", type: "Book", media: .init()))
        let summary = try finish()
        XCTAssertEqual(summary.failureMessage, """
            Couldn't import “A.lamp”: Bad data
            Couldn't import “C.lamp”: Save failed
            Couldn't import “B.json”: No space
            """)
        XCTAssertEqual(summary.confirmation?.title, "Imported 1, updated 1")
        XCTAssertEqual(summary.confirmation?.message, "New, A")
        queue.enqueue(c)
        read(c)
        queue.record(.failed("Unreadable"))
        let failed = try finish()
        XCTAssertNil(failed.confirmation)
        XCTAssertEqual(failed.failureMessage, "Couldn't import “C.lamp”: Unreadable")
    }

    func testKeepReleasesHeldCopiesBeforeLaterReads() {
        final class Copy {}
        var pending = ModuleImportQueue<Copy>()
        weak var held: Copy?
        pending.enqueue(a)
        guard case .read = pending.next() else { return XCTFail("Expected a read") }
        do {
            let copy = Copy()
            held = copy
            pending.record(.duplicate("Atlas", copy))
        }
        guard case .ask = pending.next() else { return XCTFail("Expected a question") }
        XCTAssertNotNil(held)
        pending.enqueue(b)
        pending.answer(.keep)
        XCTAssertNil(held)
    }

    func testMixedWritingAndModuleBatchHasOneConfirmation() throws {
        queue.enqueue(a)
        queue.enqueue(b)
        read(a)
        queue.record(.writingShown)
        queue.writingDismissed(imported: 2, into: "Journal")
        read(b)
        queue.record(.imported("Atlas", type: "Book", media: .init()))
        let summary = try finish()
        XCTAssertEqual(summary.confirmation?.title, "Imported 1 Module")
        XCTAssertEqual(summary.confirmation?.message, "Atlas\n2 writings imported, now in Journal")
    }

    func testIdleOnlyWhenNothingIsWaitingOrBeingAsked() throws {
        XCTAssertTrue(queue.isIdle)
        queue.enqueue(a)
        XCTAssertFalse(queue.isIdle)
        read(a)
        queue.record(.duplicate("Atlas", 1))
        guard case .ask = queue.next() else { return XCTFail("Expected a question") }
        XCTAssertFalse(queue.isIdle)
        queue.answer(.keep)
        _ = try finish()
        XCTAssertTrue(queue.isIdle)
    }

    func testOneModuleBesideAFailureOrKeptCopyKeepsItsOwnWording() throws {
        queue.enqueue(a)
        queue.enqueue(b)
        read(a)
        queue.record(.imported("Atlas", type: "Book", media: .init()))
        read(b)
        queue.record(.failed("Unreadable"))
        let summary = try finish()
        XCTAssertEqual(summary.confirmation?.title, "Imported “Atlas”")
        XCTAssertEqual(summary.confirmation?.message, "Book · ready to use")
        XCTAssertNotNil(summary.failureMessage)
    }

    func testLongNamesAreShortenedWithoutSplittingCharacters() throws {
        queue.enqueue(a)
        queue.enqueue(b)
        read(a)
        queue.record(.imported(String(repeating: "👩🏽‍💻", count: 101), type: "Book", media: .init()))
        read(b)
        queue.record(.imported("Atlas", type: "Book", media: .init()))
        XCTAssertEqual(try finish().confirmation?.message, String(repeating: "👩🏽‍💻", count: 99) + "…")
    }
}

final class LibraryConversionPreflightTests: XCTestCase {
    private typealias Preflight = LibraryConversionPreflight
    private let launchKinds = Preflight.kinds + PersonalConversionPreflight.kinds
    private let source = UserModulesFixture.source
    private let other = UserModulesFixture.otherSource

    private func settled() throws -> ModuleDatabase {
        let store = try UserModulesFixture.settled(in: self, editableBook: false)
        var records = LampSyncFileRecords()
        for path in [
            "Quizzes/review.lamp", "Quizzes/practice.lamp", "Plans/start.lamp",
            "Dictionaries/roots.lamp", "Dictionaries/terms.lamp", "Books/guide.lamp",
            "Commentaries/beginnings.lamp", "Commentaries/origins.lamp", "Translations/HEB1.lamp"
        ] {
            records.recordInstall(path, in: source, revision: "installed", digest: nil)
        }
        try store.saveLibraryRecords(records, source: source)
        return store
    }

    private func reports(
        _ store: ModuleDatabase, available: Int64 = .max, server: Preflight.Server? = nil
    ) throws -> [Preflight.Report] {
        var reports = try Preflight.read(store, source: source, availableBytes: available)
        if let server {
            for index in reports.indices { reports[index].checkServer(server) }
        }
        return reports
    }

    private let webdav = SyncSettings(
        backend: .webdav, webdavURL: "https://fixture.invalid/Lamp", webdavUsername: "reader"
    )

    private func launch(_ modules: URL, with settings: SyncSettings) -> [Preflight.LogLine] {
        var lines: [Preflight.LogLine] = []
        Preflight.atLaunch(modules: modules, settings: settings, availableBytes: { _ in .max },
                           stdout: { _ in }, log: { lines.append($0) })
        for line in lines {
            let text = [line.publicText, line.moduleID, line.path].compactMap { $0 }.joined(separator: " ")
            XCTAssertFalse(text.contains("fixture.invalid"), text)
            XCTAssertFalse(text.contains("reader"), text)
            XCTAssertLessThan(text.utf8.count, 768, text)
        }
        return lines
    }

    func testLaunchSource() {
        XCTAssertNil(Preflight.librarySource(for: .default))
        XCTAssertEqual(Preflight.librarySource(for: SyncSettings(backend: .icloudDrive)), ICloudLibraryStorage.librarySource)
        XCTAssertEqual(Preflight.librarySource(for: webdav), source)
    }

    func testLaunchUsesActiveEndpointAndReportsTemporaryBlockers() throws {
        let store = try UserModulesFixture.make(in: self)
        try store.write { db in
            try db.execute(sql: """
                UPDATE sync_file_records SET pending_revision = 'waiting'
                WHERE source = ? AND path = 'Plans/start.lamp'
                """, arguments: [source])
        }
        let lines = launch(store.fileURL, with: webdav)
        let summaries = lines.map(\.publicText).filter { $0.contains(" count=") }
        XCTAssertEqual(summaries.count, launchKinds.count)
        for (kind, line) in zip(Preflight.kinds, summaries) {
            XCTAssertTrue(line.hasPrefix("LIBRARY PREFLIGHT \(kind.rawValue) count="))
            XCTAssertNotNil(line.range(
                of: #" count=\d+ neededBytes=\d+ availableBytes=\#(Int64.max) blockers=\S+ source=webdav ms=\d+ "#,
                options: .regularExpression
            ), line)
            let revision = kind == .plan ? ",pendingRevision" : ""
            let editable = kind == .book ? ",editableBook" : ""
            XCTAssertTrue(line.contains(" blockers=backendTransition\(editable),hasStoredWork,pendingManifestChange,pendingPublication\(revision) "))
            XCTAssertTrue(line.contains(" settlesByPass=hasStoredWork,pendingManifestChange,pendingPublication\(revision) "))
        }
        let quiz = try XCTUnwrap(summaries.first)
        XCTAssertTrue(quiz.contains(" noRecord=1 needsPass=1 editableBooks=0 notSynced=0"))
        XCTAssertTrue(quiz.hasSuffix(" notSynced=0 needsPassMeaning=unknownUntilPass"))
        XCTAssertEqual(lines.filter { $0.moduleID == "practice" }.map(\.publicText),
                       ["LIBRARY PREFLIGHT quiz module noRecord"])
        XCTAssertTrue(lines.contains(.init(publicText: "LIBRARY PREFLIGHT plan module pendingRevision", moduleID: "start")))
        XCTAssertTrue(lines.contains(.init(publicText: "LIBRARY PREFLIGHT book module editableBook noRecord", moduleID: "guide")))
        XCTAssertFalse(lines.contains { $0.publicText.contains("guide") || $0.publicText.contains("practice") })

        let cloud = launch(store.fileURL, with: SyncSettings(backend: .icloudDrive)).map(\.publicText)
        let local = launch(store.fileURL, with: .default).map(\.publicText)
        XCTAssertTrue(cloud.contains { $0.contains("quiz count=2") && $0.contains(" source=icloud ")
            && $0.contains(" noRecord=2 needsPass=2 ") })
        XCTAssertTrue(local.contains { $0.contains("quiz count=2") && $0.contains(" source=none ")
            && $0.contains(" settlesByPass=none noRecord=0 needsPass=0 ") })
        XCTAssertFalse(local.contains { $0.contains("needsPassMeaning=") || $0.hasPrefix("LIBRARY PREFLIGHT quiz module ") })
    }

    func testLaunchFailureDoesNotCreateDatabaseOrLogEndpoint() throws {
        let store = try UserModulesFixture.empty(in: self)
        let missing = store.fileURL.deletingLastPathComponent().appendingPathComponent("fixture.invalid-reader.db")
        let lines = launch(missing, with: webdav).map(\.publicText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertEqual(lines.count, launchKinds.count)
        for (kind, line) in zip(launchKinds, lines) {
            XCTAssertTrue(line.hasPrefix("LIBRARY PREFLIGHT \(kind.rawValue) readFailed="), line)
            XCTAssertTrue(line.contains(" source=webdav ms="), line)
        }
    }

    func testLaunchListsEachModuleOnceEvenWithLongBlockerLists() throws {
        let store = try UserModulesFixture.empty(in: self)
        let ids = (1...100).map { "reading-plan-\($0)" }
        try store.write { db in
            for id in ids {
                try db.execute(sql: "INSERT INTO plans (duration, id, name, file_path) VALUES (1, ?, 'Plan', 'wrong.lamp')",
                               arguments: [id])
            }
            let long = String(repeating: "字", count: 500)
            try db.execute(sql: "INSERT INTO plans (duration, id, name, file_path) VALUES (1, ?, 'Plan', ?)",
                           arguments: [long, long])
        }
        let lines = launch(store.fileURL, with: webdav).filter { $0.publicText.hasPrefix("LIBRARY PREFLIGHT plan ") }
        let summary = try XCTUnwrap(lines.first?.publicText)
        XCTAssertTrue(summary.contains(" count=101 "))
        XCTAssertTrue(summary.contains(" blockers=pathMismatch "))
        XCTAssertTrue(summary.contains(" noRecord=101 needsPass=101 "))
        XCTAssertFalse(lines.contains { $0.publicText.contains("reading-plan-") || $0.publicText.contains("wrong.lamp") })
        XCTAssertEqual(lines.count, 102)
        for id in ids {
            XCTAssertTrue(lines.contains(.init(publicText: "LIBRARY PREFLIGHT plan module pathMismatch noRecord",
                                               moduleID: id, path: "Plans/wrong.lamp")))
        }
    }

    private func storeWithPrivatePlan() throws -> ModuleDatabase {
        let store = try UserModulesFixture.empty(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO plans (duration, id, name, file_path) VALUES (1, 'My Plan noRecord=1,%', 'Plan', 'a b=1,%\n.lamp')
                """)
        }
        return store
    }

    func testLaunchPrintsOnlyPublicKindSummaries() throws {
        let store = try storeWithPrivatePlan()
        var printed: [String] = []
        var logged: [Preflight.LogLine] = []
        Preflight.atLaunch(modules: store.fileURL, settings: webdav, availableBytes: { _ in .max },
                           stdout: { printed.append($0) }, log: { logged.append($0) })
        XCTAssertEqual(printed.count, launchKinds.count)
        XCTAssertEqual(printed, logged.map(\.publicText).filter { $0.contains(" count=") })
        for line in printed {
            XCTAssertFalse(line.contains("My") || line.contains("Plans/") || line.contains(".lamp"))
            XCTAssertFalse(line.contains("fixture.invalid") || line.contains("reader"))
        }
    }

    func testLaunchKeepsEncodedIDAndPathOutOfPublicFlags() throws {
        let store = try storeWithPrivatePlan()
        let lines = launch(store.fileURL, with: .default)
        XCTAssertEqual(lines.filter { $0.moduleID != nil }, [
            .init(publicText: "LIBRARY PREFLIGHT plan module invalidID pathMismatch",
                  moduleID: "My%20Plan%20noRecord%3D1%2C%25", path: "Plans/a%20b%3D1%2C%25%0A.lamp")
        ])
        XCTAssertFalse(lines.contains { $0.publicText.contains("My") || $0.publicText.contains("Plans/") })
    }

    func testLaunchStartsOnceAfterSplashWithoutWaiting() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("Lamp Bible/LampBibleApp.swift"), encoding: .utf8)
        let scan = try String(contentsOf: root.appendingPathComponent("Lamp Bible/Data/Sync/LibraryConversionPreflight.swift"),
                              encoding: .utf8)
        let ready = try XCTUnwrap(app.range(of: "isReady = true"))
        XCTAssertFalse(app[..<ready.lowerBound].contains("LibraryConversionPreflight"))
        XCTAssertEqual(app.components(separatedBy: "LibraryConversionPreflight").count, 2)
        XCTAssertTrue(app[ready.upperBound...].split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == "_ = LibraryConversionPreflight.launchTask"
        })
        XCTAssertTrue(scan.contains("static let launchTask: Void = DispatchQueue.global(qos: .utility).async"))
        let loaded = try XCTUnwrap(scan.range(of: "await PhoneLibrary.launchTask.value"))
        let started = try XCTUnwrap(scan.range(of: "atLaunch(modules: modules, settings: settings)"))
        XCTAssertLessThan(loaded.upperBound, started.lowerBound)
        XCTAssertTrue(scan.contains("UserDatabase.shared.getSyncSettings()"))
        XCTAssertFalse(scan.contains("DatabaseQueue("))
    }

    func testUnsettledFixtureAndEditableBook() throws {
        let store = try UserModulesFixture.make(in: self)
        // The file's own flag survives a change to the registration.
        try store.write { db in
            try db.execute(sql: """
                UPDATE modules SET is_editable = 0 WHERE id = 'guide';
                UPDATE book_modules SET is_editable = -2 WHERE id = 'guide';
                """)
        }
        let all = try reports(store)
        XCTAssertEqual(all.map(\.kind), [.quiz, .plan, .dictionary, .book, .commentary, .translation])
        XCTAssertEqual(all.map(\.count), [2, 1, 2, 1, 2, 1])
        XCTAssertEqual(all.map(\.unrecorded), [
            ["practice"], [], ["roots", "terms"], ["guide"], ["beginnings", "origins"], ["HEB1"]
        ])
        for report in all {
            XCTAssertEqual(report.blockers, [.backendTransition, .pendingPublication, .pendingManifestChange, .hasStoredWork]
                + (report.kind == .book ? [.editableBook] : []))
            XCTAssertEqual(report.needsPass, report.unrecorded)
            XCTAssertEqual(report.editableBooks, report.kind == .book ? ["guide"] : [])
            XCTAssertGreaterThan(report.estimatedBytes, Int64(report.count) * (64 << 10))
        }
        XCTAssertEqual(all[3].modules.first?.flags, ["editableBook", "noRecord"])
    }

    func testStoredWorkWithoutPendingRows() throws {
        let store = try settled()
        let folder = store.fileURL.deletingLastPathComponent()
        let documents = LampWritingDocumentStore(rootURL: folder.appendingPathComponent("WritingWorkspaces"))
        XCTAssertTrue(try documents.write(Data("draft".utf8), writingID: "morning", name: "outline.md", replacing: nil))
        for report in try reports(store) {
            XCTAssertEqual(report.blockers, [.hasStoredWork])
        }
    }

    func testOnlyActiveSourceBlocks() throws {
        let store = try settled()
        try store.recordSyncLocalDeletion(source: other, path: "Books/old.lamp")
        try store.write { db in
            try db.execute(sql: """
                UPDATE sync_file_records SET pending_revision = 'waiting' WHERE source = ?
                """, arguments: [other])
            try db.execute(sql: """
                DELETE FROM sync_file_records WHERE source = ? AND path = 'Quizzes/review.lamp'
                """, arguments: [source])
        }
        let all = try reports(store)
        XCTAssertTrue(all.allSatisfy { $0.blockers.isEmpty })
        XCTAssertEqual(all.flatMap(\.unrecorded), ["review"])
        XCTAssertEqual(all.flatMap(\.needsPass), ["review"])
        let local = try Preflight.read(store, source: nil, availableBytes: .max)
        XCTAssertTrue(local.allSatisfy { $0.unrecorded.isEmpty && $0.needsPass.isEmpty && $0.blockers.isEmpty })
        try store.write { db in
            try db.execute(sql: """
                UPDATE sync_file_records SET pending_revision = 'waiting' WHERE source = ? AND path = 'Plans/start.lamp'
                """, arguments: [source])
        }
        for report in try reports(store) {
            XCTAssertEqual(report.blockers, report.kind == .plan ? [.pendingRevision] : [])
        }
    }

    func testListingAndTombstoneNameMissingAndUnrecordedModules() throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                DELETE FROM sync_file_records WHERE source = ? AND path IN
                    ('Books/guide.lamp', 'Dictionaries/terms.lamp', 'Plans/start.lamp')
                """, arguments: [source])
        }
        let manifest = try LampSyncLibraryManifest().removing("Books/guide.lamp", at: 123, revision: "old")
        let server = Preflight.Server(manifest: manifest, listedPaths: [
            LampExactID("Dictionaries/terms.lamp"), LampExactID("Quizzes/review.lamp"),
            LampExactID("Dictionaries/roots.lamp"), LampExactID("Translations/HEB1.lamp"),
            LampExactID("Commentaries/beginnings.lamp"), LampExactID("Commentaries/origins.lamp")
        ])
        let all = try reports(store, server: server)
        XCTAssertEqual(all.flatMap(\.unrecorded), ["start", "terms", "guide"])
        XCTAssertTrue(all.flatMap(\.needsPass).isEmpty)
        for report in all {
            switch report.kind {
            case .quiz:
                XCTAssertEqual(report.blockers, [.missingOnServer])
                XCTAssertEqual(report.modules.filter { $0.blockers.contains(.missingOnServer) }.map(\.id), ["practice"])
            case .book:
                XCTAssertEqual(report.blockers, [.tombstoned])
                XCTAssertEqual(report.modules.first?.flags, ["tombstoned", "noRecord"])
            case .dictionary:
                XCTAssertEqual(report.blockers, [.listedWithoutRecord])
                XCTAssertEqual(report.modules.filter { !$0.flags.isEmpty }.map(\.flags), [["listedWithoutRecord", "noRecord"]])
            default: XCTAssertEqual(report.blockers, [])
            }
        }
    }

    func testInvalidIDAndExactPaths() throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO quiz_modules (id, plan_id, name, age_groups_json) VALUES ('bad+id', 'start', 'Bad', '[]');
                UPDATE translations SET file_path = NULL WHERE id = 'HEB1';
                UPDATE modules SET file_path = 'Guide.lamp' WHERE id = 'guide';
                UPDATE sync_file_records SET path = 'Books/Guide.lamp', pending_revision = 'waiting'
                    WHERE path = 'Books/guide.lamp';
                INSERT INTO plans (duration, id, name, file_path) VALUES (1, 'Café', 'Spelling', 'Cafe\u{301}.lamp');
                """)
        }
        for report in try reports(store) {
            switch report.kind {
            case .quiz:
                XCTAssertEqual(report.modules.filter { $0.blockers.contains(.invalidID) }.map(\.id), ["bad+id"])
            case .translation:
                XCTAssertEqual(report.notSynced, ["HEB1"])
                XCTAssertTrue(report.blockers.isEmpty && report.unrecorded.isEmpty)
            case .book:
                XCTAssertEqual(report.blockers, [.pathMismatch, .pendingRevision])
                XCTAssertEqual(report.modules.first?.unexpectedPath, "Books/Guide.lamp")
                XCTAssertEqual(report.unrecorded, [])
            case .plan:
                XCTAssertEqual(report.blockers, [.pathMismatch])
                XCTAssertTrue(LampExactID.same(report.modules.first?.unexpectedPath, "Plans/Cafe\u{301}.lamp"))
            default: XCTAssertEqual(report.blockers, [])
            }
        }
    }

    func testSkippedInstallationsCheckCanonicalPaths() throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE translations SET is_bundled = 1, file_path = 'wrong.lamp' WHERE id = 'HEB1';
                INSERT INTO translations (id, name, abbreviation, language, file_path)
                    VALUES ('local', 'Local', 'L', 'en', '');
                UPDATE plans SET file_path = '' WHERE id = 'start';
                UPDATE modules SET file_path = '' WHERE id = 'roots';
                UPDATE modules SET is_editable = 1 WHERE id = 'guide';
                UPDATE sync_file_records SET pending_revision = 'waiting' WHERE path = 'Books/guide.lamp';
                """)
        }
        let all = try reports(store)
        XCTAssertEqual(all.flatMap(\.notSynced), ["start", "roots", "HEB1", "local"])
        // Sync skips HEB1, but claiming translations would expose it as a user file.
        XCTAssertEqual(all.flatMap(\.blockers), [.editableBook, .pendingRevision, .bundledRow])
        XCTAssertEqual(all.flatMap(\.unrecorded), ["local"])
        XCTAssertEqual(all.flatMap(\.needsPass), ["local"])
        XCTAssertEqual(all.flatMap(\.editableBooks), ["guide"])

        let path = "Translations/local.lamp"
        let recorded = LampExactID("Translations/HEB1.lamp")
        let deleted = try LampSyncLibraryManifest().removing(path, at: 123, revision: "old")
        for (server, reason) in [
            (Preflight.Server(manifest: deleted, listedPaths: [recorded]), Preflight.Blocker.tombstoned),
            (Preflight.Server(manifest: .init(), listedPaths: [recorded, LampExactID(path)]), .listedWithoutRecord)
        ] {
            let reports = try reports(store, server: server)
            XCTAssertEqual(reports.first { $0.kind == .translation }?.blockers, [.bundledRow, reason])
        }
    }

    func testRecordsUseNewestCanonicalSpellingWhilePathsStayExact() throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO plans (duration, id, name, file_path) VALUES (1, 'Café', 'Spelling', 'Café.lamp')
                """)
            try SyncFileRecord(source: source, path: "Plans/Café.lamp", updatedAt: 1).insert(db)
            try SyncFileRecord(source: source, path: "Plans/Cafe\u{301}.lamp", updatedAt: 2,
                               pendingRevision: "waiting").insert(db)
        }
        let plan = try XCTUnwrap(reports(store).first { $0.kind == .plan })
        XCTAssertEqual(plan.blockers, [.pendingRevision])
        XCTAssertEqual(plan.modules.filter { !$0.flags.isEmpty }.map(\.id), ["Café"])
        XCTAssertTrue(launch(store.fileURL, with: webdav).contains(
            .init(publicText: "LIBRARY PREFLIGHT plan module pendingRevision", moduleID: "Caf%C3%A9")
        ))
        XCTAssertTrue(plan.unrecorded.isEmpty && plan.needsPass.isEmpty)
    }

    func testCollisionsAcrossAllRegistries() throws {
        let store = try settled()
        try store.write { db in
            try db.execute(sql: """
                UPDATE translations SET is_bundled = 1 WHERE id = 'HEB1';
                INSERT INTO plans (duration, id, name, file_path) VALUES (1, 'HEB1', 'Translation', 'HEB1.lamp');
                INSERT INTO quiz_modules (id, plan_id, name, age_groups_json) VALUES ('guide', 'start', 'Book', '[]');
                INSERT INTO plans (duration, id, name, file_path) VALUES (1, 'class', 'Notes', 'class.lamp');
                """)
        }
        for report in try reports(store) {
            switch report.kind {
            case .quiz: XCTAssertEqual(report.modules.first?.collisions, ["book"])
            case .book: XCTAssertEqual(report.modules.first?.collisions, ["quiz"])
            case .translation:
                XCTAssertEqual(report.notSynced, ["HEB1"])
                // HEB1 still owns its ID. Its bundled flag blocks conversion independently of the plan collision.
                XCTAssertEqual(report.blockers, [.idCollision, .bundledRow])
                XCTAssertEqual(report.modules.first?.collisions, ["plan"])
            case .plan:
                XCTAssertEqual(report.blockers, [.idCollision, .idCollision])
                XCTAssertEqual(report.modules.filter { !$0.flags.isEmpty }.map(\.flags), [
                    ["idCollision", "with=translation", "noRecord"], ["idCollision", "with=notes", "noRecord"]
                ])
            default: XCTAssertEqual(report.blockers, [])
            }
        }
    }

    func testEmptyKindsNeedNoSpace() throws {
        let store = try UserModulesFixture.empty(in: self)
        let all = try reports(store, available: 0)
        XCTAssertEqual(all.count, Preflight.kinds.count)
        for report in all {
            XCTAssertEqual(report.count, 0)
            XCTAssertEqual(report.neededBytes, 0)
            XCTAssertFalse(report.blockers.contains(.lowSpace))
        }
    }

    func testSpaceThresholdPerKind() throws {
        let store = try settled()
        let baseline = try reports(store)
        XCTAssertTrue(baseline.allSatisfy { $0.blockers.isEmpty && $0.unrecorded.isEmpty })
        let quiz = try XCTUnwrap(baseline.first { $0.kind == .quiz })
        XCTAssertGreaterThan(quiz.estimatedBytes, quiz.largestBytes)
        let threshold = quiz.estimatedBytes + 3 * quiz.largestBytes + (64 << 20)
        XCTAssertEqual(quiz.neededBytes, threshold)
        for available in [threshold - 1, threshold] {
            for report in try reports(store, available: available) {
                let needed = report.estimatedBytes + 3 * report.largestBytes + (64 << 20)
                XCTAssertEqual(report.blockers, available < needed ? [.lowSpace] : [], report.kind.rawValue)
            }
        }
    }

    func testDatabaseAndWALUnchanged() throws {
        let store = try UserModulesFixture.make(in: self)
        let files = [store.fileURL, URL(fileURLWithPath: store.fileURL.path + "-wal")]
        func times() throws -> [Date] {
            try files.map { file in
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                return try XCTUnwrap(attributes[.modificationDate] as? Date)
            }
        }
        let before = try files.map { try Data(contentsOf: $0) }
        let modified = try times()
        let reader = try ModuleDatabase(readOnlyAt: store.fileURL)
        XCTAssertFalse(store.readOnly)
        XCTAssertTrue(reader.readOnly)
        XCTAssertThrowsError(try reader.write { try $0.execute(sql: "DELETE FROM plans WHERE 0") })
        _ = launch(store.fileURL, with: webdav)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        XCTAssertEqual(try times(), modified)
    }
}

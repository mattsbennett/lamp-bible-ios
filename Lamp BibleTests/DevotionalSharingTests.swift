//
//  DevotionalSharingTests.swift
//  Lamp BibleTests
//
//  Tests for sharing individual devotionals: export/import round-trip and the
//  identity rules that keep an import from overwriting existing entries.
//

import GRDB
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class DevotionalSharingTests: XCTestCase {
    private var manager: DevotionalSharingManager!
    private var createdFiles: [URL] = []
    private var createdMediaDirectories: [URL] = []
    private var createdModules: [String] = []

    override func setUpWithError() throws {
        manager = DevotionalSharingManager.shared
        createdFiles = []
    }

    override func tearDownWithError() throws {
        for url in createdFiles {
            try? FileManager.default.removeItem(at: url)
        }
        createdFiles = []
        for directory in createdMediaDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        createdMediaDirectories = []
        for moduleId in createdModules {
            try? ModuleDatabase.shared.deleteAllEntriesForModule(moduleId: moduleId)
            try? ModuleDatabase.shared.deleteModule(id: moduleId)
        }
        createdModules = []
    }

    /// Write a real attachment where the exporter will look for it, and take it
    /// away again afterwards.
    private func stageMedia(
        _ reference: DevotionalMediaReference,
        devotionalId: String,
        moduleId: String,
        bytes: Data
    ) throws {
        try DevotionalMediaStorage.shared.ensureMediaDirectory(
            devotionalId: devotionalId, moduleId: moduleId
        )
        let directory = DevotionalMediaStorage.shared.mediaDirectory(
            devotionalId: devotionalId, moduleId: moduleId
        )
        createdMediaDirectories.append(directory)
        try bytes.write(to: directory.appendingPathComponent(reference.filename))
    }

    // MARK: - Helpers

    private func makeDevotional(
        id: String = "fixed-id-0001",
        title: String = "Walking by Faith"
    ) -> Devotional {
        Devotional(
            meta: DevotionalMeta(
                id: id,
                title: title,
                subtitle: "A morning reflection",
                author: "John Smith",
                date: "2025-01-18",
                tags: ["faith", "prayer"],
                category: "devotional"
            ),
            content: .blocks([.paragraph("The journey of faith is not always easy.")])
        )
    }

    private func track(_ url: URL) -> URL {
        createdFiles.append(url)
        return url
    }

    /// A module of this device's own to save imports into, torn down with the
    /// test so nothing is left in the library.
    private func makeModule() throws -> String {
        let moduleId = "sharing-import-\(UUID().uuidString)"
        try ModuleDatabase.shared.saveModule(Module(
            id: moduleId,
            type: .devotional,
            name: "Imports",
            filePath: "\(moduleId).lamp",
            isEditable: true
        ))
        createdModules.append(moduleId)
        return moduleId
    }

    private func storedEntries(in moduleId: String) throws -> [DevotionalEntry] {
        try ModuleDatabase.shared.read { db in
            try DevotionalEntry
                .filter(Column("module_id") == moduleId)
                .order(Column("title"))
                .fetchAll(db)
        }
    }

    /// Write a multi-entry collection file, the shape that used to lose everything
    /// after the first entry on import.
    private func writeCollection(titles: [String]) throws -> URL {
        let moduleFile = DevotionalModuleFile(
            id: "shared-collection",
            name: "Lenten Readings",
            description: "A short series",
            author: "John Smith",
            entries: titles.enumerated().map { index, title in
                makeDevotional(id: "entry-\(index)", title: title)
            }
        )

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".lamp")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(moduleFile).write(to: url)
        return track(url)
    }

    // MARK: - Round-trip

    func testExportImportRoundTripPreservesContent() throws {
        let original = makeDevotional()
        let exported = try track(manager.exportForSharing(original))

        let imported = try XCTUnwrap(manager.importFromFile(exported).first)

        XCTAssertEqual(imported.meta.title, original.meta.title)
        XCTAssertEqual(imported.meta.subtitle, original.meta.subtitle)
        XCTAssertEqual(imported.meta.author, original.meta.author)
        XCTAssertEqual(imported.meta.date, original.meta.date)
        XCTAssertEqual(imported.meta.category, original.meta.category)
        XCTAssertEqual(imported.meta.tags, original.meta.tags)
        XCTAssertEqual(
            imported.content.allBlocks.first?.content?.text,
            "The journey of faith is not always easy."
        )
    }

    func testSingleDevotionalFileImportsExactlyOneEntry() throws {
        let exported = try track(manager.exportForSharing(makeDevotional()))

        XCTAssertEqual(try manager.importFromFile(exported).count, 1)
    }

    // MARK: - Collections

    /// Importing a collection used to keep only `entries.first` and silently drop the
    /// rest, even though the preview advertised the full count.
    func testImportingCollectionKeepsEveryEntry() throws {
        let titles = ["First Light", "Second Wind", "Third Day", "Fourth Watch"]
        let url = try writeCollection(titles: titles)

        let imported = try manager.importFromFile(url)

        XCTAssertEqual(imported.count, titles.count)
        XCTAssertEqual(imported.map(\.meta.title), titles)
    }

    func testCollectionEntriesEachGetDistinctIdentities() throws {
        let url = try writeCollection(titles: ["One", "Two", "Three"])

        let imported = try manager.importFromFile(url)
        let ids = Set(imported.map(\.meta.id))

        XCTAssertEqual(ids.count, imported.count, "Entries must not share an ID")
        // None may keep the sender's IDs, which would upsert over existing entries
        XCTAssertTrue(ids.isDisjoint(with: ["entry-0", "entry-1", "entry-2"]))
    }

    /// The count the preview shows must match what the import actually writes.
    func testPreviewCountMatchesImportedCount() throws {
        let titles = ["One", "Two", "Three", "Four", "Five"]
        let url = try writeCollection(titles: titles)

        let preview = try manager.previewFile(url)

        XCTAssertEqual(preview.type, .devotionalModule)
        XCTAssertEqual(preview.devotionalCount, titles.count)
        XCTAssertEqual(try manager.importFromFile(url).count, preview.devotionalCount)
    }

    /// A collection carrying a single entry is presented as a plain devotional
    func testSingleEntryCollectionPreviewsAsDevotional() throws {
        let url = try writeCollection(titles: ["Only One"])

        let preview = try manager.previewFile(url)

        XCTAssertEqual(preview.type, .devotional)
        XCTAssertEqual(preview.devotionalCount, 1)
        XCTAssertEqual(try manager.importFromFile(url).count, 1)
    }

    // MARK: - Identity

    /// Saving upserts on `meta.id`. If an import kept the sender's ID it would silently
    /// replace a recipient entry that happened to share it.
    func testImportAssignsNewIdentity() throws {
        let original = makeDevotional()
        let exported = try track(manager.exportForSharing(original))

        let imported = try XCTUnwrap(manager.importFromFile(exported).first)

        XCTAssertNotEqual(imported.meta.id, original.meta.id)
        XCTAssertFalse(imported.meta.id.isEmpty)
    }

    /// Importing the same file twice should produce two separate devotionals rather
    /// than the second import overwriting the first.
    func testImportingSameFileTwiceProducesDistinctDevotionals() throws {
        let exported = try track(manager.exportForSharing(makeDevotional()))

        let first = try XCTUnwrap(manager.importFromFile(exported).first)
        let second = try XCTUnwrap(manager.importFromFile(exported).first)

        XCTAssertNotEqual(first.meta.id, second.meta.id)
        XCTAssertEqual(first.meta.title, second.meta.title)
    }

    func testImportStampsFreshTimestamps() throws {
        let stale = 1_000_000
        var original = makeDevotional()
        original.meta.created = stale
        original.meta.lastModified = stale

        let exported = try track(manager.exportForSharing(original))
        let imported = try XCTUnwrap(manager.importFromFile(exported).first)

        XCTAssertNotEqual(imported.meta.created, stale)
        XCTAssertNotEqual(imported.meta.lastModified, stale)
    }

    // MARK: - Preview

    func testPreviewReportsDevotionalWithoutImporting() throws {
        let original = makeDevotional()
        let exported = try track(manager.exportForSharing(original))

        let preview = try manager.previewFile(exported)

        XCTAssertEqual(preview.type, .devotional)
        XCTAssertEqual(preview.title, original.meta.title)
        XCTAssertEqual(preview.author, original.meta.author)
        XCTAssertFalse(preview.hasMedia)
        // Preview must not mutate identity - that only happens on import
        XCTAssertEqual(preview.devotional?.meta.id, original.meta.id)
    }

    func testPreviewRejectsUnrecognisedFile() throws {
        let url = track(
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".lamp")
        )
        try Data([0x01, 0x02, 0x03, 0x04]).write(to: url)

        XCTAssertThrowsError(try manager.previewFile(url))
    }

    // MARK: - Authored Markdown

    /// Everything a block tree cannot hold: a heading, an image, a table.
    private static let authoredBody = """
        ## A heading

        This is a test. Test. Another test.

        ![Caption](lamp-media://B7FAA5A6/32D89C7E.png)

        | One | Two |
        | --- | --- |
        | a | b |
        """

    /// The document the Mac writes when a writing is shared, built by hand so
    /// this test fails if that shape stops matching. A writing with no blocks
    /// of its own travels as a single paragraph holding its authored Markdown,
    /// because the portable format has nowhere else to put it — and it carries
    /// no `markdownContent` key to say so.
    private func writeMacDocument(
        body: String, title: String = "Cantata Narration", footnotes: [String]? = nil
    ) throws -> URL {
        var root: [String: Any] = [
            "meta": [
                "schemaVersion": "1.1",
                "id": "B7FAA5A6",
                "type": "devotional",
                "title": title,
                "tags": [],
                "keyScriptures": [],
                "created": 1_769_317_935,
                "lastModified": 1_788_132_249,
            ],
            "content": [["type": "paragraph", "content": ["text": body]]],
        ]
        // The Mac keeps footnotes as one block of Markdown definitions and
        // sends it as an array holding that single string.
        if let footnotes { root["footnotes"] = footnotes }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".lamp")
        try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
            .write(to: url)
        return track(url)
    }

    /// The body must land as authored text, character for character. Taken at
    /// face value the wrapper becomes a block tree instead, and the body reads
    /// back as one paragraph of literal text: the heading keeps its hashes and
    /// the image stays written out as link syntax rather than appearing.
    func testWritingSharedFromAMacKeepsItsAuthoredBody() throws {
        let url = try writeMacDocument(body: Self.authoredBody)

        let devotional = try XCTUnwrap(manager.importFromFile(url).first)

        XCTAssertEqual(devotional.markdownContent, Self.authoredBody)
        let entry = DevotionalEntry(from: devotional, moduleId: WritingCollection.id)
        XCTAssertEqual(entry.contentJson, Self.authoredBody)
        XCTAssertEqual(try XCTUnwrap(entry.toDevotional()).markdownContent, Self.authoredBody)
    }

    /// The rest of the import is untouched: the body moves, the identity rules
    /// still apply.
    func testUnwrappingAnAuthoredBodyStillAssignsAFreshIdentity() throws {
        let url = try writeMacDocument(body: Self.authoredBody)

        let devotional = try XCTUnwrap(manager.importFromFile(url).first)

        XCTAssertNotEqual(devotional.meta.id, "B7FAA5A6")
        XCTAssertNotEqual(devotional.meta.lastModified, 1_788_132_249)
        XCTAssertEqual(devotional.meta.title, "Cantata Narration")
    }

    /// A collection shared as one file carries the same wrapper per entry.
    func testEveryEntryInASharedCollectionKeepsItsAuthoredBody() throws {
        let bodies = ["# First\n\nOne.", "# Second\n\nTwo.", "# Third\n\nThree."]
        let root: [String: Any] = [
            "id": "shared-collection",
            "name": "Lenten Readings",
            "type": "devotional",
            "entries": bodies.enumerated().map { index, body -> [String: Any] in
                [
                    "meta": [
                        "schemaVersion": "1.1", "type": "devotional",
                        "id": "entry-\(index)", "title": "Entry \(index)",
                        "created": 1_769_317_935, "lastModified": 1_788_132_249,
                    ],
                    "content": [["type": "paragraph", "content": ["text": body]]],
                ]
            },
        ]
        let url = track(
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".lamp")
        )
        try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]).write(to: url)

        let imported = try manager.importFromFile(url)

        XCTAssertEqual(imported.compactMap(\.markdownContent), bodies)
    }

    /// The unwrap must only catch a body that was never blocks to begin with.
    func testGenuineBlocksAreStillImportedAsBlocks() throws {
        var devotional = makeDevotional()
        devotional.content = .blocks([
            .heading("A heading", level: 2), .paragraph("Body."),
        ])
        let exported = try track(manager.exportForSharing(devotional))

        let imported = try XCTUnwrap(manager.importFromFile(exported).first)

        XCTAssertNil(imported.markdownContent)
        XCTAssertEqual(imported.content.allBlocks.count, 2)
    }

    // MARK: - Bundles

    func testForeignLinkDoesNotHideOtherPortablePictures() throws {
        var row = DevotionalEntry(id: "old", moduleId: "writing", title: "Map", content: "")
        row.contentJson = """
            ![A](lamp-media://old/a.png) ![Foreign](lamp-media://other/b.jpg)
            ![C](lamp-media://old/c.jpg) ![Again](lamp-media://old/a.png)
            """
        XCTAssertEqual(row.toDevotional()?.media?.map(\.filename), ["a.png", "c.jpg"])
    }

    func testCopyRewritesOnlyTheDestinationOfATitledPicture() throws {
        var row = DevotionalEntry(id: "old", moduleId: "writing", title: "Map", content: "")
        row.contentJson = #"![Map](lamp-media://old/x.jpg "t") lamp-media://old/x.jpg"#
        var copy = try XCTUnwrap(row.toDevotional())
        copy.giveCopyIdentity("new")
        XCTAssertEqual(copy.markdownContent, #"![Map](lamp-media://new/x.jpg "t") lamp-media://old/x.jpg"#)
        XCTAssertEqual(copy.media?.first?.id, "lamp-media://new/x.jpg")
        XCTAssertEqual(copy.media?.first?.filename, "x.jpg")

        // A rich reference already names just the file, with no title.
        row.mediaJson = StoredJSON.string([DevotionalMediaReference(
            id: "lamp-media://old/x.jpg", type: .image, filename: "x.jpg", mimeType: "image/jpeg"
        )])
        var listed = try XCTUnwrap(row.toDevotional())
        listed.giveCopyIdentity("new")
        XCTAssertEqual(listed.markdownContent, #"![Map](lamp-media://new/x.jpg "t") lamp-media://old/x.jpg"#)
        XCTAssertEqual(listed.media?.count, 1)
    }

    func testSharedPortablePictureBelongsToTheImportedWriting() throws {
        let module = WritingCollection.id
        var source = makeDevotional(id: UUID().uuidString)
        let link = "lamp-media://\(source.id)/map.png"
        source.markdownContent = "![Map](\(link))"
        let ref = DevotionalMediaReference(id: link, type: .image, filename: "map.png", mimeType: "image/png")
        source.media = [ref]
        try stageMedia(ref, devotionalId: source.id, moduleId: module, bytes: Data([1, 2]))
        let archive = try track(manager.exportForSharing(source, moduleId: module))
        let copy = try XCTUnwrap(manager.importFromFile(archive, moduleId: module).first)
        createdMediaDirectories.append(try WritingStore.shared.mediaFolder(writingId: copy.id, moduleId: module))
        let body = try XCTUnwrap(copy.markdownContent)
        let links = try LampPortableDevotionalMedia.references(in: body, devotionalID: copy.id)
        XCTAssertEqual(links.map(\.id), ["lamp-media://\(copy.id)/map.png"])
        XCTAssertEqual(copy.media?.map(\.id), links.map(\.id))
    }

    /// A writing with an attachment travels as a ZIP holding the writing and
    /// its media. This is the whole trip: out and back, with the image.
    func testASharedBundleComesBackWithItsWritingAndItsImage() throws {
        let moduleId = WritingCollection.id
        var devotional = makeDevotional(id: "bundle-source-0001")
        devotional.content = .blocks([.paragraph(Self.authoredBody)])
        let reference = DevotionalMediaReference(
            id: "32D89C7E", type: .image,
            filename: "32D89C7E.png", mimeType: "image/png"
        )
        devotional.media = [reference]
        let bytes = Data("not really a png, but these exact bytes".utf8)
        try stageMedia(
            reference, devotionalId: devotional.meta.id, moduleId: moduleId, bytes: bytes
        )

        let exported = try track(manager.exportForSharing(devotional, moduleId: moduleId))
        XCTAssertEqual(manager.detectFileFormat(exported), .bundle)

        let imported = try XCTUnwrap(
            manager.importFromFile(exported, moduleId: moduleId).first
        )

        XCTAssertEqual(imported.meta.title, devotional.meta.title)
        XCTAssertEqual(imported.markdownContent, Self.authoredBody)
        XCTAssertEqual(imported.media?.map(\.filename), [reference.filename])

        // The attachment itself landed where the new writing will look for it.
        createdMediaDirectories.append(
            DevotionalMediaStorage.shared.mediaDirectory(
                devotionalId: imported.meta.id, moduleId: moduleId
            )
        )
        let landed = try XCTUnwrap(DevotionalMediaStorage.shared.getMediaURL(
            for: reference, devotionalId: imported.meta.id, moduleId: moduleId
        ))
        XCTAssertEqual(try Data(contentsOf: landed), bytes)
    }

    /// Previewing a bundle must report it without unpacking it into the library.
    func testABundleCanBePreviewedBeforeImporting() throws {
        let moduleId = WritingCollection.id
        var devotional = makeDevotional(id: "bundle-preview-0001")
        let reference = DevotionalMediaReference(
            id: "A1", type: .image, filename: "A1.png", mimeType: "image/png"
        )
        devotional.media = [reference]
        try stageMedia(
            reference, devotionalId: devotional.meta.id, moduleId: moduleId,
            bytes: Data("bytes".utf8)
        )
        let exported = try track(manager.exportForSharing(devotional, moduleId: moduleId))

        let preview = try manager.previewFile(exported)

        XCTAssertEqual(preview.type, .devotionalBundle)
        XCTAssertEqual(preview.title, devotional.meta.title)
        XCTAssertEqual(preview.mediaCount, 1)
        XCTAssertTrue(preview.hasMedia)
        // Previewing reports; it does not rename what it read.
        XCTAssertEqual(preview.devotional?.meta.id, devotional.meta.id)
    }

    /// The archive is a real ZIP, not merely one this app can read: other
    /// tools have to be able to open what someone shares.
    func testABundleIsAnArchiveOtherToolsCanRead() throws {
        let moduleId = WritingCollection.id
        var devotional = makeDevotional(id: "bundle-shape-0001")
        let reference = DevotionalMediaReference(
            id: "A1", type: .image, filename: "A1.png", mimeType: "image/png"
        )
        devotional.media = [reference]
        try stageMedia(
            reference, devotionalId: devotional.meta.id, moduleId: moduleId,
            bytes: Data("bytes".utf8)
        )
        let exported = try track(manager.exportForSharing(devotional, moduleId: moduleId))
        let data = try Data(contentsOf: exported)

        // Local header, then an end-of-central-directory record to find the
        // entries by, which is what a reader that is not this one starts from.
        XCTAssertEqual(Array(data.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
        let endSignature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        let tail = Array(data.suffix(22))
        XCTAssertEqual(Array(tail.prefix(4)), endSignature)
        // Three entries: the manifest, the writing, and the one attachment.
        XCTAssertEqual(Int(tail[10]) | (Int(tail[11]) << 8), 3)
    }

    /// An entry naming its way out of the extraction directory is not written.
    func testABundleCannotWriteOutsideItsOwnDirectory() throws {
        let escape = "../escaped.json"
        let url = track(
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".lamp")
        )
        try ZipFixture.archive(
            entries: [(escape, Data("nope".utf8))]
        ).write(to: url)

        // Nothing to import, rather than something written where it was told.
        XCTAssertThrowsError(try manager.importFromFile(url))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: FileManager.default.temporaryDirectory
                .appendingPathComponent("escaped.json").path
        ))
    }

    // MARK: - Footnotes

    /// A writing shared from the Mac with footnotes used to fail to import at
    /// all: its footnote shape failed the decode, which failed the whole file.
    func testAWritingSharedFromAMacKeepsItsFootnotes() throws {
        let url = try writeMacDocument(
            body: "Asdf Handbag[^1] and more[^2]",
            footnotes: ["[^1]: First\n[^2]: Second"]
        )

        let devotional = try XCTUnwrap(manager.importFromFile(url).first)

        XCTAssertEqual(devotional.footnotes?.map(\.id), ["1", "2"])
        XCTAssertEqual(
            devotional.footnotes?.map(\.content.plainText), ["First", "Second"]
        )
    }

    /// Text that carries no definitions at all is still kept rather than
    /// dropped; the writing is worth more than the shape of its footnotes.
    func testFootnoteTextWithoutDefinitionsIsStillKept() throws {
        let url = try writeMacDocument(body: "Body", footnotes: ["Just a remark"])

        let devotional = try XCTUnwrap(manager.importFromFile(url).first)

        XCTAssertEqual(devotional.footnotes?.map(\.content.plainText), ["Just a remark"])
    }

    /// This app's own shape still decodes as it always did.
    func testThisAppsOwnFootnoteShapeIsUnchanged() throws {
        var original = makeDevotional()
        original.footnotes = [
            DevotionalFootnote(id: "a", content: .plain("First")),
            DevotionalFootnote(id: "b", content: .plain("Second")),
        ]
        let exported = try track(manager.exportForSharing(original))

        let imported = try XCTUnwrap(manager.importFromFile(exported).first)

        XCTAssertEqual(imported.footnotes?.map(\.id), ["a", "b"])
        XCTAssertEqual(imported.footnotes?.map(\.content.plainText), ["First", "Second"])
    }

    /// A writing with no footnotes at all keeps none, rather than gaining an
    /// empty one on the way in.
    func testAWritingWithoutFootnotesStaysThatWay() throws {
        let url = try writeMacDocument(body: "Body")

        let devotional = try XCTUnwrap(manager.importFromFile(url).first)

        XCTAssertNil(devotional.footnotes)
    }

    // MARK: - Markdown

    /// Sharing as Markdown is the plain-text way out of the app, and the way
    /// back in for anything written elsewhere. What the file says must be what
    /// comes back.
    func testAWritingSharedAsMarkdownComesBackTheSame() throws {
        var original = makeDevotional()
        original.content = .blocks([
            .heading("A heading", level: 2),
            .paragraph("The journey of faith is not always easy."),
        ])
        let exported = try track(manager.exportToMarkdown(original))
        XCTAssertEqual(exported.pathExtension, "md")

        let imported = try manager.importFromMarkdown(exported)

        XCTAssertEqual(imported.meta.title, original.meta.title)
        XCTAssertEqual(imported.meta.subtitle, original.meta.subtitle)
        XCTAssertEqual(imported.meta.author, original.meta.author)
        XCTAssertEqual(imported.meta.date, original.meta.date)
        XCTAssertEqual(imported.meta.tags, original.meta.tags)
        XCTAssertEqual(imported.meta.category, original.meta.category)
        XCTAssertEqual(
            imported.content.allBlocks.compactMap { $0.content?.text },
            ["A heading", "The journey of faith is not always easy."]
        )
    }

    /// Importing a shared file must never overwrite an existing writing,
    /// whichever door it came in by.
    func testAMarkdownImportAlsoGetsAFreshIdentity() throws {
        let original = makeDevotional()
        let exported = try track(manager.exportToMarkdown(original))

        let imported = try manager.importFromMarkdown(exported)

        XCTAssertNotEqual(imported.meta.id, original.meta.id)
    }

    // MARK: - File shape

    /// A `.lamp` file is either JSON or a ZIP bundle, and only its bytes say
    /// which: the extension is the same either way.
    func testAFileIsRecognisedByItsBytesNotItsName() throws {
        let json = try track(manager.exportForSharing(makeDevotional()))
        XCTAssertEqual(manager.detectFileFormat(json), .plainJSON)

        let zipLike = track(
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".lamp")
        )
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: zipLike)
        XCTAssertEqual(manager.detectFileFormat(zipLike), .bundle)
    }

    /// A writing with attachments has to travel as a bundle; shared as plain
    /// JSON its images would be left behind.
    func testAWritingWithMediaIsSharedAsABundle() throws {
        var devotional = makeDevotional()
        devotional.media = [
            DevotionalMediaReference(
                id: "32D89C7E", type: .image,
                filename: "32D89C7E.png", mimeType: "image/png"
            )
        ]

        let exported = try track(manager.exportForSharing(devotional, moduleId: WritingCollection.id))

        XCTAssertEqual(manager.detectFileFormat(exported), .bundle)
    }

    /// Titles are written by people, and people use colons and slashes. The
    /// export names the file after the title, so those have to come out.
    func testATitleWithPathCharactersStillProducesOneFile() throws {
        let awkward = "Psalm 23: The Lord/My Shepherd?"
        let exported = try track(
            manager.exportForSharing(makeDevotional(title: awkward))
        )

        let name = exported.lastPathComponent
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(":"))
        XCTAssertEqual(exported.pathExtension, "lamp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        // The title itself is untouched; only the filename is cleaned up.
        XCTAssertEqual(try XCTUnwrap(manager.importFromFile(exported).first).meta.title, awkward)
    }

    // MARK: - Deep links

    func testADeepLinkCarriesTheTitleAndIdentity() throws {
        let devotional = makeDevotional()

        let url = try XCTUnwrap(manager.generateDeepLink(devotional))

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "lampbible")
        XCTAssertEqual(components.host, "devotional")
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) }
        )
        XCTAssertEqual(items["title"], devotional.meta.title)
        XCTAssertEqual(items["id"], devotional.meta.id)
        XCTAssertEqual(items["date"], devotional.meta.date)
    }

    // MARK: - Saving

    /// `importAndSave` is the one the app actually calls: everything above it
    /// is preparation, and nothing covered the step that writes the writing
    /// into a module.
    func testImportingAndSavingPutsTheWritingInTheChosenModule() async throws {
        let moduleId = try makeModule()
        let exported = try track(manager.exportForSharing(makeDevotional()))

        let saved = try await manager.importAndSave(exported, moduleId: moduleId)

        XCTAssertEqual(saved.count, 1)
        let stored = try storedEntries(in: moduleId)
        XCTAssertEqual(stored.map(\.title), ["Walking by Faith"])
        XCTAssertEqual(stored.map(\.id), saved.map(\.meta.id))
        XCTAssertEqual(stored.first?.moduleId, moduleId)
    }

    /// A collection saves every entry, not just the one the preview showed.
    func testImportingAndSavingACollectionWritesEveryEntry() async throws {
        let moduleId = try makeModule()
        let url = try writeCollection(titles: ["One", "Two", "Three"])

        let saved = try await manager.importAndSave(url, moduleId: moduleId)

        XCTAssertEqual(saved.count, 3)
        XCTAssertEqual(
            Set(try storedEntries(in: moduleId).map(\.title)), ["One", "Two", "Three"]
        )
    }

    /// Markdown goes in by the same door, and must land the same way.
    func testImportingAndSavingAMarkdownFileAlsoLands() async throws {
        let moduleId = try makeModule()
        let exported = try track(manager.exportToMarkdown(makeDevotional()))

        let saved = try await manager.importAndSave(exported, moduleId: moduleId)

        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(try storedEntries(in: moduleId).map(\.title), ["Walking by Faith"])
    }

    /// A writing saved by an import must not land on top of one already there.
    func testSavingTheSameFileTwiceKeepsBothWritings() async throws {
        let moduleId = try makeModule()
        let exported = try track(manager.exportForSharing(makeDevotional()))

        _ = try await manager.importAndSave(exported, moduleId: moduleId)
        _ = try await manager.importAndSave(exported, moduleId: moduleId)

        XCTAssertEqual(try storedEntries(in: moduleId).count, 2)
    }

    // MARK: - Staging

    /// Staging exists so an import can outlive the security-scoped access of the
    /// incoming file, i.e. survive until the user picks a destination module.
    func testStagedCopyIsIndependentOfTheOriginal() throws {
        let exported = try track(manager.exportForSharing(makeDevotional()))
        let staged = try manager.stageForImport(exported)

        try FileManager.default.removeItem(at: exported)
        createdFiles.removeAll { $0 == exported }

        let imported = try XCTUnwrap(manager.importFromFile(staged).first)
        XCTAssertEqual(imported.meta.title, "Walking by Faith")

        manager.discardStagedImport(staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }
}

/// A minimal ZIP writer for fixtures the app's own exporter would never
/// produce, such as an entry that tries to climb out of its directory.
private enum ZipFixture {
    static func archive(entries: [(name: String, data: Data)]) -> Data {
        var archive = Data()
        var central = Data()
        for entry in entries {
            let name = Array(entry.name.utf8)
            let offset = UInt32(archive.count)
            let size = UInt32(entry.data.count)
            append(&archive, [0x50, 0x4B, 0x03, 0x04])
            append(&archive, UInt16(20)); append(&archive, UInt16(0))
            append(&archive, UInt16(0)); append(&archive, UInt16(0))
            append(&archive, UInt16(0)); append(&archive, UInt32(0))
            append(&archive, size); append(&archive, size)
            append(&archive, UInt16(name.count)); append(&archive, UInt16(0))
            archive.append(contentsOf: name)
            archive.append(entry.data)

            append(&central, [0x50, 0x4B, 0x01, 0x02])
            append(&central, UInt16(20)); append(&central, UInt16(20))
            append(&central, UInt16(0)); append(&central, UInt16(0))
            append(&central, UInt16(0)); append(&central, UInt16(0))
            append(&central, UInt32(0)); append(&central, size); append(&central, size)
            append(&central, UInt16(name.count)); append(&central, UInt16(0))
            append(&central, UInt16(0)); append(&central, UInt16(0))
            append(&central, UInt16(0)); append(&central, UInt32(0))
            append(&central, offset)
            central.append(contentsOf: name)
        }
        let centralOffset = UInt32(archive.count)
        archive.append(central)
        append(&archive, [0x50, 0x4B, 0x05, 0x06])
        append(&archive, UInt16(0)); append(&archive, UInt16(0))
        append(&archive, UInt16(entries.count)); append(&archive, UInt16(entries.count))
        append(&archive, UInt32(central.count)); append(&archive, centralOffset)
        append(&archive, UInt16(0))
        return archive
    }

    private static func append(_ data: inout Data, _ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    private static func append(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private static func append(_ data: inout Data, _ value: UInt32) {
        append(&data, UInt16(truncatingIfNeeded: value))
        append(&data, UInt16(truncatingIfNeeded: value >> 16))
    }
}

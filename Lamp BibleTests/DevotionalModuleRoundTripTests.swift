//
//  DevotionalModuleRoundTripTests.swift
//  Lamp BibleTests
//
//  Publishing a module of writings and reading the same bytes back must change
//  nothing. Every disagreement this app has had to ask someone to settle began
//  with a round trip that quietly altered a column while the change time stayed
//  where it was, which leaves two devices holding different text and no way to
//  tell which came later.
//

import GRDB
import LampCore
import LampModuleKit
import CryptoKit
import XCTest
@testable import Lamp_Bible

final class DevotionalModuleRoundTripTests: XCTestCase {
    private var moduleId: String!
    private var manager: ModuleSyncManager!
    private var database: ModuleDatabase { manager.database }

    /// A body with no blocks of its own: everything here is Markdown the editor
    /// wrote, including the shapes a block tree cannot hold.
    private let authoredBody = """
        ## A heading

        This is a test. Test. Another test.

        ![Caption](lamp-media://B7FAA5A6/32D89C7E.png)

        | One | Two |
        | --- | --- |
        | a | b |
        """

    override func setUpWithError() throws {
        moduleId = "round-trip-\(UUID().uuidString)"
        manager = ModuleSyncManager(database: try UserModulesFixture.empty(in: self))
        try database.saveModule(Module(
            id: moduleId,
            type: .devotional,
            name: "Round trip",
            description: "A module that goes out and comes back",
            filePath: "\(moduleId!).lamp",
            isEditable: true
        ))
    }

    override func tearDownWithError() throws {
        manager = nil
    }

    // MARK: - Helpers

    private func saveEntry(
        id: String = "entry-1",
        title: String = "Cantata Narration",
        contentJson: String,
        media: [DevotionalMediaReference]? = nil,
        lastModified: Int = 1_788_132_249
    ) throws {
        var entry = DevotionalEntry(
            from: Devotional(
                meta: DevotionalMeta(
                    id: id,
                    title: title,
                    subtitle: "A morning reflection",
                    author: "John Smith",
                    date: "2026-01-18",
                    tags: ["faith", "prayer"],
                    category: "devotional",
                    keyScriptures: [DevotionalKeyScripture(sv: 43_001_001, ev: nil, label: "John 1:1")],
                    created: 1_769_317_935,
                    lastModified: lastModified
                ),
                summary: .plain("What this one is about"),
                footnotes: [DevotionalFootnote(id: "1", content: .plain("First"))],
                media: media
            ),
            moduleId: moduleId
        )
        entry.contentJson = contentJson
        try database.saveDevotionalEntry(entry)
    }

    // MARK: - Fidelity

    /// A body has twice been rewritten on the way: authored Markdown must still
    /// be text, and one that really is blocks, blocks.
    func testAWritingsFileIsTakenInWhole() async throws {
        let blocks = """
            [{"type":"heading","level":2,"content":{"text":"A heading"}},\
            {"type":"paragraph","content":{"text":"Body."}}]
            """
        try saveEntry(id: "authored", contentJson: authoredBody)
        try saveEntry(id: "blocks", title: "Second", contentJson: blocks)
        var shelf = ModuleShelf(manager: manager, moduleID: moduleId, moduleType: .devotional)
        try shelf.publish()
        let other = try await UserModulesFixture.claimed(in: self)
        let taking = ModuleSyncManager(database: other)

        try await taking.takeIn(XCTUnwrap(shelf.file), id: moduleId, type: .devotional)

        let writings = try await WritingStore(database: other, manager: taking).all(moduleId: moduleId)
        let byID = Dictionary(uniqueKeysWithValues: writings.compactMap { $0.toDevotional() }.map { ($0.meta.id, $0) })
        XCTAssertEqual(Set(byID.keys), ["authored", "blocks"])
        XCTAssertEqual(byID["authored"]?.markdownContent, authoredBody)
        XCTAssertNil(byID["blocks"]?.markdownContent)
        let read = byID["blocks"]?.content.allBlocks ?? []
        XCTAssertEqual(read.map(\.type), [.heading, .paragraph])
        XCTAssertEqual(read.map(\.level), [2, nil])
        XCTAssertEqual(read.map(\.content), [.init(text: "A heading"), .init(text: "Body.")])
        for (id, title) in [("authored", "Cantata Narration"), ("blocks", "Second")] {
            XCTAssertEqual(byID[id]?.meta, DevotionalMeta(
                id: id, title: title, subtitle: "A morning reflection", author: "John Smith", date: "2026-01-18",
                tags: ["faith", "prayer"], category: "devotional",
                keyScriptures: [DevotionalKeyScripture(sv: 43_001_001, ev: nil, label: "John 1:1")],
                created: 1_769_317_935, lastModified: 1_788_132_249
            ))
            XCTAssertEqual(byID[id]?.summary?.plainText, "What this one is about")
            XCTAssertEqual(byID[id]?.footnotes, [DevotionalFootnote(id: "1", content: .plain("First"))])
        }
        let module = try XCTUnwrap(other.registry.getModule(id: moduleId))
        XCTAssertEqual(module.name, "Round trip")
        XCTAssertEqual(module.description, "A module that goes out and comes back")
        XCTAssertTrue(module.isEditable)
    }

    /// See EditableModuleRoundTripTests: this device's export is compared with
    /// its own last upload, so storage order must not reach the bytes.
    func testAWritingsExportIsTheSameBytesUntilAWritingChanges() throws {
        let body = #"{"blocks":[{"type":"paragraph","text":"In the beginning"}]}"#
        for id in ["entry-a", "entry-b", "entry-c"] {
            // Untitled drafts on one date: tied on everything a reader sorts by.
            try saveEntry(id: id, title: "", contentJson: body)
        }
        let module = try XCTUnwrap(database.registry.oldModule(id: moduleId, excluding: []))
        let digest = { (data: Data) in SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let export = { [self] in digest(try manager.exportDevotionalModuleToSQLite(module)) }
        let first = try export()
        XCTAssertEqual(try export(), first)

        for _ in 0..<5 {
            try database.deleteDevotionalEntry(id: "entry-a")
            try saveEntry(id: "entry-a", title: "", contentJson: body)
            XCTAssertEqual(try export(), first)
        }

        try saveEntry(id: "entry-b", title: "Named now", contentJson: body)
        XCTAssertNotEqual(try export(), first)
    }
}

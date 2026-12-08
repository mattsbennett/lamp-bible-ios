//
//  WritingImportSheetTests.swift
//  Lamp BibleTests
//

import Foundation
import LampCore
import XCTest
@testable import Lamp_Bible

/// The review sheet with a folder imported again to correct its details: a
/// conflict whose text is the file's has a section of its own. What the
/// sheet counts and what its button ticks are core's, and tested there.
final class WritingImportSheetTests: XCTestCase {
    private func item(_ id: String, action: String, changes: [String]) throws -> LampWritingImportItem {
        let json: [String: Any] = [
            "id": id, "kind": "writing", "path": "talks/\(id)", "writingID": id, "idDerived": true,
            "title": id, "action": action, "changes": changes,
            "errors": [], "warnings": [], "normalized": [],
        ]
        return try JSONDecoder().decode(LampWritingImportItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testEachRowIsInOneSectionAndADetailsOnlyConflictInItsOwn() throws {
        let items = [
            try item("a.md", action: "conflict", changes: ["date", "category"]),
            try item("b.md", action: "conflict", changes: ["text"]),
            try item("c.md", action: "update", changes: ["date"]),
            try item("d.md", action: "create", changes: []),
            try item("e.md", action: "unchanged", changes: []),
            try item("f.md", action: "rejected", changes: []),
        ]
        for row in items {
            let holding = WritingImportSheet.sections.filter { $0.holds(row) }.map(\.title)
            XCTAssertEqual(holding.count, 1, "\(row.id) is in \(holding)")
        }
        XCTAssertEqual(WritingImportSheet.sections.filter { $0.holds(items[0]) }.map(\.title), ["Details Differ"])
        XCTAssertEqual(WritingImportSheet.sections.filter { $0.holds(items[1]) }.map(\.title), ["Changed in Lamp"])
    }
}

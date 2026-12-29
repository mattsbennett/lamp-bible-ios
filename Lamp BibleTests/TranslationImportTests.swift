//
//  TranslationImportTests.swift
//  Lamp BibleTests
//
//  A Bible the user imports is compiled by core and taken into the library;
//  these check the reader finds it as given.
//

import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class TranslationImportTests: XCTestCase {
    func testAnImportedBibleReadsLikeAnyTranslationAndAReimportReplacesIt() async throws {
        let translation = try LampTranslationImporter().read(data: Data(#"""
            \id PSA Test Psalter
            \c 23
            \d A Psalm of David.
            \q1
            \v 1 The \nd LORD\nd* is my shepherd;\f + \ft Or \fq pastor\f* I shall not want.
            \q2
            \v 2 He maketh me to lie down in green pastures: \qs Selah\qs*
            """#.utf8), filename: "psalter.usfm")

        let abbreviation = "T\(UUID().uuidString.prefix(6))"
        let store = try await UserModulesFixture.claimed(in: self)
        let manager = ModuleSyncManager(database: store)
        let translations = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
        let reviewed = try await manager.reviewTranslationImport()
        let destination = reviewed.destination(abbreviation: abbreviation)
        XCTAssertNil(destination.replacedModuleID)
        try await manager.importTranslation(
            translation, into: destination, reviewed: reviewed, name: "Test Psalter", abbreviation: abbreviation, language: "en"
        )

        XCTAssertEqual(try translations.getTranslation(id: destination.moduleID)?.name, "Test Psalter")
        let first = try XCTUnwrap(translations.getVerse(translationId: destination.moduleID, ref: 19_023_001))
        XCTAssertEqual(first.text, "The LORD is my shepherd; I shall not want.")
        let lord = try XCTUnwrap(first.annotations?.first)
        XCTAssertEqual(lord.type, .divineName)
        // The reader counts Characters, as core does.
        XCTAssertEqual(String(Array(first.text)[lord.start..<lord.end]), "LORD")
        XCTAssertEqual(first.footnoteRefs?.map(\.offset), [Array("The LORD is my shepherd;").count])
        XCTAssertEqual(first.footnotes?.map(\.plainText), ["Or pastor"])
        let second = try XCTUnwrap(translations.getVerse(translationId: destination.moduleID, ref: 19_023_002))
        XCTAssertEqual(second.annotations?.map(\.type), [.selah])

        // Whatever fills the search index, its verses have to be findable.
        let found = try store.translations.searchVerses(query: "shepherd", translationIds: [destination.moduleID], bookRange: nil, limit: 5)
        XCTAssertEqual(found.results.map(\.ref), [19_023_001])

        // Decided before that one was here, so nobody was told it goes.
        do {
            try await manager.importTranslation(
                translation, into: destination, reviewed: reviewed, name: "Another", abbreviation: abbreviation, language: "en"
            )
            XCTFail("A Bible replaced one the person wasn't told of")
        } catch ModuleSyncError.importFailed {}
        XCTAssertEqual(try translations.getTranslation(id: destination.moduleID)?.name, "Test Psalter")

        let later = try await manager.reviewTranslationImport()
        let again = later.destination(abbreviation: abbreviation)
        XCTAssertEqual(again.replacedModuleID, destination.moduleID)
        XCTAssertEqual(again.moduleID, destination.moduleID)
        try await manager.importTranslation(
            translation, into: again, reviewed: later, name: "Corrected", abbreviation: abbreviation, language: "en"
        )
        XCTAssertEqual(try translations.getTranslation(id: again.moduleID)?.name, "Corrected")

        // The sheet named the one before that, under the same ID.
        do {
            try await manager.importTranslation(
                translation, into: again, reviewed: later, name: "Another", abbreviation: abbreviation, language: "en"
            )
            XCTFail("A Bible replaced another than the one named")
        } catch ModuleSyncError.importFailed {}
        XCTAssertEqual(try translations.getTranslation(id: again.moduleID)?.name, "Corrected")
    }
}

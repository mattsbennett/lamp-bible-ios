import XCTest
@testable import Lamp_Bible

/// Uses actual database reads and plan builds to distinguish an empty reading
/// from unavailable data and to verify the cache's retry and reuse behavior.
final class PlanMetaDataResolutionTests: XCTestCase {
    private let translationID = "plan-stats"
    private let cache = PlanMetaDataCache()
    private var translations: TranslationDatabase!

    override func setUp() async throws {
        let store = try await UserModulesFixture.claimed(in: self)
        try await UserModulesFixture.installTranslation(translationID, name: "Empty fixture", verses: [:], in: store)
        translations = TranslationDatabase(userDb: store, index: StrongsIndex(dbQueue: nil))
    }

    override func tearDown() {
        translations = nil
        super.tearDown()
    }

    @concurrent func testAnEmptyInstalledTranslationIsResolvedWhileAMissingOneIsNot() async throws {
        let empty = try translations.getVerseRangeStats(
            translationId: translationID, startRef: 43_001_001, endRef: 43_001_051
        )
        XCTAssertTrue(empty.isResolved)
        XCTAssertEqual(empty.wordCount, 0)
        XCTAssertEqual(empty.verseCount, 0)
        let missing = try translations.getVerseRangeStats(
            translationId: translationID + "-missing", startRef: 43_001_001, endRef: 43_001_051
        )
        XCTAssertFalse(missing.isResolved)
    }

    @concurrent func testTheMetaDataCacheRetriesUnresolvedBuildsAndReusesResolvedOnes() async throws {
        let plan = try XCTUnwrap(PlanReads.bundled.getAllPlans().first)
        let date = try XCTUnwrap(Calendar.iso8601.date(from:
            DateComponents(year: 2026, month: 1, day: 1)))
        var settings = UserSettings()
        settings.readerTranslationId = translationID + "-missing"

        // On disk, in a library that isn't listed yet.
        let store = try UserModulesFixture.empty(in: self, probe: { _ in true })
        try store.write { try store.recordClaim(.translation, in: $0) }
        let unlisted = TranslationDatabase(userDb: store)
        let first = cache.metaData(for: plan, date: date, userSettings: settings, translations: unlisted)
        XCTAssertFalse(first.readingMetaData.isEmpty, "The bundled plan must contain a reading on day one")
        XCTAssertFalse(first.isFullyResolved)
        XCTAssertTrue(first.readingMetaData.allSatisfy { !$0.isResolved })
        let retry = cache.metaData(for: plan, date: date, userSettings: settings, translations: unlisted)
        XCTAssertFalse(first === retry, "Unavailable data must be retried")

        settings.readerTranslationId = translationID
        let resolved = cache.metaData(for: plan, date: date, userSettings: settings, translations: translations)
        XCTAssertTrue(resolved.isFullyResolved)
        XCTAssertTrue(resolved.readingMetaData.allSatisfy(\.isResolved))
        let reused = cache.metaData(for: plan, date: date, userSettings: settings, translations: translations)
        XCTAssertTrue(resolved === reused, "Resolved metadata should be cached, including genuinely empty readings")
    }

    @concurrent func testACachedCardKeepsTheDayItsReadingsWereChosenFor() async throws {
        let before = NSTimeZone.default
        defer { NSTimeZone.default = before }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let plan = try XCTUnwrap(PlanReads.bundled.getAllPlans().first { ($0.duration ?? 0) >= 365 })
        let date = try XCTUnwrap(Calendar.iso8601.date(from:
            DateComponents(year: 2026, month: 3, day: 10, hour: 0, minute: 30)))
        var settings = UserSettings()
        settings.readerTranslationId = translationID
        let card = cache.metaData(for: plan, date: date, userSettings: settings, translations: translations)
        XCTAssertTrue(card.isFullyResolved)
        XCTAssertEqual(card.displayDay, 69)

        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        XCTAssertEqual(Calendar.planYearPosition(of: date)?.day, 68, "the test's own way of moving west")
        XCTAssertEqual(card.displayDay, 69)
        XCTAssertEqual(card.yearPosition?.days, 365)
    }
}

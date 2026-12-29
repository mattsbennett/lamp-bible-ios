import Foundation
import GRDB
import LampCore
import LampModuleKit
import XCTest
@testable import Lamp_Bible

final class QuizReadsTests: XCTestCase {
    @MainActor
    func testLibrarySortsInstalledQuizzesByNaturalName() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: "UPDATE quiz_modules SET name = CASE id WHEN 'practice' THEN 'Quiz 10' ELSE 'Quiz 2' END")
        }
        try await convert(store, fetching: nil)
        let rows = try await QuizLibraryItem.load(database: store, includeBundle: false)
        XCTAssertEqual(rows.map { $0.module.id }, ["review", "practice"])
        XCTAssertTrue(rows.allSatisfy { !$0.bundled })
    }

    func testLibraryKeepsInstalledQuizForMatchingExactID() throws {
        let bundled = QuizModule(id: "caf\u{e9}", planId: "start", name: "Bundled", ageGroupsJson: "[]")
        var installed = bundled
        installed.name = "My quiz"
        var other = bundled
        other.id = "cafe\u{301}"
        let rows = QuizLibraryItem.merge(bundled: [bundled, other], installed: [installed])
        XCTAssertEqual(rows.count, 2)
        let match = try XCTUnwrap(rows.first { $0.id == LampExactID(installed.id) })
        XCTAssertEqual(match.module.name, "My quiz")
        XCTAssertFalse(match.bundled)
        XCTAssertTrue(rows.contains { $0.id == LampExactID(other.id) && $0.bundled })
    }

    func testLibraryWithoutQuizzesIsEmpty() async throws {
        let store = try await UserModulesFixture.claimed(in: self)
        let rows = try await QuizLibraryItem.load(database: store, includeBundle: false)
        XCTAssertTrue(rows.isEmpty)
    }

    func testLibraryDayIncludesEveryReadingInPassageOrder() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                UPDATE quiz_questions SET sv = 1001002, ev = 1001002
                WHERE quiz_module_id = 'review' AND question_index = 0
                """)
        }
        try await convert(store, fetching: nil)
        let questions = try store.quizzes.questionsForDay(moduleId: "review", day: 1, ageGroup: "adult")
        XCTAssertEqual(questions.map(\.sv), [1001001, 1001002])
        XCTAssertTrue(try store.quizzes.questionsForDay(moduleId: "review", day: 2, ageGroup: "adult").isEmpty)
        XCTAssertTrue(try store.quizzes.questionsForDay(moduleId: "review", day: 1, ageGroup: "child").isEmpty)
    }

    private func convert(
        _ store: ModuleDatabase, fetching server: LibraryServer?, kinds: [ModuleType] = [.quiz]
    ) async throws {
        let job = LibraryConversion(database: store, phone: store.phone,
                                    support: store.documentsURL.appendingPathComponent("Support"),
                                    kinds: kinds, exceptionDefaults: conversionDefaults(), availableBytes: { _ in .max })
        if let server {
            let bundle = await server.file(LampSyncSettingsStore.path)
            let manifest = try LampSyncSettingsBundle.decode(XCTUnwrap(bundle).data).manifest
            await job.run(.init(source: UserModulesFixture.source, storage: LibraryServerStorage(server: server),
                                manifest: manifest))
            let paths = await server.fetches.sorted()
            XCTAssertEqual(paths, ["Quizzes/practice.lamp", "Quizzes/review.lamp"])
        } else {
            await job.run(nil)
        }
        XCTAssertTrue(store.isClaimed(.quiz))
        // An accidental read of the old copy must fail even though a real
        // conversion keeps the same rows in both places.
        try store.write { try $0.execute(sql: "DELETE FROM quiz_questions; DELETE FROM quiz_modules") }
    }

    /// Encode the complete phone records, including the raw JSON and
    /// optional count. Only question row IDs are local.
    private func answers(_ store: ModuleDatabase) throws -> [Data] {
        let reads = store.quizzes
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let modules = try reads.getAllQuizModules()
        XCTAssertEqual(modules.map(\.id), ["review", "practice"])
        XCTAssertEqual(modules.map(\.questionsPerReading), [nil, 1])
        XCTAssertEqual(modules.map(\.name), ["Day one", "Practice"])
        XCTAssertEqual(modules.map(\.planId), ["start", "start"])
        XCTAssertEqual(modules.map(\.description), ["Creation", nil])
        XCTAssertEqual(modules.map { $0.ageGroups.map { [$0.id, $0.label, $0.ageRange] } },
                       [[["adult", "Adult", "18+"]], [["adult", "Adult", "18+"]]])
        var values = [try encoder.encode(modules)]
        let plan = try reads.getQuizModulesForPlan(planId: "start")
        XCTAssertEqual(plan.map(\.id), modules.map(\.id))
        XCTAssertTrue(try reads.getQuizModulesForPlan(planId: "other").isEmpty)
        values.append(try encoder.encode(plan))

        var headers: [LampSearchedModule] = []
        let sources = try ModuleSearch(database: store).userQuizDatabases(filter: .default)
        XCTAssertEqual(sources.map(\.id).sorted(), ["quiz:practice", "quiz:review"])
        var indexes: [Int] = []
        for source in sources {
            try source.read { db in
                headers += try QuizReads.searchedModules(in: db)
                let ids = try Int64.fetchAll(db, sql: "SELECT id FROM quiz_questions")
                let positions = try QuizReads.searchPositions(in: db, rowIDs: ids)
                XCTAssertEqual(positions.count, ids.count)
                indexes += positions.values.map(\.index)
                XCTAssertTrue(positions.values.allSatisfy {
                    $0.day == 1 && $0.sv == 1_001_001 && $0.group == LampExactID("adult")
                })
            }
        }
        XCTAssertEqual(indexes.sorted(), [0, 0, 1])
        XCTAssertEqual(headers.sorted { $0.name < $1.name }, modules.map { LampSearchedModule(id: $0.id, name: $0.name) })
        for module in modules {
            let id = module.id
            let header = try XCTUnwrap(reads.getQuizModule(id: id))
            XCTAssertEqual(try encoder.encode(header), try encoder.encode(module))
            values.append(try encoder.encode(header))
            let groups = try reads.getQuizQuestionAgeGroups(moduleId: id)
            let days = try reads.getQuizDays(moduleId: id)
            let count = try reads.getQuizQuestionCount(moduleId: id)
            XCTAssertEqual(groups, ["adult"])
            XCTAssertEqual(days, [1])
            XCTAssertEqual(count, id == "review" ? 2 : 1)
            values += [try encoder.encode(groups), try encoder.encode(days), try encoder.encode(count)]
            let questions = try reads.getQuizQuestionsForReading(
                moduleId: id, day: 1, sv: 1_001_001, ev: 1_001_001, ageGroup: "adult"
            )
            XCTAssertEqual(try reads.questionsForDay(moduleId: id, day: 1, ageGroup: "adult"), questions)
            XCTAssertEqual(questions.map(\.questionIndex), Array(0..<count))
            XCTAssertEqual(questions.map { QuizTextParser.parse($0.questionJson).text }, id == "review"
                ? ["Who was with God in the beginning?", "Who created the heavens?"] : ["What did God create?"])
            XCTAssertEqual(questions.map { QuizTextParser.parse($0.answerJson).text }, id == "review"
                ? ["The Word.", "God."] : ["The heavens and the earth."])
            XCTAssertEqual(questions.map(\.theme), Array(repeating: "narrative", count: count))
            XCTAssertEqual(questions.map(\.christFocused), id == "review" ? [true, false] : [false])
            XCTAssertEqual(questions.map(\.references), Array(repeating: [1_001_001], count: count))
            XCTAssertEqual(questions.map(\.crossReferences), id == "review" ? [[43_001_001], nil] : [nil])
            for var question in questions {
                let single = try XCTUnwrap(reads.getQuizQuestion(moduleId: id, rowID: question.id))
                XCTAssertEqual(try encoder.encode(single), try encoder.encode(question))
                question.id = 0
                values.append(try encoder.encode(question))
            }
        }
        XCTAssertNil(try reads.getQuizModule(id: "missing"))
        XCTAssertNil(try reads.getQuizQuestion(moduleId: "missing", rowID: 1))
        return values
    }

    func testEveryReadAfterFetchAndRebuild() async throws {
        var found: [[Data]] = []
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self)
            try await convert(store, fetching: fetch ? server : nil)
            found.append(try answers(store))
        }
        XCTAssertEqual(found[0], found[1])
    }

    func testRemovedFileKeepsOtherQuizzesAndOtherKinds() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: "UPDATE plans SET name = 'God' WHERE id = 'start'") }
        try await convert(store, fetching: nil, kinds: [.quiz, .plan])
        // Keep the published listing, as a reader racing a removal would see it.
        let files = try store.phone.installedModules()
        let removed = try XCTUnwrap(files.first { $0.module.id == "practice" })
        try FileManager.default.removeItem(at: removed.fileURL)
        XCTAssertTrue(try store.phone.installedModules().contains { $0.module.id == "practice" })
        XCTAssertEqual(try store.quizzes.getAllQuizModules().map(\.id), ["review"])
        XCTAssertEqual(try store.quizzes.getQuizModulesForPlan(planId: "start").map(\.id), ["review"])

        let filter = ModuleSearchFilter(types: [.quiz, .plan], moduleIds: ["practice", "review", "start"])
        let page = try await ModuleSearch(database: store).searchByKind(query: "God", filter: filter)
        XCTAssertEqual(page.results.filter { $0.moduleType == .quiz }.map(\.moduleId), ["review", "review"])
        XCTAssertEqual(page.results.filter { $0.moduleType == .plan }.map(\.moduleId), ["start"])
    }

    func testDamagedQuizKeepsOtherQuizzesInListsAndSearch() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store, fetching: nil)
        let url = try XCTUnwrap(store.phone.library.installedDatabaseURL(moduleID: "practice"))
        try Data("not a database".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try store.quizzes.getQuizModule(id: "practice"))
        XCTAssertEqual(try store.quizzes.getAllQuizModules().map(\.id), ["review"])
        XCTAssertEqual(try store.quizzes.getQuizModulesForPlan(planId: "start").map(\.id), ["review"])
        let filter = ModuleSearchFilter(types: [.quiz], moduleIds: ["practice", "review"])
        let hits = try await ModuleSearch(database: store).search(query: "God", filter: filter)
        XCTAssertEqual(hits.map(\.moduleId), ["review", "review"])
    }

    #if DEBUG
    func testCancelledQuizListThrowsInsteadOfSkippingAFile() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store, fetching: nil)
        // Reopen with cold readers and cancel on the second file.
        let reopened = try ModuleDatabase(at: store.fileURL)
        let phone = reopened.phone
        phone.afterOpen.withLock { hook in
            hook = { [weak phone] in
                if phone?.openCount == 2 { throw CancellationError() }
            }
        }
        XCTAssertThrowsError(try reopened.quizzes.getAllQuizModules()) {
            XCTAssertTrue($0 is CancellationError)
        }
    }
    #endif

    func testInstalledQuizSearchPropagatesGatherAndResultErrors() async throws {
        struct MappingFailure: Error {}
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store, fetching: nil)
        let search = ModuleSearch(database: store)
        let request = LampModuleSearchRequest(query: "God", kinds: [.quiz])
        for failMapping in [false, true] {
            let sources = LampModuleSearchSources(
                shape: ModuleSearch.resultShape,
                databases: { _ in try search.userQuizDatabases(filter: .default) },
                results: { _, _, _, _ in
                    if failMapping { throw MappingFailure() }
                    return []
                },
                translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
            )
            XCTAssertThrowsError(try LampModuleSearch.gather(request, perKind: 4, from: sources)) {
                XCTAssertTrue(failMapping ? $0 is MappingFailure : $0 is LampModuleSearch.ResultsNotOneForEachHit)
            }
        }
    }

    func testEqualNamesUseID() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { try $0.execute(sql: "UPDATE quiz_modules SET name = 'Quiz'") }
        func checkOrder() throws {
            XCTAssertEqual(try store.quizzes.getAllQuizModules().map(\.id), ["practice", "review"])
            XCTAssertEqual(try store.quizzes.getQuizModulesForPlan(planId: "start").map(\.id), ["practice", "review"])
        }
        try await convert(store, fetching: nil)
        let files = try store.phone.installedModules().sorted { $0.module.id > $1.module.id }
        try await store.phone.load { files }
        try checkOrder()
    }

    func testUnparsableRowIDDoesNotShiftLaterPositions() throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.read { db in
            let ids = try Int64.fetchAll(db, sql: """
                SELECT id FROM quiz_questions WHERE quiz_module_id = 'review' ORDER BY question_index
                """)
            let hits = [String(try XCTUnwrap(ids.first)), "bad", String(try XCTUnwrap(ids.last))].map {
                LampModuleSearchResult(id: "quiz:review:\($0)", kind: .quiz, moduleID: "review",
                                       moduleName: "Review", title: $0, snippet: "")
            }
            let results = try ModuleSearch.results(from: hits, kind: .quiz, in: db, source: "quiz:review")
            XCTAssertEqual(results.map(\.title), hits.map(\.title))
            XCTAssertEqual(results.map { $0.quizPosition?.index }, [0, nil, 1])
        }
    }

    func testSheetWaitsForGroupAndResetsForShorterList() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store, fetching: nil)
        let questions = try store.quizzes.getQuizQuestionsForReading(
            moduleId: "review", day: 1, sv: 1_001_001, ev: 1_001_001, ageGroup: "adult"
        )
        var sheet = QuizSheetState()
        XCTAssertTrue(sheet.isLoading)
        sheet.apply(questions, for: "adult") {}
        XCTAssertFalse(sheet.isLoading)
        sheet.currentIndex = 1
        sheet.showAnswer = true
        XCTAssertEqual(sheet.currentQuestion?.questionIndex, 1)
        var stopped = false
        sheet.apply(Array(questions.prefix(1)), for: "adult") { stopped = true }
        XCTAssertTrue(stopped)
        XCTAssertFalse(sheet.showAnswer)
        XCTAssertEqual(sheet.currentQuestion?.questionIndex, 0)

        sheet.requestedAgeGroup = "children"
        XCTAssertTrue(sheet.isLoading)
        XCTAssertNil(sheet.currentQuestion)
        sheet.apply([], for: "children") {}
        XCTAssertFalse(sheet.isLoading)
        XCTAssertTrue(sheet.questions.isEmpty)
    }

    private struct Hit: Equatable {
        let module: String
        let name: String
        let question: String
        let answer: String
        let verse: Int?
        let phrase: Bool
    }

    private let withGod = Hit(module: "review", name: "Day one", question: "Who was with God in the beginning?",
                              answer: "The Word.", verse: 1_001_001, phrase: false)
    private let creator = Hit(module: "review", name: "Day one", question: "Who created the heavens?",
                              answer: "<mark>God</mark>.", verse: 1_001_001, phrase: false)
    private let created = Hit(module: "practice", name: "Practice", question: "What did God create?",
                              answer: "The heavens and the earth.", verse: 1_001_001, phrase: false)

    private func search(_ store: ModuleDatabase) async throws -> [[Hit]] {
        let search = ModuleSearch(database: store)
        var filter = ModuleSearchFilter(types: [.quiz], moduleIds: ["practice", "review"])
        var pages: [[Hit]] = []
        for limit in [1, 2, 10] {
            let page = try await search.searchByKind(query: "God", filter: filter, limit: limit)
            XCTAssertEqual(page.moreIn, limit < 3 ? [.quiz] : [])
            XCTAssertEqual(page.results.count, min(limit, 3))
            XCTAssertEqual(Set(page.results.map(\.id)).count, page.results.count)
            pages.append(page.results.map { hit in
                XCTAssertTrue(hit.id.hasPrefix("quiz:installed:\(hit.moduleId):"))
                return Hit(module: hit.moduleId, name: hit.moduleName, question: hit.title, answer: hit.snippet,
                           verse: hit.verseId, phrase: hit.holdsPhrase)
            })
        }
        filter.moduleIds = ["practice"]
        let chosen = try await search.search(query: "God", filter: filter)
        XCTAssertEqual(chosen.map(\.moduleId), ["practice"])
        return pages
    }

    func testSearchKeepsOrderAfterFetchAndRebuild() async throws {
        for fetch in [true, false] {
            let (store, server, _) = try await UserModulesFixture.agreed(in: self)
            try await convert(store, fetching: fetch ? server : nil)
            let pages = try await search(store)
            XCTAssertEqual(pages, [[created], [created, withGod], [created, withGod, creator]])
        }
    }

    func testSearchTiesUseReadingOrderAcrossFilesBeforeLimiting() async throws {
        let store = try UserModulesFixture.settled(in: self)
        // The first file by ID matches later in the plan. Both first
        // questions have the same rank, so discovery order decides.
        try store.write { db in
            try db.execute(sql: "UPDATE quiz_questions SET day = 2 WHERE quiz_module_id = 'practice'")
        }
        try await convert(store, fetching: nil)
        let pages = try await search(store)
        XCTAssertEqual(pages, [[withGod], [withGod, created], [withGod, created, creator]])
    }

    func testTiedFilesShareGatherLimitBesideBundledQuiz() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store, fetching: nil)
        let search = ModuleSearch(database: store)
        // Force the opposite of ID order. The first two hits have the
        // same reading position, regardless of the order files arrive.
        let files = try search.userQuizDatabases(filter: .default).sorted { $0.id > $1.id }
        XCTAssertEqual(files.map(\.id), ["quiz:review", "quiz:practice"])
        let bundle = try UserModulesFixture.empty(in: self)
        try bundle.write { db in
            try db.execute(sql: """
                INSERT INTO quiz_modules (id, plan_id, name, age_groups_json) VALUES ('daily', 'start', 'Daily', '[]');
                INSERT INTO quiz_questions
                    (id, quiz_module_id, day, sv, ev, age_group, question_index, question_json, answer_json, theme)
                VALUES (1, 'daily', 1, 1001001, 1001001, 'adult', 0, '{"text":"Who is God?"}', '{"text":"Creator"}', 'narrative');
                """)
        }
        let bundled = LampModuleSearchDatabase(id: "bundled", modules: QuizReads.searchedModules(in:),
                                               read: { try bundle.read($0) })
        let sources = LampModuleSearchSources(
            shape: ModuleSearch.resultShape,
            databases: { _ in files + [bundled] },
            results: { hits, kind, source, db in
                try ModuleSearch.results(from: hits, kind: kind, in: db, source: source.id)
            },
            translations: { [] }, verses: nil, dictionaries: nil, plans: nil, highlights: nil
        )
        let request = LampModuleSearchRequest(query: "God", kinds: [.quiz])
        func page(perKind: Int) throws -> [String] {
            let found = try XCTUnwrap(LampModuleSearch.gather(request, perKind: perKind, from: sources))
            return try ModuleSearch.rankedPage(found, limit: 4, perKind: perKind).results.map(\.id)
        }
        XCTAssertEqual(try page(perKind: 1), ["quiz:installed:practice:1", "quiz:bundled:daily:1"])
        XCTAssertEqual(try page(perKind: 2), [
            "quiz:installed:practice:1", "quiz:installed:review:1", "quiz:bundled:daily:1"
        ])
    }

    func testCombinedQuizLimitPreservesOtherKindsShare() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try store.write { db in
            try db.execute(sql: """
                INSERT INTO quiz_questions
                    (quiz_module_id, day, sv, ev, age_group, question_index, question_json, answer_json, theme)
                SELECT quiz_module_id, day + 1, sv, ev, age_group, question_index, question_json, answer_json, theme
                FROM quiz_questions
                """)
        }
        // At limit three, four highlights beside four quiz candidates get
        // the remainder slot. Six quiz candidates would take it instead.
        func page() throws -> [ModuleType] {
            let search = ModuleSearch(database: store)
            let request = LampModuleSearchRequest(query: "God", kinds: [.quiz, .highlights])
            let sources = LampModuleSearchSources(
                shape: ModuleSearch.resultShape,
                databases: { _ in try search.userQuizDatabases(filter: .default) },
                results: { hits, kind, source, db in
                    try ModuleSearch.results(from: hits, kind: kind, in: db, source: source.id)
                },
                translations: { [] }, verses: nil, dictionaries: nil, plans: nil,
                highlights: { limit in
                    (0..<limit).map { index in
                        ModuleSearchResult(id: String(index), moduleId: "set", moduleName: "Set", moduleType: .highlights,
                                           title: "God", snippet: "", verseId: 1_001_001, rank: 0)
                    }
                }
            )
            let found = try XCTUnwrap(LampModuleSearch.gather(request, perKind: 4, from: sources))
            return try ModuleSearch.rankedPage(found, limit: 3, perKind: 4).results.map(\.moduleType)
        }
        try await convert(store, fetching: nil)
        XCTAssertEqual(try page(), [.quiz, .highlights, .highlights])
    }

    // PhoneLibrary refuses every read on main. Start there and require both
    // questions numbered 1 to arrive from their own files through the sheet.
    @MainActor func testSheetReadsOffMainAndResolvesCollidingRowIDs() async throws {
        let store = try UserModulesFixture.settled(in: self)
        try await convert(store, fetching: nil)
        let stale = await QuizSearchResultSheet.loadQuestion(resultId: "quiz:user:review:2", database: store)
        XCTAssertNil(stale, "an old row ID must not open a different question after the claim")
        for (id, word) in [("review", "beginning"), ("practice", "create")] {
            let question = await QuizSearchResultSheet.loadQuestion(resultId: "quiz:installed:\(id):1", database: store)
            XCTAssertEqual(question?.quizModuleId, id)
            XCTAssertTrue(try XCTUnwrap(question).questionJson.contains(word))
        }
    }
}

// Exercise one open database in the compiled-module and search fixtures.
extension ModuleSearch {
    static func quizResults(
        in db: Database,
        source: String,
        query: LampSearchQuery,
        filter: ModuleSearchFilter,
        limit: Int
    ) throws -> [ModuleSearchResult] {
        let modules = try searchedModules(of: .quiz, in: db, filter: filter)
        return try LampModuleSearch.quizzes(in: db, modules: modules, query: query, limit: limit).map {
            quizResult($0, source: source)
        }
    }
}

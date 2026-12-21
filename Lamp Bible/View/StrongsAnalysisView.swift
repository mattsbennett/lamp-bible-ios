// The Septuagint section still omits failed reads from its counts. Its
// subjects are bundled. The comparison of installed translations below
// reports every translation it could not read.
import SwiftUI
import LampCore
import LampModuleKit

/// A failed comparison says nothing about how the missing text tags the word.
struct TranslationComparison {
    var unsearched: [String] = []

    var note: String? { SearchScripture.omission(unsearched, shortName: SearchScripture.shortName(of:)) }

    func taggedNowhere(_ analyses: [LampStrongsAnalysis]) -> Bool {
        unsearched.isEmpty && LampStrongsPresence.absent(from: analyses)
    }

    func renderingNote(othersTagIt: Bool) -> String {
        if othersTagIt { return "How each translation renders it is under Compare." }
        if let note { return note + "." }
        return "No other installed translation tags this word."
    }

    mutating func accept(_ result: Result<LampStrongsAnalysis?, Error>, for id: String) -> LampStrongsAnalysis? {
        switch result {
        case .success(let found):
            // A text tagging none of the key's language has nothing to compare.
            guard let found, found.wordCount > 0 else { return nil }
            return found
        case .failure:
            unsearched.append(id)
            return nil
        }
    }
}

/// A Strong's key to analyse, for a sheet or a pushed page.
struct StrongsAnalysisItem: Identifiable, Hashable {
    let key: String
    var id: String { key }
}

/// The same word's analysis in another text over the same books: the Greek
/// or Hebrew text whose tags give what a translation's lack.
struct StrongsAnalysisInText: Hashable {
    let key: String
    let translationId: String
    let bookRange: ClosedRange<Int>?
}

/// How many renderings and companions the analysis lists.
private let strongsAnalysisListed = 8

/// A key's headword and short meaning, from the bundled lexicons keyed by
/// Strong's. The lemma and gloss are core's, as the Mac names a word: the
/// lemma Strong's gives, else another's, and a lexicon's own gloss (TBESG's,
/// for Greek, which has the Septuagint's extended numbers too), read as its
/// head where it lists senses of one word. Where no lexicon has a gloss, the
/// phone's card still says something, as it always has: Dodson's short
/// definition, which is a gloss, else Strong's own definition, the shortest
/// the bundle has for Hebrew.
struct StrongsHeadword: Sendable {
    let lemma: String?
    let transliteration: String?
    let gloss: String?

    static func lookUp(_ key: String) -> StrongsHeadword {
        let database = BundledModuleDatabase.shared
        let language = BundledModuleDatabase.Lexicon.language(ofStrongs: key)
        let entries = database.lexicons()
            .filter { $0.language == language && $0.isKeyedByStrongs }
            .compactMap { lexicon in
                (try? database.getDictionaryEntry(moduleId: lexicon.moduleId, key: key))
                    .map { (lexicon: lexicon, entry: $0) }
            }
        let named = LampStrongsHeadword.merging(entries.map { found in
            LampDictionaryResult(
                entryID: found.entry.id,
                moduleID: found.lexicon.moduleId,
                moduleName: found.lexicon.name,
                key: found.entry.key,
                lemma: found.entry.lemma,
                transliteration: found.entry.transliteration,
                pronunciation: found.entry.pronunciation,
                senses: LampDictionarySense.senses(fromJSON: found.entry.sensesJson)
            )
        })[LampStrongsKey.normalized(key)]
        let strongs = entries.first { $0.lexicon.lexiconKey == "strongs" }?.entry
        let dodson = entries.first { $0.lexicon.lexiconKey == "dodson" }?.entry
        return StrongsHeadword(
            lemma: named?.lemma,
            transliteration: named?.transliteration,
            gloss: named?.shortGloss
                ?? dodson?.senses.first?.shortDefinition?.plainText
                ?? strongs?.senses.first?.definition?.plainText
        )
    }
}

/// The analysis in a sheet of its own, from the Strong's sheet or the results
/// of a Strong's search. A companion opens its own analysis on the same stack.
struct StrongsAnalysisSheet: View {
    let key: String
    let translationId: String
    /// The books a search was narrowed to, which its analysis opens on.
    var bookRange: ClosedRange<Int>? = nil
    /// The host's reader, which a verse opens in: the host says which
    /// translation it shows, and the verse is mapped into it.
    var reader: ReaderDestination? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            analysis(of: key)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                            .labelStyle(.iconOnly)
                    }
                }
                .navigationDestination(for: StrongsAnalysisItem.self) { item in
                    analysis(of: item.key)
                }
                .navigationDestination(for: StrongsAnalysisInText.self) { item in
                    analysis(of: item.key, in: item.translationId, bookRange: item.bookRange)
                }
        }
    }

    private func analysis(of key: String) -> StrongsAnalysisView {
        analysis(of: key, in: translationId, bookRange: bookRange)
    }

    private func analysis(of key: String, in translationId: String, bookRange: ClosedRange<Int>?) -> StrongsAnalysisView {
        StrongsAnalysisView(
            key: key,
            translationId: translationId,
            initialBookRange: bookRange,
            reader: reader.map { reader in
                ReaderDestination(translationID: reader.translationID) { verse in
                    dismiss()
                    reader.open(verse)
                }
            }
        )
    }
}

/// What the translation's tags say about one Strong's key
/// (`LampStrongsAnalysis`): how often it occurs, the English that renders it,
/// its forms and grammar, where in the canon it gathers, the keys found with
/// it, and how the other translations tag it. The Mac's analysis in the
/// phone's own design: one page under the headword card, each part a section
/// of it, and every figure a way to narrow the verse list at its foot.
struct StrongsAnalysisView: View {
    let key: String
    let translationId: String
    /// The books the analysis opens on, a search's own; the toolbar's menu
    /// chooses others.
    var initialBookRange: ClosedRange<Int>? = nil
    /// The host's reader, where a verse's Open in Reader goes, mapped from
    /// the numbering the verse is in.
    var reader: ReaderDestination? = nil

    @State private var analysis: LampStrongsAnalysis?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var headword = StrongsHeadword(lemma: nil, transliteration: nil, gloss: nil)
    @State private var companionHeadwords: [String: StrongsHeadword] = [:]
    @State private var occurrencesByVerse: [Int: [LampStrongsAnalysis.Occurrence]] = [:]
    /// What the verse list is narrowed to: a rendering, form, parsing, book
    /// or chapter, chosen from the figure that counts it.
    @State private var filter: LampStrongsFilter?
    /// Ten to begin with, so the sections under the list are in reach;
    /// Show All lists the rest.
    @State private var shownVerseCount = StrongsAnalysisView.firstVerses
    @State private var previewReference: VersePreviewReference?
    /// The books chosen from the toolbar, once chosen; until then, those the
    /// analysis opened on.
    @State private var chosenRange: BookRangeChoice?
    /// The other translations that tag the key, as each is worked out.
    @State private var compared: [LampStrongsAnalysis] = []
    /// Each translation's language as its module declares it, by ID, to
    /// tell a Greek or Hebrew text among those compared.
    @State private var translationLanguages: [String: String] = [:]
    /// What the translation declares was matched to it when its module was
    /// built, said beside what rests on it.
    @State private var tagSources: [LampTranslationSource] = []
    @State private var comparison = TranslationComparison()
    @State private var isComparing = false
    /// Whether Compare's Hebrew and Greek texts are shown. Folded to begin
    /// with, for each word: a companion followed is a new page, and coming
    /// back finds this one as it was left.
    @State private var showsOriginalLanguages = false
    @State private var showsAllRenderings = false
    @State private var showsAllForms = false
    /// Each form read for someone without the language, by form ID, with
    /// what it was read from, so another word or range never shows the
    /// last one's.
    @State private var formReadings: (source: String, byID: [String: LampStrongsFormReading])?
    @State private var showsAllCompanions = false
    @State private var septuagint = SeptuagintLoader()
    /// Closed to begin with: where the forms' spellings come from, and what
    /// the tags leave out, read once rather than every time.
    @State private var isShowingFormNotes = false
    @State private var septuagintPreview: SeptuagintPreview?
    /// The Septuagint book a bar was tapped for, which narrows the Hebrew
    /// words' verses to it. Book numbers are the same in both texts.
    @State private var septuagintBook: Int?
    @State private var isShowingSeptuagintMethod = false
    @State private var isShowingSeptuagintNarrowing = false
    @State private var isShowingEnglishNote = false
    /// Which English the verses read where a Septuagint in English is
    /// installed: that, or the reader's own Bible. Kept, as on the Mac.
    @AppStorage("strongs.analysis.septuagintEnglishIsDirect") private var readsSeptuagintInEnglish = true
    /// Whether each verse shows the Septuagint's Greek under its English.
    /// Off to begin with, since a reader with no Greek never wants it, and
    /// kept. Only the drawing: the Greek is read either way, since the
    /// marks and the settling of doubts are worked out from it.
    @AppStorage("strongs.analysis.septuagintShowsGreek") private var showsSeptuagintGreek = false
    /// The list's own collection view, for the Jump To menu, which a List
    /// can't land on a section's heading by itself.
    @State private var analysisList: UICollectionView?
    @AppStorage("strongs.analysis.spreadGrouping") private var spreadGrouping: LampStrongsSpreadGrouping = .books
    @AppStorage("strongs.analysis.measure") private var measure: LampStrongsSpreadMeasure = .occurrences
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("strongs.analysis.renderingChartAsRing") private var showsRenderingRing = true
    @AppStorage("strongs.analysis.formChartAsRing") private var showsFormRing = true
    /// List or ring, chosen for one word's figure that opened as a list
    /// because one share was nearly all of it. Not stored: the setting
    /// above still decides every other word.
    @State private var ringChoices: [String: Bool] = [:]
    /// Which figures the card prints and what it draws under them, by name.
    /// Per device, as on the Mac: which figures a reader wants at a glance is
    /// how one person reads, not something the library holds about the word.
    @AppStorage("strongs.analysis.cardFigures")
    private var storedCardFigures = LampStrongsCardChoice.standard.storedFigures
    @AppStorage("strongs.analysis.cardChart")
    private var storedCardChart = LampStrongsCardChoice.standard.storedChart
    @State private var isChoosingCardSlots = false

    /// How many of the word's verses are listed before Show All.
    static let firstVerses = 10

    private struct BookRangeChoice: Equatable {
        let range: ClosedRange<Int>?
    }

    /// What one load answers: a change of either works it out again.
    private struct LoadRequest: Equatable {
        let key: String
        let bookRange: ClosedRange<Int>?
    }

    private struct Loaded: Sendable {
        let analysis: LampStrongsAnalysis?
        let headword: StrongsHeadword
        let companions: [String: StrongsHeadword]
        let tagSources: [LampTranslationSource]
    }

    private var bookRange: ClosedRange<Int>? { chosenRange.map(\.range) ?? initialBookRange }

    var body: some View {
        Group {
            if isLoading {
                ProgressView("Counting \(key)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Couldn’t Analyse \(key)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                }
            } else if let analysis, analysis.occurrenceCount > 0 {
                content(analysis)
            } else if isComparing {
                // Whether any translation tags the key is known only once
                // every one has answered.
                ProgressView("Counting \(key)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if comparison.taggedNowhere([analysis].compactMap { $0 } + compared) {
                // Tagged nowhere: most likely a mistyped number, which a page
                // of noughts would pass off as a finding.
                ContentUnavailableView(
                    LampStrongsPresence.title(key: key),
                    systemImage: "chart.bar.xaxis",
                    description: Text(LampStrongsPresence.reason(narrowed: bookRange != nil))
                )
            } else {
                ContentUnavailableView(
                    "Not Tagged Here",
                    systemImage: "chart.bar.xaxis",
                    description: Text((bookRange == nil
                        ? "No word in this translation is tagged \(key)."
                        : "No word in \(SearchBookRange.name(of: bookRange)) is tagged \(key) in this translation.") + (comparison.note.map { " " + $0 } ?? ""))
                )
            }
        }
        // The key is in the headword's pill; the bar says what the page is.
        .navigationTitle("Word Analysis")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                bookRangeMenu
            }
        }
        .task(id: LoadRequest(key: key, bookRange: bookRange)) { await load() }
        .sheet(item: $previewReference) { preview in
            VersePreviewSheet(
                title: Self.referenceTitle(
                    preview.id,
                    bookNames: Dictionary((analysis?.books ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                ),
                verseId: preview.id,
                translationId: translationId,
                highlightQuery: key,
                highlightMode: .strongs,
                reader: reader
            )
        }
        .sheet(item: $septuagintPreview) { preview in
            VersePreviewSheet(
                title: Self.referenceTitle(preview.id, bookNames: [:]),
                verseId: preview.id,
                translationId: translationId,
                highlightQuery: preview.key,
                highlightMode: .strongs,
                reader: reader,
                // From the Hebrew, not the verse previewed, which is already
                // mapped into the translation read.
                source: preview.source
            )
        }
    }

    private func load() async {
        let key = key
        let translationId = translationId
        let range = bookRange
        isLoading = true
        loadError = nil
        filter = nil
        shownVerseCount = Self.firstVerses
        compared = []
        comparison = TranslationComparison()
        isComparing = false
        // A pass over the translation's tagged verses, or its index, and a
        // few lexicon lookups: off the main thread.
        let loaded = await Task.detached(priority: .userInitiated) { () -> Result<Loaded, Error> in
            Result {
                let analysis = try TranslationDatabase.shared.analyzeStrongs(
                    key: key, translationId: translationId, bookRange: range
                )
                var companions: [String: StrongsHeadword] = [:]
                for companion in analysis?.companions ?? [] {
                    companions[companion.key] = StrongsHeadword.lookUp(companion.key)
                }
                return Loaded(
                    analysis: analysis,
                    headword: StrongsHeadword.lookUp(key),
                    companions: companions,
                    tagSources: TranslationDatabase.shared.tagSources(of: translationId)
                )
            }
        }.value
        guard !Task.isCancelled else { return }
        switch loaded {
        case .success(let loaded):
            analysis = loaded.analysis
            headword = loaded.headword
            companionHeadwords = loaded.companions
            tagSources = loaded.tagSources
            occurrencesByVerse = Dictionary(grouping: loaded.analysis?.occurrences ?? [], by: \.reference)
        case .failure(let error):
            analysis = nil
            loadError = error.localizedDescription
        }
        isLoading = false
        guard loadError == nil else { return }
        // Counting from the first look, so nothing says no other translation
        // tags the word before the others are counted.
        isComparing = true
        await septuagint.loadWords(key: key)
        await loadComparison(key: key, range: range)
        // The Septuagint's Hebrew, counted in the Hebrew text and crossed
        // with its tags: shown open, so read with the page, after the
        // translations the sections above it need. Told the English chosen
        // before any of its rows is read.
        septuagint.readsSeptuagintInEnglish = readsSeptuagintInEnglish
        await septuagint.loadCounts(key: key, translationId: translationId, lemma: headword.lemma)
        // Asked with every load, since a failed read leaves it unanswered;
        // it returns at once once answered.
        await septuagint.resolveSeptuagintInEnglish(key: key)
    }

    /// The other translations that tag the key, each worked out in turn
    /// behind the first and shown as it arrives: counts only, without the
    /// verses' text, which nothing here reads.
    private func loadComparison(key: String, range: ClosedRange<Int>?) async {
        let current = analysis?.translationID ?? translationId
        let inventory = await Task.detached(priority: .utility) {
            Result { try TranslationDatabase.shared.translationsForSearch() }
        }.value
        guard !Task.isCancelled else { return }
        guard case .success(let list) = inventory else {
            comparison.unsearched = [TranslationSearchPage.library]
            isComparing = false
            return
        }
        comparison.unsearched = list.unsearched.filter { !LampExactID.same($0, current) }
        translationLanguages = Dictionary(list.modules.map { ($0.id, $0.language) }) { first, _ in first }
        for module in list.modules where module.features?.strongs == true && !LampExactID.same(module.id, current) {
            let other = module.id
            let result = await Task.detached(priority: .utility) {
                Result {
                    try TranslationDatabase.shared.analyzeStrongs(
                        key: key, translationId: other, bookRange: range, includingVerseText: false
                    )
                }
            }.value
            guard !Task.isCancelled else { return }
            if let found = comparison.accept(result, for: other) { compared.append(found) }
        }
        isComparing = false
    }

    private func content(_ analysis: LampStrongsAnalysis) -> some View {
        // A reader, so a section can bring Compare into view.
        ScrollViewReader { proxy in
            List {
                Section {
                    summary(analysis)
                        // Set only when it changes, or each update would set it
                        // again and draw again.
                        .background(AnalysisListFinder { found in
                            if analysisList !== found { analysisList = found }
                        })
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        // Every figure counts these numbers, so where they were
                        // matched to the text is said under the figures.
                        ForEach(disclosures(.strongs, for: analysis), id: \.self) { disclosure in
                            Text(disclosure)
                        }
                    }
                    .lampFootnote()
                }
                definitionSection
                    .id(Jump.definition.anchor)
                if analysis.isInKeysOwnLanguage {
                    ownLanguageSection(analysis) {
                        withAnimation { proxy.scrollTo(Self.compareAnchor, anchor: UnitPoint(x: 0.5, y: 0.15)) }
                    }
                    .id(Jump.translatedAs.anchor)
                } else if !analysis.renderings.isEmpty {
                    renderingsSection(analysis)
                        .id(Jump.translatedAs.anchor)
                }
                // A Greek or Hebrew key always has its Forms, which say why
                // where a translation's tags give none.
                if showsForms(analysis) {
                    formsSection(analysis)
                        .id(Jump.forms.anchor)
                }
                if !analysis.grammar.isEmpty {
                    grammarSection(analysis)
                        .id(Jump.grammar.anchor)
                }
                spreadSection(analysis)
                    .id(Jump.spread.anchor)
                if !analysis.companions.isEmpty {
                    companionsSection(analysis)
                        .id(Jump.foundWith.anchor)
                }
                // Its own anchor, which Translated As already scrolls to.
                if !compared.isEmpty || isComparing || !comparison.unsearched.isEmpty {
                    compareSection(analysis)
                }
                verses(analysis)
                    .id(Jump.verses.anchor)
                // Under the word's own verses: the Septuagint is a second
                // subject, read after the first.
                if !septuagint.words.isEmpty || septuagint.own != nil {
                    septuagintSection
                }
            }
            .toolbar {
                // The page's sections, each a tap away: a single column
                // carrying many subjects, kept on one page rather than split
                // into tabs that would hide all but one. On the bottom bar,
                // so the top keeps to Close and the books; at its right,
                // under the thumb, rather than in the middle of the page.
                ToolbarItemGroup(placement: .bottomBar) {
                    Spacer()
                    Menu {
                        ForEach(jumps(analysis), id: \.self) { jump in
                            Button(jumpTitle(jump)) {
                                go(to: jump, in: analysis, proxy: proxy)
                            }
                        }
                    } label: {
                        Label("Jump To", systemImage: "list.bullet")
                    }
                    // In the page's order, top to bottom, not reversed to put
                    // the first nearest the button as a bottom menu would.
                    .menuOrder(.fixed)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        // The card at the top sits as far below the bar as it does from the
        // sheet's sides.
        .contentMargins(.top, 16, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 36)
        // An opaque bar over the list: rows pass cleanly under its edge rather
        // than ghosting through a blur or being sliced by an invisible one.
        .toolbarBackground(LampTheme.groupedBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .overlay(alignment: .top) {
            // The bar's lower edge, drawn: rows go under a line, not into air.
            Rectangle()
                .fill(LampTheme.hairline)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
        .task(id: formsSource(of: analysis)) { await readForms(analysis) }
        // The English the Septuagint's rows read: told to the loader, and
        // the rows read again from the other text.
        .onChange(of: readsSeptuagintInEnglish) { _, now in
            septuagint.readsSeptuagintInEnglish = now
            septuagint.forgetVerses()
        }
        .sheet(isPresented: $isChoosingCardSlots) {
            StrongsCardSlotsSheet(
                available: LampStrongsCardChoice.available(for: analysis),
                charts: LampStrongsGrouping.allCases.filter { $0.canDraw(analysis) },
                standIn: cardChoice.standIn(for: analysis),
                figures: $storedCardFigures,
                chart: $storedCardChart
            )
        }
    }

    /// A section the bottom bar's menu goes to.
    enum Jump: CaseIterable {
        case definition, translatedAs, forms, grammar, spread, foundWith, compare, verses, septuagint

        var anchor: String { "jump.\(self)" }
    }

    /// Bring a section into view with its heading at the top.
    ///
    /// A List scrolls only to rows, and only to their top, middle or bottom,
    /// so on its own it lands a section with the heading hidden under the
    /// bar, and can't reach rows it hasn't built yet. So the menu asks the
    /// list's collection view where the section's heading is and goes there,
    /// then settles once the rows on the way have been laid out at their real
    /// heights. Where that isn't to hand, the section's first row at the top.
    private func go(to jump: Jump, in analysis: LampStrongsAnalysis, proxy: ScrollViewProxy) {
        let shown = jumps(analysis)
        // The card above them all is the list's first section, and the
        // Hebrew words' own cards come after the last the menu goes to.
        guard let list = analysisList, let index = shown.firstIndex(of: jump),
              list.numberOfSections >= shown.count + 1
        else {
            proxy.scrollTo(jump == .compare ? Self.compareAnchor : jump.anchor, anchor: .top)
            return
        }
        let section = index + 1
        func offset() -> CGFloat? {
            list.layoutIfNeeded()
            let heading = list.layoutAttributesForSupplementaryElement(
                ofKind: UICollectionView.elementKindSectionHeader,
                at: IndexPath(item: 0, section: section)
            )
            let frame = heading.flatMap { $0.frame.height > 0 ? $0.frame : nil }
                ?? list.layoutAttributesForItem(at: IndexPath(item: 0, section: section))?.frame
            guard let frame else { return nil }
            let top = -list.adjustedContentInset.top
            let bottom = max(top, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
            return min(max(frame.minY - list.adjustedContentInset.top - 4, top), bottom)
        }
        guard let first = offset() else {
            proxy.scrollTo(jump == .compare ? Self.compareAnchor : jump.anchor, anchor: .top)
            return
        }
        list.setContentOffset(CGPoint(x: 0, y: first), animated: false)
        DispatchQueue.main.async {
            if let settled = offset(), abs(settled - list.contentOffset.y) > 1 {
                list.setContentOffset(CGPoint(x: 0, y: settled), animated: false)
            }
        }
    }

    private func showsForms(_ analysis: LampStrongsAnalysis) -> Bool {
        !analysis.forms.isEmpty || "GH".contains(LampStrongsKey.normalized(analysis.key).first ?? " ")
    }

    /// The sections this page has, in its order, by the same tests that
    /// draw them, so the menu never offers one that isn't there.
    private func jumps(_ analysis: LampStrongsAnalysis) -> [Jump] {
        Jump.allCases.filter { jump in
            switch jump {
            case .definition, .spread, .verses: true
            case .translatedAs: analysis.isInKeysOwnLanguage || !analysis.renderings.isEmpty
            case .forms: showsForms(analysis)
            case .grammar: !analysis.grammar.isEmpty
            case .foundWith: !analysis.companions.isEmpty
            case .compare: !compared.isEmpty || isComparing || !comparison.unsearched.isEmpty
            case .septuagint: !septuagint.words.isEmpty || septuagint.own != nil
            }
        }
    }

    /// Each by the heading it scrolls to.
    private func jumpTitle(_ jump: Jump) -> String {
        switch jump {
        case .definition: "Definition"
        case .translatedAs: "Translated As"
        case .forms: "Forms"
        case .grammar: "Grammar"
        case .spread: spreadTitle
        case .foundWith: "Found With"
        case .compare: "Compare"
        case .verses: "Verses"
        case .septuagint: septuagint.own == nil ? LampSeptuagintSection.title : LampSeptuagintSection.ownUseTitle
        }
    }

    /// A section's title, set as a heading rather than a grey caption.
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.bold))
            .foregroundStyle(Color(uiColor: .label))
            .textCase(nil)
            .padding(.top, 6)
    }

    /// A small heading over a run of rows inside a section.
    private func rowCaption(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(LampTheme.caption)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 2, trailing: 16))
            .accessibilityAddTraits(.isHeader)
    }

    /// Choosing the filter already in force widens it a step, a chapter to
    /// its book, else clears it, so the same tap both narrows and widens.
    private func choose(_ next: LampStrongsFilter?) {
        guard let next else { return }
        filter = filter == next ? next.widened : next
        shownVerseCount = Self.firstVerses
    }

    // MARK: Books in range

    /// The books analysed: every book, a testament, a part of the canon, or
    /// one book, in the key's own testament, as a search narrows its books.
    private var bookRangeMenu: some View {
        let testament = key.hasPrefix("G") ? SearchBookRange.newTestament
            : key.hasPrefix("H") ? SearchBookRange.oldTestament : 1...66
        let parts = LampStrongsAnalysis.canonSections.filter { testament.contains($0.books.lowerBound) }
        return Menu {
            Picker("Books", selection: Binding(
                get: { bookRange },
                set: { chosenRange = BookRangeChoice(range: $0) }
            )) {
                Text(SearchBookRange.name(of: nil)).tag(ClosedRange<Int>?.none)
                if testament != 1...66 {
                    Text(SearchBookRange.name(of: testament)).tag(Optional(testament))
                } else {
                    Text(SearchBookRange.name(of: SearchBookRange.oldTestament)).tag(Optional(SearchBookRange.oldTestament))
                    Text(SearchBookRange.name(of: SearchBookRange.newTestament)).tag(Optional(SearchBookRange.newTestament))
                }
                ForEach(parts, id: \.name) { part in
                    Text(part.name).tag(Optional(part.books))
                }
            }
            Menu("One Book") {
                ForEach(Array(testament), id: \.self) { book in
                    Button {
                        chosenRange = BookRangeChoice(range: book...book)
                    } label: {
                        if bookRange == book...book {
                            Label(BookOsisCache.shared.displayName(for: book), systemImage: "checkmark")
                        } else {
                            Text(BookOsisCache.shared.displayName(for: book))
                        }
                    }
                }
            }
        } label: {
            Label(
                "Books: \(rangeName(bookRange))",
                systemImage: bookRange == nil ? "books.vertical" : "books.vertical.fill"
            )
        }
    }

    /// A range by the name the menu gives it: a part of the canon by its own.
    private func rangeName(_ range: ClosedRange<Int>?) -> String {
        if let range, range.count > 1,
           let part = LampStrongsAnalysis.canonSections.first(where: { $0.books == range }) {
            return part.name
        }
        return SearchBookRange.name(of: range)
    }

    // MARK: Summary

    private func summary(_ analysis: LampStrongsAnalysis) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(headword.lemma ?? analysis.key)
                        .font(.system(size: 44, weight: .semibold, design: .serif))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(analysis.key)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary.opacity(0.75))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(LampTheme.tileFill, in: Capsule())
                    // As the Mac's card has it, and the dictionary's entries.
                    PronounceButton(key: analysis.key, size: 20)
                    Spacer(minLength: 0)
                    // On the card rather than on a tile: the chart under the
                    // figures is chosen here too, which no tile owns.
                    Button {
                        isChoosingCardSlots = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 18, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Choose this card’s figures and chart")
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let transliteration = headword.transliteration, !transliteration.isEmpty {
                        Text(transliteration)
                            .font(.system(.title3, design: .serif))
                            .italic()
                            .foregroundStyle(LampTheme.readerText.opacity(0.8))
                    }
                    if let gloss = headword.gloss, !gloss.isEmpty {
                        Text(gloss)
                            .font(.title3.weight(.medium))
                    }
                }
            }

            // The figures the reader chose, those this word can answer: a
            // label over a large number, its unit small beside it, to take
            // in at a glance.
            let figures = cardChoice.readings(of: analysis)
            if !figures.isEmpty {
                // Apart, so a unit as long as the commonest's “love” never
                // runs into the next tile's number.
                HStack(alignment: .top, spacing: 12) {
                    ForEach(figures) {
                        statTile(label: $0.figure.title, value: $0.reading.value, unit: $0.reading.of ?? "")
                    }
                }
                .accessibilityElement(children: .ignore)
                // The row read as a row. One tile at a time is three numbers
                // where the card says a sentence.
                .accessibilityLabel(cardChoice.spoken(of: analysis))
            }

            switch cardChoice.chart(for: analysis) {
            case .books?:
                StrongsCanonStrip(books: analysis.books, color: barColor)
            case let grouping?:
                let divisions = grouping.divisions(of: analysis)
                let slices = LampStrongsShare.slices(from: divisions.map(\.division))
                let readings = formReadings(of: analysis)
                StrongsCardShareBar(
                    slices: slices,
                    filters: Dictionary(
                        divisions.map { (String($0.division.id), $0.filter) },
                        uniquingKeysWith: { first, _ in first }
                    ),
                    // A form's division is its place in the list of forms,
                    // as the Forms ring keys its details.
                    asides: grouping == .forms
                        ? Dictionary(uniqueKeysWithValues: analysis.forms.enumerated().compactMap { index, form in
                            readings[form.id]?.transliteration.map { (String(index), $0) }
                        })
                        : [:],
                    isOriginalLanguage: grouping == .forms,
                    color: { shareColor($0, of: slices) },
                    choose: choose
                )
            case nil:
                EmptyView()
            }
        }
        .padding(.vertical, 12)
        .listRowBackground(heroBackground)
    }

    /// The headword card's ground: a step lighter than the sheet in dark, so
    /// it stands off it, and warmed at its top corner by a soft glow of the
    /// accent, the one place the analysis is lit rather than laid out.
    private var heroBackground: some View {
        LampTheme.heroCard
            .overlay {
                RadialGradient(
                    colors: [Color.accentColor.opacity(colorScheme == .dark ? 0.13 : 0.16), Color.accentColor.opacity(0)],
                    center: .topTrailing,
                    startRadius: 0,
                    endRadius: 300
                )
            }
    }

    private func statTile(label: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.footnote.weight(.medium))
                .foregroundStyle(LampTheme.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            // The unit beside the number where it fits, else under it. It can
            // be a word as well as "of 27", the commonest's “loving
            // devotion”, and with no hover a word cut short can't be read.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    statValue(value)
                    if !unit.isEmpty {
                        statUnit(unit)
                            .lineLimit(1)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    statValue(value)
                    statUnit(unit)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statValue(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 34, weight: .bold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private func statUnit(_ unit: String) -> some View {
        Text(unit)
            .font(.system(.subheadline, design: .rounded).weight(.semibold))
            .foregroundStyle(.secondary)
    }

    /// The card's slots as they are stored, read forgivingly in core so a
    /// name this app does not know leaves the standard three.
    private var cardChoice: LampStrongsCardChoice {
        LampStrongsCardChoice(storedFigures: storedCardFigures, storedChart: storedCardChart)
    }

    // MARK: Definition

    /// The whole entry, a page of its own: what someone looking a word up
    /// came for, one tap from the figures without pushing them down.
    private var definitionSection: some View {
        Section {
            NavigationLink {
                StrongsDefinitionPage(key: key, translationId: translationId, onNavigateToVerse: reader?.open)
            } label: {
                Label {
                    Text("Definition")
                } icon: {
                    Image(systemName: "character.book.closed")
                        .foregroundStyle(.tint)
                }
            }
        }
    }

    // MARK: Renderings

    /// The reader's list-or-ring setting, except where one share is nearly
    /// all of the figure: that opens as a list, as on the Mac, because the
    /// ring would say only that one thing (core decides when). Switching it
    /// there is remembered for that word, not stored as the setting.
    private func ringBinding(
        _ part: String,
        stored: Binding<Bool>,
        counts: [Int],
        of analysis: LampStrongsAnalysis
    ) -> Binding<Bool> {
        let id = "\(part)|\(analysis.key)|\(analysis.translationID)"
        let isDominated = LampStrongsShare.isDominated(counts)
        return Binding(
            get: { ringChoices[id] ?? (isDominated ? false : stored.wrappedValue) },
            set: { chosen in
                if isDominated { ringChoices[id] = chosen } else { stored.wrappedValue = chosen }
            }
        )
    }

    private func renderingsSection(_ analysis: LampStrongsAnalysis) -> some View {
        let asRing = ringBinding(
            "renderings", stored: $showsRenderingRing,
            counts: analysis.renderings.map(\.count), of: analysis
        )
        return Section {
            Picker("Chart", selection: asRing) {
                Text("List").tag(false)
                Text("Ring").tag(true)
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            if asRing.wrappedValue {
                // A Greek text translates as its own Greek, said in Latin
                // letters beside it, as the forms are.
                share(
                    of: LampStrongsGrouping.renderings.divisions(of: analysis),
                    isOriginalLanguage: rendersInGreek(analysis),
                    details: Dictionary(uniqueKeysWithValues: analysis.renderings.enumerated().map { index, rendering in
                        (String(index), ShareDetail(aside: LampGreekTransliteration.latinIfGreek(rendering.text)))
                    })
                )
            } else {
                renderings(analysis)
            }
        } header: {
            sectionHeader("Translated As")
        } footer: {
            Text("Tap one to filter the verse list below.")
                .lampFootnote()
        }
    }

    /// For a text in the key's own language, TAGNT for a Greek key or TAHOT
    /// for a Hebrew one: what it "translates as" is the key's own spellings,
    /// which Forms lists below with their Latin letters, so the section says
    /// where each translation's English is instead, and goes there.
    private func ownLanguageSection(
        _ analysis: LampStrongsAnalysis,
        showCompare: @escaping () -> Void
    ) -> some View {
        let name = analysis.translationAbbreviation ?? analysis.translationName
        let language = LampStrongsKey.normalized(analysis.key).first == "H" ? "Hebrew" : "Greek"
        // Compare answers only where another translation tags the word: the
        // English tag a Septuagint's Old Testament word in Hebrew, so it may
        // have none. Said as on the Mac, and no button to an empty answer.
        // Translations alone: another Hebrew or Greek text tagging it would
        // promise renderings under Compare, and lead to a fold of texts.
        let othersTagIt = isComparing
            || compared.contains {
                $0.translationID != translationId && !originalLanguageIDs.contains($0.translationID)
                    && $0.occurrenceCount > 0
            }
        return Section {
            Text("\(name) is the \(language) text itself, so its words are the forms below. \(comparison.renderingNote(othersTagIt: othersTagIt))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if othersTagIt {
                Button("Compare Translations", action: showCompare)
            }
        } header: {
            sectionHeader("Translated As")
        }
    }

    /// Whether the text translates the word as its own Greek, as TAGNT does:
    /// its renderings are then set as the forms are, in the serif.
    private func rendersInGreek(_ analysis: LampStrongsAnalysis) -> Bool {
        analysis.renderings.contains { LampGreekTransliteration.latinIfGreek($0.text) != nil }
    }

    @ViewBuilder
    private func renderings(_ analysis: LampStrongsAnalysis) -> some View {
        let listed = showsAllRenderings
            ? analysis.renderings
            : Array(analysis.renderings.prefix(strongsAnalysisListed))
        countRows(
            listed.map { rendering in
                CountedRow(
                    id: rendering.id,
                    title: rendering.text.isEmpty ? "(no English word)" : rendering.text,
                    detail: rendering.variants
                        .filter { $0.text != rendering.text }
                        .prefix(3)
                        .map(\.text)
                        .joined(separator: ", "),
                    count: rendering.count,
                    filter: .rendering(id: rendering.id, text: rendering.text),
                    aside: LampGreekTransliteration.latinIfGreek(rendering.text)
                )
            },
            isOriginalLanguage: rendersInGreek(analysis)
        )
        if !showsAllRenderings && analysis.renderings.count > strongsAnalysisListed {
            Button("Show All \(analysis.renderings.count)") {
                showsAllRenderings = true
            }
        }
    }

    // MARK: Forms and grammar

    private func formsSection(_ analysis: LampStrongsAnalysis) -> some View {
        let readings = formReadings(of: analysis)
        let asRing = ringBinding(
            "forms", stored: $showsFormRing,
            counts: analysis.forms.map(\.count), of: analysis
        )
        return Section {
            if !analysis.forms.isEmpty {
                Picker("Chart", selection: asRing) {
                    Text("List").tag(false)
                    Text("Ring").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowSeparator(.hidden)
                if asRing.wrappedValue {
                    share(
                        of: LampStrongsGrouping.forms.divisions(of: analysis),
                        isOriginalLanguage: true,
                        details: Dictionary(uniqueKeysWithValues: analysis.forms.enumerated().map { index, form in
                            (String(index), ShareDetail(
                                aside: readings[form.id]?.transliteration,
                                line: formLine(readings[form.id])
                            ))
                        }),
                        whole: analysis.occurrenceCount,
                        leftOut: unspelledLine(analysis)
                    )
                } else {
                    forms(analysis)
                }
            }
            formGaps(analysis)
        } header: {
            sectionHeader("Forms")
        } footer: {
            // Why one word has several spellings, for a reader new to the
            // language, and what each spelling below is shown with: only
            // where the spellings are listed. Where they aren't, the section
            // is only the way to the text that lists them (owner, Nov 2026).
            if !analysis.forms.isEmpty {
                Text(LampStrongsFormReading.note(for: analysis, readings: Array(readings.values))
                    + " Tap one to filter the verse list below.")
                    .lampFootnote()
            }
        }
    }

    /// What the form readings are read from: the word, the translation and
    /// its books, and how many occurrences.
    private func formsSource(of analysis: LampStrongsAnalysis) -> String {
        "\(analysis.key)|\(analysis.translationID)|\(String(describing: bookRange))|\(analysis.occurrenceCount)"
    }

    /// Reads each form from the translation's own tags, off the main thread:
    /// it reads every occurrence, which for an article or a common verb runs
    /// to thousands.
    private func readForms(_ analysis: LampStrongsAnalysis) async {
        let source = formsSource(of: analysis)
        guard formReadings?.source != source else { return }
        let readings = await Task.detached(priority: .userInitiated) {
            LampStrongsFormReading.readings(of: analysis)
        }.value
        guard !Task.isCancelled else { return }
        formReadings = (source, Dictionary(readings.map { ($0.form.id, $0) }) { first, _ in first })
    }

    private func formReadings(of analysis: LampStrongsAnalysis) -> [String: LampStrongsFormReading] {
        guard let formReadings, formReadings.source == formsSource(of: analysis) else { return [:] }
        return formReadings.byID
    }

    /// A form's line under its spelling: what it does, and the English it
    /// became, as "“of …” · here “of love”". Only this translation's own: a
    /// Greek or Hebrew text has no English, and none is borrowed.
    private func formLine(_ reading: LampStrongsFormReading?) -> String? {
        guard let reading else { return nil }
        let english = reading.renderedAs.isEmpty
            ? nil
            : "here " + reading.renderedAs.map { "“\($0)”" }.joined(separator: ", ")
        let parts = [reading.role, english].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The sentences saying what the translation declares was matched to it
    /// for `part` when its module was built.
    private func disclosures(_ part: LampTranslationSource.Part, for analysis: LampStrongsAnalysis) -> [String] {
        LampTranslationSource.disclosures(
            tagSources.filter { $0.part == part },
            translationName: analysis.translationAbbreviation ?? analysis.translationName,
            strongsKey: analysis.key
        )
    }

    /// Where the spellings were matched to the text when its module was
    /// built, so they are not read as the translation's own print; then what
    /// its tags don't say about the word's forms, so a figure that can't be
    /// given reads as missing rather than miscounted, and the text in the
    /// word's own language whose tags do say it.
    @ViewBuilder
    private func formGaps(_ analysis: LampStrongsAnalysis) -> some View {
        let matched = analysis.forms.isEmpty ? [] : disclosures(.forms, for: analysis)
        // Not until the readings are in, which the grammar's gap is read
        // from, unless there are no forms to read.
        let isRead = formReadings?.source == formsSource(of: analysis) || analysis.forms.isEmpty
        let gaps = isRead
            ? LampStrongsFormReading.gaps(of: analysis, readings: Array(formReadings(of: analysis).values))
            : []
        if analysis.forms.isEmpty, !gaps.isEmpty {
            // With no forms to list, what the tags leave out is all the
            // section says, so it is said outright rather than folded under
            // a label (owner, Nov 2026).
            VStack(alignment: .leading, spacing: 6) {
                ForEach(gaps, id: \.self) { line in
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        } else if !matched.isEmpty || !gaps.isEmpty {
            // Behind a disclosure, as the Septuagint is, and as on the Mac:
            // set out in full they were several paragraphs of fine print
            // between the reader and the forms. The label stays, so it is
            // still said that there is something to know.
            let name = analysis.translationAbbreviation ?? analysis.translationName
            DisclosureGroup(isExpanded: $isShowingFormNotes) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(matched + gaps, id: \.self) { line in
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            } label: {
                Text(matched.isEmpty
                    ? "What \(name)\u{2019}s tags leave out"
                    : "Where \(name)\u{2019}s spellings come from")
                    .font(.subheadline)
            }
        }
        if !gaps.isEmpty, let original = originalText(for: analysis) {
            let name = original.translationAbbreviation ?? original.translationName
            NavigationLink(value: StrongsAnalysisInText(
                key: analysis.key,
                translationId: original.translationID,
                bookRange: bookRange
            )) {
                Text("Open in \(name)")
                    // Apart from the notes above it, which it isn't part of.
                    .padding(.top, 8)
            }
            .accessibilityHint("Analyses \(analysis.key) in \(name), whose tags give each spelling and its grammar")
        }
    }

    /// The text in the key's own language among those compared, with the
    /// forms this translation's tags lack: TAGNT for a Greek key, TAHOT for a
    /// Hebrew one, found by the language its module declares rather than by
    /// name. Of two, the one sharing the most verses, so the Septuagint is
    /// not offered for a New Testament word.
    private func originalText(for analysis: LampStrongsAnalysis) -> LampStrongsAnalysis? {
        let languages = LampStrongsKey.normalized(analysis.key).first == "H" ? ["hbo", "he", "arc"] : ["grc"]
        let verses = Set(analysis.references)
        return compared
            .filter { other in
                !other.forms.isEmpty
                    && translationLanguages[other.translationID].map { language in
                        languages.contains { language.lowercased().hasPrefix($0) }
                    } == true
            }
            .max { verses.intersection($0.references).count < verses.intersection($1.references).count }
    }

    @ViewBuilder
    private func forms(_ analysis: LampStrongsAnalysis) -> some View {
        let listed = showsAllForms ? analysis.forms : Array(analysis.forms.prefix(strongsAnalysisListed))
        let readings = formReadings(of: analysis)
        countRows(
            listed.map { form in
                CountedRow(
                    id: form.id,
                    title: form.text,
                    detail: formLine(readings[form.id]) ?? "",
                    count: form.count,
                    filter: .form(form.text),
                    aside: readings[form.id]?.transliteration,
                    detailIsReading: true
                )
            },
            isOriginalLanguage: true
        )
        if !showsAllForms && analysis.forms.count > strongsAnalysisListed {
            Button("Show All \(analysis.forms.count) Forms") {
                showsAllForms = true
            }
        }
    }

    /// Each feature's values as chips beside their counts, so a parsing reads
    /// at a glance without a bar for every tense and case.
    private func grammarSection(_ analysis: LampStrongsAnalysis) -> some View {
        Section {
            ForEach(LampGrammarFeature.allCases, id: \.self) { feature in
                let values = analysis.grammar.filter { $0.feature == feature }
                if !values.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(feature.title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(LampTheme.caption)
                            .accessibilityAddTraits(.isHeader)
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(values, id: \.value) { value in
                                filterChip(
                                    value.value,
                                    count: value.count,
                                    filter: .grammar(feature: feature, value: value.value)
                                )
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 12, trailing: 16))
                }
            }
        } header: {
            sectionHeader("Grammar")
        } footer: {
            Text("How it is parsed where it occurs. Tap one to filter the verse list below.")
                .lampFootnote()
        }
    }

    /// A figure the verse list can be narrowed to: a rendering or a form.
    private struct CountedRow: Identifiable {
        let id: String
        let title: String
        let detail: String
        let count: Int
        let filter: LampStrongsFilter
        /// A form's Latin letters, beside its spelling.
        var aside: String? = nil
        /// Whether the detail is a line to read, wrapped, rather than a
        /// glance at variants.
        var detailIsReading = false

        /// A row whether used once or not: a chip would drop its reading.
        var isRead: Bool { detailIsReading && !detail.isEmpty }
    }

    /// Those used more than once get a row and a bar; those used once share
    /// one row of chips, where a bar each told nothing, unless there is a
    /// reading of them to give.
    @ViewBuilder
    private func countRows(_ rows: [CountedRow], isOriginalLanguage: Bool) -> some View {
        let most = max(rows.map(\.count).max() ?? 1, 1)
        let repeated = rows.filter { $0.count > 1 || rows.count <= 3 || $0.isRead }
        let once = rows.filter { !($0.count > 1 || rows.count <= 3 || $0.isRead) }
        ForEach(repeated) { row in
            countRow(row, most: most, isOriginalLanguage: isOriginalLanguage)
        }
        if !once.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Once each")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(LampTheme.caption)
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(once) { row in
                        filterChip(
                            row.title, count: nil, filter: row.filter,
                            isOriginalLanguage: isOriginalLanguage, aside: row.aside
                        )
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 12, trailing: 16))
        }
    }

    private func countRow(_ row: CountedRow, most: Int, isOriginalLanguage: Bool) -> some View {
        let isSelected = filter == row.filter
        return Button {
            choose(row.filter)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(row.title)
                                .font(isOriginalLanguage ? .system(.title3, design: .serif) : .body)
                                .fontWeight(isSelected ? .semibold : .regular)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            if let aside = row.aside {
                                Text(aside)
                                    .font(.system(.subheadline, design: .serif).italic())
                                    .foregroundStyle(LampTheme.caption)
                                    .lineLimit(1)
                            }
                        }
                        if !row.detail.isEmpty {
                            Text(row.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(row.detailIsReading ? nil : 1)
                        }
                    }
                    Spacer(minLength: 8)
                    if isSelected {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill")
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                    Text("\(row.count)")
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                }
                StrongsBarTrack(
                    fraction: CGFloat(row.count) / CGFloat(most),
                    // A neutral share: colour in this view means more or
                    // fewer than expected, and the accent means chosen.
                    color: isSelected ? Color.accentColor : StrongsBarTrack.neutral,
                    height: 6
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// A chip that narrows the verses to its figure, its count beside it
    /// where there is one to give, and its Latin letters where it is Greek.
    private func filterChip(
        _ title: String,
        count: Int?,
        filter chipFilter: LampStrongsFilter,
        isOriginalLanguage: Bool = false,
        aside: String? = nil
    ) -> some View {
        let isSelected = filter == chipFilter
        let said = aside.map { "\(title) \($0)" } ?? title
        return Button {
            choose(chipFilter)
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(isOriginalLanguage
                        ? .system(.subheadline, design: .serif).weight(isSelected ? .semibold : .regular)
                        : .subheadline.weight(isSelected ? .semibold : .regular))
                if let aside {
                    Text(aside)
                        .font(.system(.footnote, design: .serif).italic())
                        .foregroundStyle(LampTheme.caption)
                }
                if let count {
                    Text("\(count)")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                }
            }
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(isSelected ? Color.accentColor.opacity(0.14) : LampTheme.tileFill)
            )
            .overlay {
                if isSelected { Capsule().strokeBorder(Color.accentColor, lineWidth: 1) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(said), \($0)" } ?? "\(said), once")
        .accessibilityHint("Filters the verse list")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Spread

    /// Occurrences unless a rate means something here: the grid shades
    /// chapters and has none to give.
    private var activeMeasure: LampStrongsSpreadMeasure {
        spreadGrouping.usesMeasure ? measure : .occurrences
    }

    private var spreadTitle: String {
        switch spreadGrouping {
        case .books: "By Book"
        case .sections: "By Section"
        case .chapters: "By Chapter"
        }
    }

    /// Where the word occurs, and nothing else: renderings and forms have
    /// their own sections above. Books and sections are bars, chapters the
    /// grid, so how it is drawn follows from what it is grouped by.
    private func spreadSection(_ analysis: LampStrongsAnalysis) -> some View {
        Section {
            spreadMenus
            if let grouping = spreadGrouping.bars {
                spreadBars(analysis, grouping: grouping)
                // The card's key for the arrows and shades, as the
                // Septuagint's bars have it, in place of a sentence.
                StrongsExpectationLegend()
                    .listRowSeparator(.hidden, edges: .top)
            } else {
                chapterGrid(analysis)
            }
        } header: {
            sectionHeader(spreadTitle)
        } footer: {
            Text(spreadFootnote)
                .lampFootnote()
        }
    }

    /// What to group by and what to count, as menus that state the choice in
    /// a word: segmented bars would outweigh the chart.
    private var spreadMenus: some View {
        HStack(spacing: 10) {
            Menu {
                Picker("Group By", selection: $spreadGrouping) {
                    ForEach(LampStrongsSpreadGrouping.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                menuLabel("By \(spreadGrouping.title)")
            }
            .buttonStyle(.plain)
            if spreadGrouping.usesMeasure {
                Menu {
                    Picker("Measure", selection: $measure) {
                        ForEach(LampStrongsSpreadMeasure.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    menuLabel(measure.title)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 8, trailing: 16))
    }

    private func menuLabel(_ title: String) -> some View {
        LampMenuChip(title: title)
    }

    private var spreadFootnote: String {
        guard spreadGrouping.usesMeasure else {
            return "A square for each chapter, darker where the word is commoner. Tap one to filter the verse list below."
        }
        // The legend under the bars names the shades; this says in plain
        // words what they mean, which a key can't.
        let parts = spreadGrouping == .books ? "books" : "sections"
        return "↑ and ↓ mark \(parts) that use the word more or less often than their size would suggest. Tap one to filter the verse list below."
    }

    /// The figure a bar is drawn to: a count, or a rate to two places.
    private func measureLabel(_ bar: LampStrongsSpreadBar) -> String {
        guard bar.occurrenceCount > 0 else { return "–" }
        switch activeMeasure {
        case .occurrences: return "\(bar.occurrenceCount)"
        case .perThousandWords: return bar.value.formatted(.number.precision(.fractionLength(2)))
        }
    }

    @ViewBuilder
    private func spreadBars(_ analysis: LampStrongsAnalysis, grouping: LampStrongsGrouping) -> some View {
        let entries = grouping.divisions(of: analysis)
        let bars = LampStrongsSpread.bars(entries.map(\.division), measure: activeMeasure)
        if grouping == .books {
            let barsByBook = Dictionary(bars.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            ForEach(Array(bookGroups(analysis.books).enumerated()), id: \.offset) { _, group in
                if !group.name.isEmpty {
                    Text(group.name.uppercased())
                        .font(.caption.weight(.semibold))
                        .tracking(0.6)
                        .foregroundStyle(LampTheme.caption)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 2, trailing: 16))
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(group.books) { book in
                    if let bar = barsByBook[book.id] {
                        barRow(bar, filter: .book(number: book.id), nameWidth: 112)
                        if openBook == book.id, !book.chapters.isEmpty {
                            chapterStrip(book)
                        }
                    }
                }
            }
        } else {
            ForEach(Array(zip(entries, bars)), id: \.0.id) { entry, bar in
                barRow(bar, filter: entry.filter, nameWidth: 132)
            }
        }
    }

    /// The book whose chapters show beneath it: the one the list is narrowed
    /// to, or whose chapter it is narrowed to.
    private var openBook: Int? {
        switch filter {
        case .book(let number): number
        case .chapter(let book, _): book
        default: nil
        }
    }

    private func barRow(_ bar: LampStrongsSpreadBar, filter barFilter: LampStrongsFilter?, nameWidth: CGFloat) -> some View {
        let isSelected = barFilter != nil && (filter == barFilter || {
            if case .book(let book) = barFilter, case .chapter(book, _) = filter { return true }
            return false
        }())
        // A section names several books, which no one filter says.
        return barRow(bar, isSelected: isSelected, isTappable: barFilter != nil, nameWidth: nameWidth) {
            choose(barFilter)
        }
    }

    /// A bar as the spread draws it, whatever a tap on it narrows.
    private func barRow(
        _ bar: LampStrongsSpreadBar,
        isSelected: Bool,
        isTappable: Bool,
        nameWidth: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        let isEmpty = bar.occurrenceCount == 0
        return Button {
            // A part without the word has no verses to narrow to.
            guard !isEmpty else { return }
            action()
        } label: {
            HStack(spacing: 10) {
                Text(bar.name)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .frame(width: nameWidth, alignment: .leading)
                StrongsBarTrack(
                    fraction: CGFloat(bar.share),
                    color: barColor(bar.expectation),
                    height: 10
                )
                Text(measureLabel(bar))
                    .font(.subheadline.weight(isEmpty ? .regular : .semibold))
                    .monospacedDigit()
                    .foregroundStyle(isEmpty ? Color.secondary : Color.primary)
                    .frame(minWidth: 24, alignment: .trailing)
                // Its share of every occurrence, which was all a ring of the
                // same figures said; a part without the word leaves it blank.
                if activeMeasure == .occurrences {
                    PercentColumn(text: isEmpty ? "" : LampStrongsSpread.percent(bar.fractionOfOccurrences))
                }
                Image(systemName: bar.expectation == .fewer ? "arrow.down" : "arrow.up")
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(barColor(bar.expectation))
                    .opacity(bar.expectation == .asExpected ? 0 : 1)
                    .frame(width: 14)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Not disabled, which would fade the row past reading: a zero is
        // a finding too.
        .allowsHitTesting(!isEmpty && isTappable)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(bar.name), \(bar.occurrenceCount) times\(isEmpty ? "" : ", \(LampStrongsSpread.percent(bar.fractionOfOccurrences))")\(expectationPhrase(bar.expectation))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The chosen book's chapters as short columns, each a way to narrow the
    /// verses to that chapter. Tapping the chosen one goes back to the book.
    private func chapterStrip(_ book: LampStrongsAnalysis.Division) -> some View {
        let most = max(book.chapters.map(\.occurrenceCount).max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Chapters of \(book.name)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(LampTheme.caption)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(book.chapters) { chapter in
                        let chapterFilter = LampStrongsFilter.chapter(book: book.id, number: chapter.number)
                        let isChosen = filter == chapterFilter
                        let isEmpty = chapter.occurrenceCount == 0
                        VStack(spacing: 3) {
                            Capsule()
                                .fill(isChosen ? Color.accentColor : isEmpty ? StrongsBarTrack.track : StrongsBarTrack.neutral)
                                .frame(width: 10, height: isEmpty ? 3 : max(5, 44 * CGFloat(chapter.occurrenceCount) / CGFloat(most)))
                            Text("\(chapter.number)")
                                .font(.caption2.weight(isChosen ? .bold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(isChosen ? Color.accentColor : LampTheme.caption)
                        }
                        .frame(minWidth: 20, minHeight: 62, alignment: .bottom)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !isEmpty { choose(chapterFilter) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Chapter \(chapter.number), \(chapter.occurrenceCount) times")
                        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
                    }
                }
            }
        }
        .listRowSeparator(.hidden, edges: .top)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 10, trailing: 16))
    }

    /// Every chapter of each book holding the word, shaded against the
    /// busiest chapter anywhere, so one occurrence never looks like many.
    @ViewBuilder
    private func chapterGrid(_ analysis: LampStrongsAnalysis) -> some View {
        ForEach(LampStrongsGrid.rows(from: analysis.books)) { row in
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(row.name)
                        .font(.subheadline.weight(openBook == row.id ? .semibold : .regular))
                        .foregroundStyle(openBook == row.id ? Color.accentColor : Color.primary)
                    Spacer(minLength: 8)
                    Text("\(row.occurrenceCount)")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                FlowLayout(spacing: 3, lineSpacing: 3) {
                    ForEach(row.cells) { cell in
                        let cellFilter = LampStrongsFilter.chapter(book: row.id, number: cell.number)
                        let isChosen = filter == cellFilter
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(cell.occurrenceCount == 0
                                ? StrongsBarTrack.track
                                : Color.accentColor.opacity(0.25 + 0.75 * cell.intensity))
                            .frame(width: 15, height: 15)
                            .overlay {
                                if isChosen {
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .strokeBorder(Color.primary, lineWidth: 2)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if cell.occurrenceCount > 0 { choose(cellFilter) }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(row.name) \(cell.number), \(cell.occurrenceCount) times")
                            .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 10, trailing: 16))
        }
    }

    // MARK: Share

    /// More about a slice than its name, for a figure that needs reading: a
    /// form's Latin letters beside it, and what it does under it.
    private struct ShareDetail {
        var aside: String?
        var line: String?
    }

    /// Each part's share as core slices it, the largest six and the rest as
    /// "Other", each named slice a way to filter the verses.
    @ViewBuilder
    ///
    /// `whole` is the count the slices are part of where it can be more than
    /// they add up to: a word's occurrences, some of which have no spelling
    /// to be a slice of. The hole then says "113 of 116", not a total the
    /// occurrence list contradicts, and `leftOut` says why under the ring.
    private func share(
        of entries: [LampStrongsChartDivision],
        isOriginalLanguage: Bool = false,
        details: [String: ShareDetail] = [:],
        whole: Int? = nil,
        leftOut: String? = nil
    ) -> some View {
        let slices = LampStrongsShare.slices(from: entries.map(\.division))
        let filters = Dictionary(
            entries.map { (String($0.division.id), $0.filter) },
            uniquingKeysWith: { first, _ in first }
        )
        let total = slices.reduce(0) { $0 + $1.value }
        let isShort = (whole ?? total) > total
        VStack(spacing: 8) {
            StrongsShareRing(slices: slices, total: total, whole: isShort ? whole : nil) { index in
                shareColor(index, of: slices)
            }
            .frame(maxWidth: .infinity)
            if isShort, let leftOut {
                Text(leftOut)
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 6)
        // No rule under the ring: the list's separator starts where a row's
        // text does, which for a centred ring is half way across, and the
        // key's rows below are plainly a new run without one.
        .listRowSeparator(.hidden, edges: .bottom)
        // "Other" names nothing to filter by, so its row is no button.
        ForEach(Array(slices.enumerated()), id: \.element.id) { index, slice in
            let sliceFilter = slice.isOther ? nil : filters[slice.id] ?? nil
            let isSelected = sliceFilter != nil && filter == sliceFilter
            let detail = slice.isOther ? nil : details[slice.id]
            Button {
                choose(sliceFilter)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(shareColor(index, of: slices))
                            .frame(width: 10, height: 10)
                        // A form in the serif its list sets it in; "Other"
                        // is English, whatever the slices name.
                        Text(slice.name)
                            .font(isOriginalLanguage && !slice.isOther
                                ? .system(.body, design: .serif).weight(isSelected ? .semibold : .regular)
                                : .subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            .lineLimit(1)
                        if let aside = detail?.aside {
                            Text(aside)
                                .font(.system(.subheadline, design: .serif).italic())
                                .foregroundStyle(LampTheme.caption)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text("\(slice.value)")
                            .font(.subheadline)
                            .monospacedDigit()
                        // Wide enough for "100%", a word with one spelling.
                        Text(LampStrongsSpread.percent(slice.fraction))
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(LampTheme.caption)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(minWidth: 40, alignment: .trailing)
                    }
                    if let line = detail?.line {
                        Text(line)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            // Under the name, past the swatch.
                            .padding(.leading, 18)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sliceFilter == nil)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    /// Under the Forms ring, where some occurrences have no spelling and so
    /// no slice: why its total is short of the occurrence list's. As the
    /// Mac says it.
    private func unspelledLine(_ analysis: LampStrongsAnalysis) -> String? {
        let missing = analysis.occurrenceCount - analysis.forms.reduce(0) { $0 + $1.count }
        guard missing > 0 else { return nil }
        let language = LampStrongsKey.normalized(analysis.key).first == "H" ? "Hebrew" : "Greek"
        let name = analysis.translationAbbreviation ?? analysis.translationName
        return missing == 1
            ? "1 occurrence is tagged in \(name) without a \(language) spelling, so the ring leaves it out."
            : "\(missing) occurrences are tagged in \(name) without a \(language) spelling, so the ring leaves them out."
    }

    /// One hue, deepest for the largest slice; the gathered rest faintest,
    /// being a remainder rather than a finding.
    private func shareColor(_ index: Int, of slices: [LampStrongsShare.Slice]) -> Color {
        guard slices.indices.contains(index), !slices[index].isOther else { return Self.shade(0.2) }
        let named = slices.filter { !$0.isOther }.count
        guard named > 1 else { return .accentColor }
        // Steps across three quarters of the range, not three fifths: five
        // shades over 60% were too alike to match a slice to its row.
        return Self.shade(1 - 0.75 * Double(index) / Double(named - 1))
    }

    /// The accent at a share's strength. In light mode it is faded towards
    /// the white card. On a dark card fading darkens it, to maroons too
    /// alike to match a slice to its row, so there it is lightened towards
    /// white instead: the same steps from strong to pale either way.
    static func shade(_ strength: Double) -> Color {
        Color(uiColor: UIColor { traits in
            // The asset by name: UIColor(Color.accentColor) gives the system
            // blue inside a provider, not the app's red.
            let accent = (UIColor(named: "AccentColor") ?? .systemRed).resolvedColor(with: traits)
            guard traits.userInterfaceStyle == .dark else {
                return accent.withAlphaComponent(strength)
            }
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            accent.getRed(&r, green: &g, blue: &b, alpha: &a)
            let toWhite = (1 - strength) * 0.75
            return UIColor(
                red: r + (1 - r) * toWhite,
                green: g + (1 - g) * toWhite,
                blue: b + (1 - b) * toWhite,
                alpha: 1
            )
        })
    }

    /// As the Mac and the deck slides draw them: the accent for more, the
    /// accent paled for as expected, grey for fewer. Told apart by lightness
    /// and by the arrows beside them, not by hue, so they read in any colour
    /// vision and the card holds one colour, not three: blue and orange
    /// beside the red accent were three colour systems on one card.
    private func barColor(_ expectation: LampStrongsAnalysis.Expectation) -> Color {
        Self.expectationColor(expectation)
    }

    static func expectationColor(_ expectation: LampStrongsAnalysis.Expectation) -> Color {
        switch expectation {
        case .more: .accentColor
        case .asExpected: shade(0.5)
        case .fewer: StrongsBarTrack.neutral
        }
    }

    private func expectationPhrase(_ expectation: LampStrongsAnalysis.Expectation) -> String {
        switch expectation {
        case .more: ", more than its length predicts"
        case .fewer: ", fewer than its length predicts"
        case .asExpected: ""
        }
    }

    /// The books in runs of one canon division (Gospels, Paul's Letters…),
    /// in order, so a long list has landmarks.
    private func bookGroups(_ books: [LampStrongsAnalysis.Division]) -> [(name: String, books: [LampStrongsAnalysis.Division])] {
        var groups: [(name: String, books: [LampStrongsAnalysis.Division])] = []
        for book in books {
            let name = LampStrongsAnalysis.canonSections.first { $0.books.contains(book.id) }?.name ?? ""
            if let last = groups.last, last.name == name {
                groups[groups.count - 1].books.append(book)
            } else {
                groups.append((name, [book]))
            }
        }
        return groups
    }

    // MARK: Companions

    private func companionsSection(_ analysis: LampStrongsAnalysis) -> some View {
        Section {
            // In the order given, by how certain each association is. Sorted
            // by how many times chance it is instead, a pairing from two
            // verses would lead.
            let listed = showsAllCompanions
                ? analysis.companions
                : Array(analysis.companions.prefix(strongsAnalysisListed))
            ForEach(listed) { companion in
                companionRow(companion, among: analysis.companions)
            }
            if !showsAllCompanions && analysis.companions.count > strongsAnalysisListed {
                Button("Show All \(analysis.companions.count) Words") {
                    showsAllCompanions = true
                }
            }
        } header: {
            sectionHeader("Found With")
        } footer: {
            Text(LampStrongsCompanionStrength.explanation)
                .lampFootnote()
        }
    }

    private func companionRow(
        _ companion: LampStrongsAnalysis.Companion,
        among companions: [LampStrongsAnalysis.Companion]
    ) -> some View {
        let companionHeadword = companionHeadwords[companion.key]
        let strength = LampStrongsCompanionStrength.fraction(of: companion, among: companions)
        return NavigationLink(value: StrongsAnalysisItem(key: companion.key)) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(companionHeadword?.lemma ?? companion.key)
                            .font(.headline)
                        Text(companion.key)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let gloss = companionHeadword?.gloss, !gloss.isEmpty {
                        Text(gloss)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    // The strength the list is ordered by, against the
                    // strongest here: without it the multipliers beside the
                    // rows read as a list sorted badly.
                    StrongsCompanionStrength(fraction: strength)
                        .padding(.top, 3)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(companion.lift.formatted(.number.precision(.fractionLength(1))))× chance")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                    Text("\(companion.sharedVerseCount) of its \(companion.verseCount)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("\(companion.sharedVerseCount) of its \(companion.verseCount) verses are shared with this word")
    }

    // MARK: Compare

    /// Where Translated As sends a reader of the text in the key's own
    /// language.
    private static let compareAnchor = "compare"

    /// Each translation's count and English for the word, each but the one
    /// being read opening the word's analysis in it: the way from one
    /// translation to another, from any of them.
    ///
    /// The Hebrew and Greek texts come last, folded: their counts say how
    /// often the text uses the word, not how a translator rendered it (owner,
    /// Nov 2026, as on the Mac). The one being read may be among them.
    private func compareSection(_ analysis: LampStrongsAnalysis) -> some View {
        let ordered = LampStrongsAnalysisOrder.ordered([analysis] + compared, activeTranslationID: translationId)
        let split = LampStrongsComparison.split(ordered, originalLanguageIDs: originalLanguageIDs)
        return Section {
            ForEach(split.translations, id: \.translationID) { other in
                compareEntry(other, key: analysis.key)
            }
            if isComparing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Counting the other translations…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let note = comparison.note {
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
            if !split.originalLanguages.isEmpty {
                DisclosureGroup(isExpanded: $showsOriginalLanguages) {
                    Text(LampStrongsComparison.foldNote)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    ForEach(split.originalLanguages, id: \.translationID) { other in
                        compareEntry(other, key: analysis.key)
                    }
                } label: {
                    Text(LampStrongsComparison.foldTitle(count: split.originalLanguages.count))
                        .font(.subheadline)
                }
            }
        } header: {
            sectionHeader("Compare")
        } footer: {
            Text(LampStrongsCompareNote.text)
                .lampFootnote()
        }
        .id(Self.compareAnchor)
    }

    /// One translation's row, opening the word's analysis in it; the one
    /// being read, and one that tags none of the word, have nothing to open.
    @ViewBuilder
    private func compareEntry(_ other: LampStrongsAnalysis, key: String) -> some View {
        if other.translationID == translationId || other.occurrenceCount == 0 {
            compareRow(other, isRead: other.translationID == translationId)
        } else {
            let name = other.translationAbbreviation ?? other.translationName
            NavigationLink(value: StrongsAnalysisInText(
                key: key,
                translationId: other.translationID,
                bookRange: bookRange
            )) {
                compareRow(other, isRead: false)
            }
            .accessibilityHint("Analyses \(key) in \(name)")
        }
    }

    /// The Hebrew and Greek texts among the translations, by the language
    /// each module declares: never by its name, which an English Bible with
    /// "Greek" in its title would be folded away by.
    private var originalLanguageIDs: Set<String> {
        Set(translationLanguages.compactMap { id, language in
            LampTranslationLanguages.strongsSide(of: language) == nil ? nil : id
        })
    }

    private func compareRow(_ other: LampStrongsAnalysis, isRead: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(other.translationAbbreviation ?? other.translationName)
                    .font(.headline)
                if isRead {
                    Text("Reading")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                // A translation can tag the language and still leave this
                // word untagged: the WEB leaves out "love" in John 13:35.
                Text(other.occurrenceCount == 0
                    ? "None tagged"
                    : "\(other.occurrenceCount) in \(other.verseCount) \(other.verseCount == 1 ? "verse" : "verses")")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            // Core's line, as the Mac and the deck slide give it.
            let renderings = LampStrongsRenderingSummary.line(of: other)
            if !renderings.isEmpty {
                Text(renderings)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    // MARK: Septuagint

    /// For a Greek word: what it does in the Septuagint, where that text
    /// tags it — the Testaments side by side and the books it stands in —
    /// and the Hebrew it renders there, each word followable to its own
    /// analysis, then each one's verses, narrowed to those where the
    /// Septuagint uses this Greek word. Said for a reader with no Hebrew and
    /// no Greek. Nothing here is added to the counts above.
    ///
    /// Open, as every other section is: with the Jump To menu a reader
    /// reaches it in a tap, so folding it away only cost another.
    @ViewBuilder
    private var septuagintSection: some View {
        let own = septuagint.own
        // The Greek word's own figures, a card to themselves: nothing said
        // around them, and nothing in it that acts on anything else. Its
        // explanations are under "How this is counted".
        if let own {
            Section {
                ownUseRows(own)
            } header: {
                sectionHeader(LampSeptuagintSection.ownUseTitle)
            }
            .id(Jump.septuagint.anchor)
        }
        // The Hebrew it translates, under its own heading: what the lists
        // are read with, then a card a word. The controls were at the foot of
        // the figures' card, where they read as the book list's and not the
        // lists they act on (owner, Nov 2026).
        if !septuagint.words.isEmpty {
            Section {
                hebrewControls(own: own)
            } header: {
                // Part of the Septuagint section, not a section beside it: a
                // sub-heading in the figures' captions' voice, under "In the
                // Septuagint", with the section's own heading only where there
                // are no figures above it (owner, Nov 2026).
                if own == nil {
                    sectionHeader(LampSeptuagintSection.title)
                } else {
                    Text(LampSeptuagintSection.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LampTheme.caption)
                        .textCase(nil)
                        .padding(.top, 2)
                        .accessibilityAddTraits(.isHeader)
                }
            } footer: {
                // Where the Septuagint doesn't count the word, what can and
                // can't be said of its Greek.
                if own == nil {
                    Text(LampSeptuagintSection.note(greek: headword.lemma, septuagint: septuagint.tagging))
                        .lampFootnote()
                }
            }
            .id(own == nil ? Jump.septuagint.anchor : "septuagint.hebrew")
        }
        // Each Hebrew word a card of its own, headed by the word and how many
        // of its verses are listed: its verses are then plainly its, where in
        // the one card they ran on from the controls above. The heading names
        // the word, so a separate row of the words above went.
        ForEach(septuagint.words) { word in
            let references = hebrewVerses(of: word) ?? []
            // A word with no verse listed still has its card while no book is
            // chosen: it is still what the Greek translates, as the lexicon
            // says, even with no number to count its verses by. Narrowed to
            // a book it hasn't, it goes, as the sentence in the card above says.
            if word.references != nil, !references.isEmpty || septuagintBook == nil {
                SeptuagintWordGroup(
                    word: word,
                    usingGreek: septuagint.renderedVerses[word.id] == nil ? nil : headword.lemma,
                    total: hebrewVerseTotal(of: word),
                    references: references,
                    translationId: translationId,
                    showsGreek: showsSeptuagintGreek,
                    loader: septuagint
                ) { reference, key, source in
                    septuagintPreview = SeptuagintPreview(id: reference, key: key, source: source)
                }
            }
        }
    }

    // MARK: The Septuagint's own use

    /// The Greek word in the Septuagint: the Testaments side by side, the
    /// books it stands in, each a way to narrow the Hebrew words' verses to
    /// that book, and how all of it is counted. Drawn in the accent alone,
    /// as every figure in the analysis is.
    @ViewBuilder
    private func ownUseRows(_ own: LampStrongsAnalysis) -> some View {
        if let contrast = LampSeptuagintSection.contrast(newTestament: septuagint.newTestament, septuagint: own) {
            rowCaption("Verses in each Testament")
            ForEach([contrast.newTestament, contrast.septuagint], id: \.label) { side in
                contrastRow(side, share: contrast.share(of: side))
            }
        }
        let books = own.books.filter { $0.occurrenceCount > 0 }
        if !books.isEmpty {
            // Parallel with "Verses in each Testament" above, and saying what
            // the numbers are, which "Where it stands in the Septuagint"
            // never did (owner, Nov 2026). Not "Verses": the bars count the
            // word's occurrences, or its rate, as the spread's measure is set.
            rowCaption(activeMeasure == .occurrences ? "Occurrences in each book" : "Per 1,000 words in each book")
            // Every book the word stands in. A list saying it hides some of
            // itself read worse than a longer one: λόγος's 35 bars and all
            // (owner, Nov 2026).
            ForEach(LampStrongsSpread.bars(books, measure: activeMeasure)) { bar in
                // Only where there are Hebrew words' verses to narrow.
                barRow(
                    bar,
                    isSelected: septuagintBook == bar.id,
                    isTappable: !septuagint.words.isEmpty,
                    nameWidth: 112
                ) {
                    septuagintBook = septuagintBook == bar.id ? nil : bar.id
                }
            }
            if let book = septuagintBook {
                Button("Showing \(books.first { $0.id == book }?.name ?? "One Book") Only · Show Every Book") {
                    septuagintBook = nil
                }
                .font(.subheadline)
            }
            // The card's key for the arrows and shades, in place of a
            // sentence; what they measure is in the method.
            StrongsExpectationLegend()
                .listRowSeparator(.hidden, edges: .top)
        }
        septuagintMethodology(own)
    }

    /// One Testament's verses holding the word, against the larger of the
    /// two rather than their sum: they are two texts, not two halves of
    /// one. Its columns line up with the book bars under it.
    private func contrastRow(_ side: LampSeptuagintSection.Contrast.Side, share: Double) -> some View {
        HStack(spacing: 10) {
            Text(side.label)
                .font(.subheadline)
                .lineLimit(1)
                .frame(width: 112, alignment: .leading)
            StrongsBarTrack(fraction: CGFloat(share), color: .accentColor, height: 10)
            Text("\(side.verseCount)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .frame(minWidth: 24, alignment: .trailing)
            // Held open, not filled: a share of the two added together is
            // the one figure these counts must never be made into.
            if activeMeasure == .occurrences {
                PercentColumn(text: "")
            }
            Color.clear.frame(width: 14, height: 1)
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(side.label), \(side.verseCount) \(side.verseCount == 1 ? "verse" : "verses") of \(side.source)")
    }

    /// Everything about how the section's figures were reached, under one
    /// heading and closed: what the Septuagint is, what a narrowed list
    /// cannot promise, and what the tags are.
    private func septuagintMethodology(_ own: LampStrongsAnalysis) -> some View {
        DisclosureGroup(isExpanded: $isShowingSeptuagintMethod) {
            VStack(alignment: .leading, spacing: 8) {
                Text(LampSeptuagintSection.ownUseAbout)
                if let contrast = LampSeptuagintSection.contrast(newTestament: septuagint.newTestament, septuagint: own) {
                    let rates = LampSeptuagintSection.contrastCaption(contrast)
                    Text("The New Testament and the Septuagint are different texts, so their verse counts are not added together. The bars only compare one count with the other."
                        + (rates.isEmpty ? "" : " " + rates))
                }
                Text("A book’s ↑ or ↓ says it uses the word more or less often than its size would suggest, by more than chance."
                    + (septuagint.words.isEmpty ? "" : " Tap a book to narrow the Hebrew words’ verses to it."))
                // Only a text that declares its tags were matched rather than
                // printed, in the words its builder wrote.
                if !septuagint.septuagintSources.isEmpty {
                    Text(LampSeptuagintSection.ownUseCaution)
                    // Each part's sources said once, so two of them don't
                    // read as one sentence begun twice.
                    ForEach(LampTranslationSource.disclosures(
                        septuagint.septuagintSources,
                        translationName: own.translationAbbreviation ?? own.translationName,
                        strongsKey: own.key
                    ), id: \.self) { Text($0) }
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.vertical, 2)
        } label: {
            Text(LampSeptuagintSection.methodologyTitle)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: The Hebrew it translates

    /// What the Hebrew words' cards below are read with: which English,
    /// whether the Greek, and how far they are narrowed.
    @ViewBuilder
    private func hebrewControls(own: LampStrongsAnalysis?) -> some View {
        englishChoice
        Toggle(LampSeptuagintSection.OriginalLanguage.title, isOn: $showsSeptuagintGreek)
            .font(.subheadline)
            // The accent, as the app's other switches are, not the system green.
            .tint(.accentColor)
            .accessibilityHint(LampSeptuagintSection.OriginalLanguage.note)
        // No paragraph above the lists: each heading says "14 of 35 verses
        // using ἀγάπη", and how far they are narrowed is one press away.
        // Core's note says something only of a Septuagint that isn't tagged,
        // which the footer gives where the Septuagint doesn't count the word.
        if own != nil {
            let note = LampSeptuagintSection.note(greek: headword.lemma, septuagint: septuagint.tagging)
            if !note.isEmpty {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(LampTheme.caption)
            }
            septuagintNarrowing
        }
        // Until the Hebrew text has been counted there are no lists to show,
        // and an empty space reads as none.
        if septuagint.words.allSatisfy({ $0.references == nil }) {
            ProgressView()
                .frame(maxWidth: .infinity)
        } else if let book = septuagintBook,
                  septuagint.words.allSatisfy({ hebrewVerses(of: $0)?.isEmpty != false }) {
            Text("None of these Hebrew words’ verses is in \(septuagint.own?.books.first { $0.id == book }?.name ?? "that book").")
                .font(.subheadline)
                .foregroundStyle(LampTheme.caption)
        }
    }

    /// Which English the verses read, where a reader has both: only drawn
    /// when there is a choice, with what each one gives and costs.
    @ViewBuilder
    private var englishChoice: some View {
        // Not where the reader's own Bible is the Septuagint in English:
        // "ABP | ABP", and the second would ask it for the Hebrew word,
        // which it doesn't tag, and blank every row.
        if LampSeptuagintSection.EnglishChoice.isOffered(
            septuagintInEnglish: septuagint.septuagintInEnglish,
            readersTranslationID: translationId
        ) {
            // Each reading by the module it is, which a reader can check:
            // "Septuagint in English" and "Your Bible" named neither.
            let titles = LampSeptuagintSection.EnglishChoice.titles(
                septuagintInEnglish: septuagint.septuagintInEnglishName,
                readersBible: analysis.map { $0.translationAbbreviation ?? $0.translationName }
            )
            VStack(alignment: .leading, spacing: 8) {
                Text(LampSeptuagintSection.EnglishChoice.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(LampTheme.caption)
                Picker(LampSeptuagintSection.EnglishChoice.title, selection: $readsSeptuagintInEnglish) {
                    Text(titles.direct).tag(true)
                    Text(titles.indirect).tag(false)
                }
                .pickerStyle(.segmented)
            }
            .padding(.vertical, 4)
            // What each gives and costs, by the choice it's about.
            DisclosureGroup(isExpanded: $isShowingEnglishNote) {
                // Both texts by name, neither as "your" Bible: with both
                // installed, both are the reader's.
                Text(LampSeptuagintSection.EnglishChoice.note(
                    readsSeptuagintInEnglish: readsSeptuagintInEnglish,
                    septuagintInEnglish: septuagint.septuagintInEnglishName,
                    readersBible: analysis.map { $0.translationAbbreviation ?? $0.translationName },
                    greek: headword.lemma
                ))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } label: {
                Text("About \(readsSeptuagintInEnglish ? titles.direct : titles.indirect)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// How far the lists below are narrowed, collapsed: they hold the verses
    /// where the Septuagint uses this Greek word, not all the Hebrew word's.
    /// Only once crossed; said of an unnarrowed list it would be untrue.
    @ViewBuilder
    private var septuagintNarrowing: some View {
        if let crossing = septuagintCrossing {
            let narrowed = LampSeptuagintSection.renderedHeading(
                greek: headword.lemma, shown: crossing.shown, of: crossing.total
            )
            if !narrowed.isEmpty {
                DisclosureGroup(isExpanded: $isShowingSeptuagintNarrowing) {
                    Text(narrowed)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } label: {
                    Text(LampSeptuagintSection.narrowingTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Every verse a Hebrew word stands in, within the Septuagint book
    /// chosen: what a narrowed list was narrowed from.
    private func hebrewVerseTotal(of word: SeptuagintLoader.Word) -> Int? {
        guard let all = word.references else { return nil }
        guard let book = septuagintBook else { return all.count }
        return all.filter { $0 / 1_000_000 == book }.count
    }

    /// A Hebrew word's verses as listed: those the Septuagint renders with
    /// this Greek word once crossed, inside the book chosen.
    private func hebrewVerses(of word: SeptuagintLoader.Word) -> [Int]? {
        // The rest the Septuagint renders with another word, which is off
        // this section's subject, and a Septuagint in English marks no
        // English in them. The Hebrew word's own analysis has them all.
        let all = septuagint.renderedVerses[word.id] ?? word.references
        guard let book = septuagintBook else { return all }
        return all?.filter { $0 / 1_000_000 == book }
    }

    /// How many of the Hebrew words' verses the Septuagint renders with this
    /// Greek word, of how many, both inside the book chosen so the sentence
    /// never counts verses the lists aren't showing. Nil until crossed.
    private var septuagintCrossing: (shown: Int, total: Int)? {
        guard septuagint.own != nil, septuagint.hasCrossed else { return nil }
        func inBook(_ references: [Int]?) -> Int {
            guard let references else { return 0 }
            guard let book = septuagintBook else { return references.count }
            return references.filter { $0 / 1_000_000 == book }.count
        }
        let total = septuagint.words.reduce(0) { $0 + inBook($1.references) }
        let shown = septuagint.words.reduce(0) { $0 + inBook(septuagint.renderedVerses[$1.id]) }
        return total > 0 ? (shown, total) : nil
    }

    // MARK: Verses

    /// The verses holding an occurrence the filter leaves, in order.
    private func filteredReferences(_ analysis: LampStrongsAnalysis) -> [Int] {
        guard let filter else { return analysis.references }
        let matching = Set(analysis.occurrences(matching: filter).map(\.reference))
        return analysis.references.filter(matching.contains)
    }

    @ViewBuilder
    private func verses(_ analysis: LampStrongsAnalysis) -> some View {
        let references = filteredReferences(analysis)
        let bookNames = Dictionary(analysis.books.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        Section {
            ForEach(references.prefix(shownVerseCount), id: \.self) { reference in
                verseRow(reference, bookNames: bookNames, analysis: analysis)
            }
            if references.count > shownVerseCount {
                Button("Show All \(references.count) Verses") {
                    shownVerseCount = references.count
                }
            }
        } header: {
            // A heading as every other section's is: in the system's small
            // grey header it read as a caption under the section above.
            HStack(alignment: .firstTextBaseline) {
                sectionHeader(versesTitle(references.count))
                Spacer()
                if filter != nil {
                    Button("Show All") {
                        filter = nil
                        shownVerseCount = Self.firstVerses
                    }
                    .font(.footnote)
                    .textCase(nil)
                }
            }
        }
    }

    /// "12 Verses · translated “love”": what a tap above did, said where its
    /// effect is.
    private func versesTitle(_ count: Int) -> String {
        let title = count == 1 ? "1 Verse" : "\(count) Verses"
        return filter.map { "\(title) · \($0.narrowing)" } ?? title
    }

    /// As a search hit is shown: the reference over the verse cut around
    /// the key's first word, every one of its words marked as a find. A tap
    /// opens the verse over the analysis, with its context and a button to
    /// open it in the reader.
    private func verseRow(
        _ reference: Int,
        bookNames: [Int: String],
        analysis: LampStrongsAnalysis
    ) -> some View {
        Button {
            previewReference = VersePreviewReference(id: reference)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.referenceTitle(reference, bookNames: bookNames))
                    .font(.headline)
                    .foregroundStyle(.primary)
                // Scripture as a search result shows it: the reader's serif
                // in its own colour. Small grey sans made these the faintest
                // verses in the app.
                SearchResultRow.snippetText(fromMarked: marked(reference, in: analysis), limit: 120)
                    .font(.system(size: 16, design: .serif))
                    .foregroundStyle(LampTheme.readerText)
                    .lineSpacing(2)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    static func referenceTitle(_ reference: Int, bookNames: [Int: String]) -> String {
        let book = reference / 1_000_000
        return "\(bookNames[book] ?? BookOsisCache.shared.displayName(for: book)) \((reference % 1_000_000) / 1_000):\(reference % 1_000)"
    }

    /// The verse with each of the key's words wrapped in `<mark>`, as a
    /// search marks its hits. Offsets count code points, as every bundled
    /// text's tags do, whatever core's `Occurrence` says: a pointed Hebrew
    /// word is twelve of them and about six Characters, so slicing by
    /// Character marked the wrong word in TAHOT and in TAGNT's decomposed
    /// verses.
    private func marked(_ reference: Int, in analysis: LampStrongsAnalysis) -> String {
        StrongsSeptuagint.marked(
            analysis.verseTexts[reference] ?? "",
            at: (occurrencesByVerse[reference] ?? []).map {
                LampSeptuagintSection.Span(start: $0.startOffset, end: $0.endOffset)
            }
        )
    }
}

/// A key's whole entry from one dictionary at a time, as the Mac's analysis
/// has it: the dictionaries with an entry for the key, in the order the
/// reader set for its language and without those hidden, the first of them
/// to begin with, and a menu to read another. The one chosen is kept across
/// words, so someone reading one lexicon keeps reading it.
struct StrongsDefinitionPage: View {
    let key: String
    let translationId: String
    var onNavigateToVerse: ((Int) -> Void)? = nil

    @AppStorage("strongs.analysis.definitionLexicon") private var chosenLexicon = ""
    @State private var loaded: (key: LampExactID, entries: [LexiconEntry])?
    private var entries: [LexiconEntry]? {
        guard let loaded, loaded.key == LampExactID(key) else { return nil }
        return loaded.entries
    }

    /// The dictionaries with an entry, each once, in the reader's order.
    private var lexicons: [(key: LampExactID, name: String)] {
        Self.dictionaryChoices(for: entries ?? [])
    }

    nonisolated static func dictionaryChoices(for entries: [LexiconEntry]) -> [(key: LampExactID, name: String)] {
        var seen = Set<LampExactID>()
        return entries.compactMap { entry in
            let id = LampExactID(entry.lexiconKey)
            return seen.insert(id).inserted ? (id, entry.lexiconTitle) : nil
        }
    }

    private var shownLexicon: String? {
        LampStrongsDefinitionChoice.shown(
            among: lexicons.map(\.key.string),
            chosen: lexicons.first { $0.key == LampExactID(chosenLexicon) }?.key.string,
            preferred: nil
        )
    }

    var body: some View {
        ZStack {
            if let entries {
                if let shownLexicon {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(entries.filter { LampExactID.same($0.lexiconKey, shownLexicon) }) { entry in
                                LexiconEntryView(
                                    entry: entry,
                                    senses: entry.parsedSenses,
                                    translationId: translationId,
                                    onNavigateToVerse: onNavigateToVerse,
                                    // The tool panel's size, as every dictionary
                                    // entry is shown in.
                                    baseFontSize: LampToolText.current.size
                                )
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                    }
                } else {
                    ContentUnavailableView(
                        "Not in Any Dictionary",
                        systemImage: "character.book.closed",
                        description: Text("No dictionary on this \(UIDevice.current.kindName) has an entry for \(key).")
                    )
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Definition")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if lexicons.count > 1, let shownLexicon {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("Dictionary", selection: Binding(
                            get: { LampExactID(shownLexicon) },
                            set: { chosenLexicon = $0.string }
                        )) {
                            ForEach(lexicons, id: \.key) { lexicon in
                                Text(lexicon.name).tag(lexicon.key)
                            }
                        }
                    } label: {
                        Label("Dictionary", systemImage: "character.book.closed")
                    }
                }
            }
        }
        .task(id: LampExactID(key)) {
            let entries = await Self.loadEntries(for: key)
            guard !Task.isCancelled else { return }
            loaded = (LampExactID(key), entries)
        }
    }

    /// Every entry for the key, in the order the reader set for its
    /// language, without the dictionaries the reader hid.
    @concurrent nonisolated static func loadEntries(
        for key: String, database: ModuleDatabase = .shared, settings supplied: UserSettings? = nil
    ) async -> [LexiconEntry] {
        let settings = supplied ?? UserDatabase.shared.getSettings()
        let isHebrew = key.hasPrefix("H")
        let hidden = parseHiddenLexiconKeys(isHebrew ? settings.hiddenHebrewLexicons : settings.hiddenGreekLexicons)
        return LexiconLookup.sortedEntries(
            for: key,
            orderString: isHebrew ? settings.hebrewLexiconOrder : settings.greekLexiconOrder, database: database
        )
        .filter { !hidden.contains(LampExactID($0.lexiconKey)) }
    }
}

/// A ring of the whole, largest slice first from twelve o'clock, with the
/// total in its hole: the one number a share otherwise leaves you to add up.
/// A slice tapped is read out in the hole, its name, count and share, and
/// the rest fade: shades of one hue are hard to match to their rows by eye.
/// Tapping it again, or the hole, goes back to the total.
/// A grouping's shares as one band under the card's figures, with a key
/// under it: a segment for each slice, largest first, in the ring's own
/// shades and under its "six largest and Other" rule, so the card and the
/// section below never disagree about what the slices are. The key names
/// every slice with its share, a form with its Latin letters too, the
/// largest in the accent as the canon strip names its standout book. A tap
/// on a segment or its name narrows the verse list, as the ring's rows do.
private struct StrongsCardShareBar: View {
    let slices: [LampStrongsShare.Slice]
    /// By division ID.
    let filters: [String: LampStrongsFilter?]
    /// A form's Latin letters, by division ID.
    var asides: [String: String] = [:]
    var isOriginalLanguage = false
    let color: (Int) -> Color
    let choose: (LampStrongsFilter?) -> Void

    private static let height: CGFloat = 26
    private static let gap: CGFloat = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let room = proxy.size.width - Self.gap * CGFloat(max(slices.count - 1, 0))
                HStack(spacing: Self.gap) {
                    ForEach(Array(slices.enumerated()), id: \.element.id) { index, slice in
                        narrowing(slice) {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(color(index))
                                .frame(width: max(2, room * slice.fraction), height: Self.height)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }
            .frame(height: Self.height)
            // The key says what the band does, one name at a time.
            .accessibilityHidden(true)

            // Each name whole on its line, never broken across two.
            FlowLayout(spacing: 14, lineSpacing: 6) {
                ForEach(Array(slices.enumerated()), id: \.element.id) { index, slice in
                    key(slice, index: index)
                }
            }
        }
    }

    private func key(_ slice: LampStrongsShare.Slice, index: Int) -> some View {
        let aside = slice.isOther ? nil : asides[slice.id]
        let percent = LampStrongsSpread.percent(slice.fraction)
        return narrowing(slice) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(color(index))
                    .frame(width: 9, height: 9)
                // A form in the serif its list sets it in; "Other" is
                // English, whatever the slices name.
                Text(slice.name)
                    .font(isOriginalLanguage && !slice.isOther
                        ? .system(.subheadline, design: .serif).weight(index == 0 ? .bold : .regular)
                        : .footnote.weight(index == 0 ? .bold : .medium))
                    .foregroundStyle(index == 0 ? Color.accentColor : Color.primary)
                if let aside {
                    Text(aside)
                        .font(.system(.footnote, design: .serif).italic())
                        .foregroundStyle(LampTheme.caption)
                }
                Text(percent)
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(LampTheme.caption)
            }
            .fixedSize()
        }
        .accessibilityLabel([slice.name, aside, "\(slice.value)", percent].compactMap { $0 }.joined(separator: ", "))
    }

    /// "Other" names nothing to filter by, and nor does a grouping the verse
    /// list can't be narrowed to, as the sections.
    private func filter(for slice: LampStrongsShare.Slice) -> LampStrongsFilter? {
        slice.isOther ? nil : filters[slice.id] ?? nil
    }

    /// A button where the slice narrows the verses, else the label alone:
    /// not a disabled button, which draws the slice dimmed as if switched
    /// off rather than in its own shade.
    @ViewBuilder
    private func narrowing<Label: View>(
        _ slice: LampStrongsShare.Slice,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if let filter = filter(for: slice) {
            Button { choose(filter) } label: { label() }
                .buttonStyle(.plain)
        } else {
            label()
        }
    }
}

/// Which figures the card prints, and what it draws under them.
///
/// Only what this word can answer is offered: a slot set to Forms on a word
/// with none would draw nothing, and a chooser that offers it reads as a card
/// that is broken rather than a word with no forms. A figure already in
/// another slot trades places with it instead of appearing twice.
private struct StrongsCardSlotsSheet: View {
    let available: [LampStrongsCardFigure]
    let charts: [LampStrongsGrouping]
    /// What the card draws for the stored chart where that one has nothing
    /// to draw and another says the same: the forms, for Translated As in
    /// TAGNT or TAHOT.
    let standIn: LampStrongsGrouping?
    @Binding var figures: String
    @Binding var chart: String
    @Environment(\.dismiss) private var dismiss

    private static let slotNames = ["First", "Second", "Third"]

    var body: some View {
        let chosen = LampStrongsCardChoice(storedFigures: figures, storedChart: chart)
        NavigationStack {
            Form {
                Section {
                    ForEach(0 ..< LampStrongsCardChoice.slots, id: \.self) { slot in
                        Picker(
                            Self.slotNames[min(slot, Self.slotNames.count - 1)],
                            selection: Binding(
                                get: { figure(at: slot, in: chosen) },
                                set: { put($0, at: slot, in: chosen) }
                            )
                        ) {
                            ForEach(offered(at: slot, in: chosen)) { figure in
                                Text(title(of: figure)).tag(figure)
                            }
                        }
                    }
                } header: {
                    Text("Figures")
                } footer: {
                    // What each counts, its denominator where it has one: a
                    // number this size is read at a glance and guessed at.
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(chosen.figures) { figure in
                            Text("\(Text(figure.title).bold()): \(figure.note)")
                        }
                    }
                }
                Section {
                    Picker("Chart", selection: $chart) {
                        ForEach(offeredCharts, id: \.tag) { Text($0.title).tag($0.tag) }
                    }
                } footer: {
                    if available.count < LampStrongsCardFigure.allCases.count {
                        Text("Figures this word has no answer for aren’t offered.")
                    }
                }
            }
            .navigationTitle("Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// The charts this word can draw, the stored one where it cannot — so
    /// the picker shows what is actually set rather than going blank, and
    /// what is drawn for it here — and no chart at all.
    private var offeredCharts: [(tag: String, title: String)] {
        var offered = charts.map { (tag: $0.rawValue, title: $0.title) }
        if chart != LampStrongsCardChoice.noChart,
           !charts.contains(where: { $0.rawValue == chart }) {
            offered.append((
                tag: chart,
                title: (LampStrongsGrouping(rawValue: chart)?.title ?? chart)
                    + (standIn.map { " (\($0.title) here)" } ?? " (none)")
            ))
        }
        offered.append((tag: LampStrongsCardChoice.noChart, title: "None"))
        return offered
    }

    private func title(of figure: LampStrongsCardFigure) -> String {
        available.contains(figure) ? figure.title : "\(figure.title) (none)"
    }

    private func figure(at slot: Int, in chosen: LampStrongsCardChoice) -> LampStrongsCardFigure {
        if chosen.figures.indices.contains(slot) { return chosen.figures[slot] }
        return offered(at: slot, in: chosen).first ?? .occurrences
    }

    private func offered(at slot: Int, in chosen: LampStrongsCardChoice) -> [LampStrongsCardFigure] {
        guard chosen.figures.indices.contains(slot) else { return available }
        let held = chosen.figures[slot]
        return available.contains(held) ? available : available + [held]
    }

    private func put(_ figure: LampStrongsCardFigure, at slot: Int, in chosen: LampStrongsCardChoice) {
        var slots = chosen.figures
        // Only reachable from a short stored list, and filled rather than
        // refused so the sheet can always write a full row.
        while slots.count <= slot {
            slots.append(LampStrongsCardFigure.allCases.first { !slots.contains($0) } ?? .occurrences)
        }
        if let held = slots.firstIndex(of: figure), held != slot {
            // Two slots counting one thing is a card printing a number twice.
            slots.swapAt(held, slot)
        } else {
            slots[slot] = figure
        }
        figures = LampStrongsCardChoice(figures: slots, chart: chosen.chart).storedFigures
    }
}

private struct StrongsShareRing: View {
    let slices: [LampStrongsShare.Slice]
    let total: Int
    /// What the slices are part of, where it is more than they add up to.
    var whole: Int? = nil
    let color: (Int) -> Color

    @State private var selected: Int?

    /// Smaller than it was: the legend beside it carries every figure,
    /// and the ring took half a screen to say the largest share.
    private static let size: CGFloat = 124
    /// A band wide enough for a slice's percentage across it at three and
    /// nine o'clock, where the label lies along the radius: at 0.6 "45%" ran
    /// from the hole to the ring's edge.
    private static let holeRatio: CGFloat = 0.55
    /// The smallest slice whose percentage is printed on it, as on the Mac;
    /// one too narrow for its label at this size is left to the list too.
    private static let labelledFraction = 0.05

    var body: some View {
        ZStack {
            Canvas { context, size in
                let centre = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2
                let hole = radius * Self.holeRatio
                var start = Angle.degrees(-90)
                for (index, slice) in slices.enumerated() {
                    let sweep = Angle.degrees(360 * slice.fraction)
                    var path = Path()
                    path.addArc(center: centre, radius: radius, startAngle: start, endAngle: start + sweep, clockwise: false)
                    path.addArc(center: centre, radius: hole, startAngle: start + sweep, endAngle: start, clockwise: true)
                    path.closeSubpath()
                    let isFaded = selected != nil && selected != index
                    context.fill(path, with: .color(color(index).opacity(isFaded ? 0.25 : 1)))
                    // A hairline in the row's own colour, so neighbouring
                    // slices of one hue stay apart; a whole ring has none to
                    // part, and would show a seam at the top.
                    if slices.count > 1 {
                        context.stroke(path, with: .color(Color(uiColor: .secondarySystemGroupedBackground)), lineWidth: 1.5)
                    }
                    start += sweep
                }
                // Each slice's percentage on it. One hue in steps of strength
                // couldn't be told apart at 31, 27 and 25%, and the list was
                // doing all the matching. Black on every step, light or dark:
                // 4.6:1 or better on all of them, where white falls to 1.3:1
                // on the palest. Only where the label fits its arc.
                let middle = (radius + hole) / 2
                var from = -Double.pi / 2
                for (index, slice) in slices.enumerated() {
                    let extent = 2 * Double.pi * slice.fraction
                    defer { from += extent }
                    guard slice.fraction >= Self.labelledFraction else { continue }
                    let label = context.resolve(
                        Text(LampStrongsSpread.percent(slice.fraction))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundColor(.black)
                    )
                    let width = label.measure(in: CGSize(width: 100, height: 20)).width
                    guard slices.count == 1 || width + 4 <= CGFloat(extent) * middle else { continue }
                    let angle = from + extent / 2
                    var faded = context
                    if selected != nil && selected != index { faded.opacity = 0.35 }
                    faded.draw(label, at: CGPoint(
                        x: centre.x + middle * CGFloat(cos(angle)),
                        y: centre.y + middle * CGFloat(sin(angle))
                    ))
                }
            }
            .contentShape(Circle())
            .onTapGesture(coordinateSpace: .local) { location in
                let tapped = LampStrongsShareHit.index(
                    at: location,
                    in: CGSize(width: Self.size, height: Self.size),
                    fractions: slices.map(\.fraction),
                    thickness: Double(1 - Self.holeRatio)
                )
                withAnimation(.easeOut(duration: 0.15)) {
                    selected = tapped == selected ? nil : tapped
                }
            }
            readout
                .frame(width: Self.size * Self.holeRatio - 8)
                .allowsHitTesting(false)
        }
        .frame(width: Self.size, height: Self.size)
        .onChange(of: slices.map(\.id)) { selected = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(slices.map { "\($0.name), \($0.value)" }.joined(separator: "; "))
    }

    @ViewBuilder
    private var readout: some View {
        if let selected, slices.indices.contains(selected) {
            let slice = slices[selected]
            VStack(spacing: 0) {
                Text(slice.name)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.center)
                Text("\(slice.value)")
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text(LampStrongsSpread.percent(slice.fraction))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(spacing: 0) {
                Text("\(total)")
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text(whole.map { "of \($0)" } ?? "in all")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Finds the collection view a List is drawn in, from a row inside it.
private struct AnalysisListFinder: UIViewRepresentable {
    var onFound: (UICollectionView?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            var current = uiView.superview
            while let view = current, !(view is UICollectionView) { current = view.superview }
            onFound(current as? UICollectionView)
        }
    }
}

/// A bar of a whole: a faint track the full width, filled to the share.
/// Even a count of one reads as a bar on its track rather than a dot.
private struct StrongsBarTrack: View {
    let fraction: CGFloat
    let color: Color
    let height: CGFloat

    /// "As expected": a mid grey, clear of its track and quieter than the text.
    static let neutral = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x8E / 255, green: 0x8E / 255, blue: 0x95 / 255, alpha: 1)
            : UIColor(red: 0x76 / 255, green: 0x76 / 255, blue: 0x7C / 255, alpha: 1)
    })

    /// The empty track: plain enough to read as "none", firm enough to see.
    static let track = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            // A step lighter on dark than it was: at 3A the empty track
            // was barely off the card, and short bars floated.
            ? UIColor(red: 0x48 / 255, green: 0x48 / 255, blue: 0x4C / 255, alpha: 1)
            : UIColor(red: 0xE8 / 255, green: 0xE8 / 255, blue: 0xED / 255, alpha: 1)
    })

    var body: some View {
        Capsule()
            .fill(Self.track)
            .frame(height: height)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    if fraction > 0 {
                        // At least a round pip, so one occurrence is still
                        // plainly more than none. No longer than that: a
                        // floor of two heights drew 1 and 3 the same length.
                        Capsule()
                            .fill(color)
                            .frame(width: max(height, proxy.size.width * min(fraction, 1)))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}

/// The key's whole spread through the canon at a glance: a column for each
/// book in canonical order, coloured as the book list colours it, over the
/// canon's divisions, with the tallest column's count as the scale and the
/// book that stands out most named over its column.
private struct StrongsCanonStrip: View {
    let books: [LampStrongsAnalysis.Division]
    let color: (LampStrongsAnalysis.Expectation) -> Color

    private static let chartHeight: CGFloat = 84
    private static let labelBand: CGFloat = 18

    @State private var standoutSize = CGSize.zero

    private var spacing: CGFloat { books.count > 40 ? 1.5 : 3 }

    /// Runs of neighbouring books in one canon division, in order.
    private var runs: [(name: String, count: Int)] {
        var runs: [(name: String, count: Int)] = []
        for book in books {
            let name = LampStrongsAnalysis.canonSections.first { $0.books.contains(book.id) }?.name ?? ""
            if let last = runs.last, last.name == name {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((name, 1))
            }
        }
        return runs
    }

    /// The book read most above expectation, named on the chart.
    private var standout: (index: Int, book: LampStrongsAnalysis.Division)? {
        books.enumerated()
            .filter { $0.element.expectation == .more }
            .max { $0.element.keyness < $1.element.keyness }
            .map { ($0.offset, $0.element) }
    }

    private func columnWidth(in width: CGFloat) -> CGFloat {
        (width - spacing * CGFloat(books.count - 1)) / CGFloat(books.count)
    }

    private func columnHeight(_ book: LampStrongsAnalysis.Division, most: Int) -> CGFloat {
        book.occurrenceCount == 0 ? 2 : max(6, Self.chartHeight * CGFloat(book.occurrenceCount) / CGFloat(most))
    }

    var body: some View {
        let most = max(books.map(\.occurrenceCount).max() ?? 1, 1)
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                let column = columnWidth(in: proxy.size.width)
                let label = standout.map {
                    LampStrongsCanonStripLabel.place(
                        labelWidth: standoutSize.width,
                        over: $0.index,
                        heights: books.map { Double(columnHeight($0, most: most)) },
                        column: column,
                        spacing: spacing,
                        in: proxy.size.width
                    )
                }
                ZStack(alignment: .topLeading) {
                    // The scale: a dotted line at the tallest column, with its
                    // count at the end away from the standout book's name, which
                    // shares its height when that book's column is the tallest.
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: Self.labelBand))
                        path.addLine(to: CGPoint(x: proxy.size.width, y: Self.labelBand))
                    }
                    .stroke(LampTheme.rule, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    Text("\(most) times")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(LampTheme.caption)
                        .frame(
                            maxWidth: .infinity,
                            alignment: (label?.x ?? .infinity) < proxy.size.width / 2 ? .trailing : .leading
                        )
                    // The baseline the columns stand on.
                    Rectangle()
                        .fill(LampTheme.caption.opacity(0.5))
                        .frame(height: 1)
                        .offset(y: Self.labelBand + Self.chartHeight)

                    HStack(alignment: .bottom, spacing: spacing) {
                        ForEach(books) { book in
                            let isEmpty = book.occurrenceCount == 0
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(isEmpty ? LampTheme.rule : color(book.expectation))
                                .frame(height: columnHeight(book, most: most))
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: Self.chartHeight + Self.labelBand, alignment: .bottom)

                    // A mark under each book read more or less than expected,
                    // so a short column's colour is never lost: one or two
                    // occurrences make a column too low to see its hue.
                    HStack(spacing: spacing) {
                        ForEach(books) { book in
                            Group {
                                if book.expectation == .asExpected {
                                    Color.clear
                                } else {
                                    Image(systemName: book.expectation == .more ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                                        .font(.system(size: min(7, max(5, column - 1)), weight: .bold))
                                        .foregroundStyle(color(book.expectation))
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: 9)
                    .offset(y: Self.labelBand + Self.chartHeight + 4)

                    if let standout, let label {
                        let half = standoutSize.height / 2
                        Text(standout.book.name)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(color(.more))
                            .fixedSize()
                            .onGeometryChange(for: CGSize.self) { $0.size } action: { standoutSize = $0 }
                            // Not drawn at a guess before it's measured.
                            .opacity(standoutSize == .zero ? 0 : 1)
                            .position(
                                x: label.x,
                                y: max(Self.labelBand + Self.chartHeight - label.clearing - 2 - half, half)
                            )
                    }
                }
            }
            .frame(height: Self.chartHeight + Self.labelBand + 13)

            // The canon's divisions under their columns.
            GeometryReader { proxy in
                let column = columnWidth(in: proxy.size.width)
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
                        VStack(spacing: 4) {
                            Capsule()
                                .fill(LampTheme.rule)
                                .frame(height: 2)
                            Text(run.count >= 3 ? run.name : "")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(LampTheme.caption)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .frame(width: column * CGFloat(run.count) + spacing * CGFloat(run.count - 1))
                    }
                }
            }
            .frame(height: 22)

            StrongsExpectationLegend()
                .padding(.top, 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Occurrences by book, \(books.first?.name ?? "") to \(books.last?.name ?? ""); the most in one book, \(most)")
    }
}

/// A companion's strength of association, as a share of the strongest
/// listed: a short bar in the accent, named, as on the Mac.
private struct StrongsCompanionStrength: View {
    let fraction: Double

    var body: some View {
        HStack(spacing: 6) {
            // Wide and thick enough to compare down the list: at 48 by 4
            // points the panel found it a hairline nobody could read.
            Capsule()
                .fill(StrongsBarTrack.track)
                .frame(width: 64, height: 6)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(6, 64 * fraction), height: 6)
                }
            Text("strength")
                .font(.caption)
                .foregroundStyle(LampTheme.caption)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Strength of association")
        .accessibilityValue("\(Int((fraction * 100).rounded()))% of the strongest")
    }
}

/// What the colours of the bars mean, beside the bars themselves.
private struct StrongsExpectationLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            // The Mac's words and order, with its arrows.
            item("More ↑", StrongsAnalysisView.expectationColor(.more))
            item("As expected", StrongsAnalysisView.expectationColor(.asExpected))
            item("Fewer ↓", StrongsAnalysisView.expectationColor(.fewer))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func item(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title).lineLimit(1)
        }
    }
}


// MARK: - Septuagint

/// Where the phone finds what core's `LampSeptuagintSection` works on: the
/// Hebrew a Greek word renders in the Septuagint, the Hebrew text that says
/// where that Hebrew stands, and the Septuagint to read beside it.
///
/// No module is named: the note comes from whichever bundled Greek lexicon
/// carries it (TBESG's reading of Abbott-Smith), the Hebrew text is the
/// translation in Hebrew with Strong's tags, and the Septuagint is the Greek
/// one that numbers its verses the Septuagint's way, as on the Mac.
enum StrongsSeptuagint {
    /// The verses listed under one Hebrew word at a time, open, as the
    /// word's own verse list starts at ten. דָּבָר stands in over a thousand;
    /// "Show 10 More" reads on a page at a time, since each verse costs a
    /// chapter read in two texts.
    static let shownVerses = 10

    /// The Hebrew a Greek key's entries name, in the order the lexicons
    /// print it, without the same word twice.
    static func words(forGreekKey key: String) -> [LampSeptuagintHebrew] {
        guard BundledModuleDatabase.Lexicon.language(ofStrongs: key) == "greek" else { return [] }
        let database = BundledModuleDatabase.shared
        let normalized = LampStrongsKey.normalized(key)
        let keys = normalized == key ? [key] : [key, normalized]
        let entrySenses = database.lexicons()
            .filter { $0.language == "greek" && $0.isKeyedByStrongs }
            .flatMap { lexicon in
                LampDictionarySense.senses(fromJSON: keys.lazy
                    .compactMap { try? database.getDictionaryEntry(moduleId: lexicon.moduleId, key: $0) }
                    .first?.sensesJson)
            }
        return LampSeptuagintSection.words(in: entrySenses)
    }

    private static func isHebrew(_ translation: TranslationModule) -> Bool {
        LampTranslationLanguages.strongsSide(of: translation.language) == .hebrew
    }

    private static func isGreek(_ translation: TranslationModule) -> Bool {
        LampTranslationLanguages.strongsSide(of: translation.language) == .greek
    }

    /// A text in Greek or Hebrew, which a translation *of* the Greek Old
    /// Testament is not.
    static func isOriginalLanguage(_ translation: TranslationModule) -> Bool {
        isHebrew(translation) || isGreek(translation)
    }

    /// The Hebrew Old Testament, by its language, with tags to count by.
    static func hebrewText(in translations: [TranslationModule]) -> TranslationModule? {
        translations.first { isHebrew($0) && $0.features?.strongs == true }
    }

    /// The Septuagint: a Greek text that numbers its verses the Septuagint's
    /// way, as its own versification says, where a name can't be trusted to.
    static func septuagintText(in translations: [TranslationModule]) -> TranslationModule? {
        translations.first {
            isGreek($0) && LampVersification.Scheme(moduleValue: $0.versification) == .septuagint
        }
    }

    /// The Greek New Testament: a Greek text with Strong's tags that is not
    /// the Septuagint, for the Testaments side by side.
    static func newTestamentText(in translations: [TranslationModule]) -> TranslationModule? {
        translations.first {
            isGreek($0) && $0.features?.strongs == true
                && LampVersification.Scheme(moduleValue: $0.versification) != .septuagint
        }
    }

    /// One text's chapter as core's walks read it: each verse's text by its
    /// number.
    static func chapter(of translationId: String) -> (Int, Int) throws -> [Int: String] {
        { book, chapter in
            Dictionary(
                try TranslationDatabase.shared.getChapter(translationId: translationId, book: book, chapter: chapter)
                    .verses.map { ($0.verse, $0.text) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    /// The Greek with each of the word's places in `<mark>`. Sliced by code
    /// point, the unit a tag's offsets count; a span that doesn't fit the
    /// text read here leaves the verse unmarked rather than cut wrongly.
    static func marked(_ greek: String, at spans: [LampSeptuagintSection.Span]) -> String {
        let offsets = LampVerseOffsets(greek)
        let merged = offsets.wholeCharacterSpans(spans.compactMap {
            $0.start < $0.end ? $0.start..<$0.end : nil
        })
        var marked = ""
        var cursor = 0
        for span in merged {
            marked += offsets.substring(fromScalar: cursor, to: span.lowerBound) ?? ""
            marked += "<mark>" + (offsets.substring(fromScalar: span.lowerBound, to: span.upperBound) ?? "") + "</mark>"
            cursor = span.upperBound
        }
        return marked + (offsets.substring(fromScalar: cursor, to: offsets.scalarCount) ?? "")
    }

    /// A piece of an English row: plain, the word marked, or a word-order
    /// numeral an interlinear prints against its English.
    enum EnglishPiece: Equatable {
        case plain(String)
        case match(String)
        case marker(String)
    }

    /// A row's English in pieces, each place the word is tagged marked.
    /// Read as an interlinear, the Apostolic Bible Polyglot's "[2said 3to
    /// her 1Amnon]", the numerals glued to a word are pieces of their own,
    /// to be set raised and small as its readers expect them. Split on the
    /// whole line, so a numeral just before a marked word, which is that
    /// word's own and the usual case, is still found.
    ///
    /// `marks` count code points, as the tags do; the line is split in
    /// Characters, so each is converted where it lands.
    static func englishPieces(
        _ text: String,
        marks: [LampSeptuagintSection.Span],
        isInterlinear: Bool
    ) -> [EnglishPiece] {
        let offsets = LampVerseOffsets(text)
        let spans = offsets.wholeCharacterSpans(marks.compactMap {
            $0.start < $0.end ? $0.start..<$0.end : nil
        })
        let ranges = spans.compactMap { span -> Range<Int>? in
            guard let lower = offsets.characterOffset(ofScalar: span.lowerBound),
                  let upper = offsets.characterOffset(ofScalar: span.upperBound) else { return nil }
            return lower..<upper
        }
        let runs = isInterlinear
            ? LampSeptuagintSection.interlinearRuns(in: text)
            : [(text: text, isMarker: false)]
        var pieces: [EnglishPiece] = []
        var offset = 0
        for run in runs {
            let characters = Array(run.text)
            let start = offset
            offset += characters.count
            if run.isMarker {
                pieces.append(.marker(run.text))
                continue
            }
            var cursor = 0
            for range in ranges where range.upperBound > start && range.lowerBound < offset {
                let lower = max(range.lowerBound - start, cursor)
                let upper = min(range.upperBound - start, characters.count)
                if lower > cursor { pieces.append(.plain(String(characters[cursor..<lower]))) }
                if upper > lower { pieces.append(.match(String(characters[lower..<upper]))) }
                cursor = max(cursor, upper)
            }
            if cursor < characters.count { pieces.append(.plain(String(characters[cursor...]))) }
        }
        return pieces
    }

    /// The Septuagint's Greek for each of `references`, numbered as the Hebrew
    /// text numbers them, where the Septuagint has the verse. Throws if
    /// cancelled part way, since a verse not read would look like one the
    /// text lacks.
    static func greek(
        for references: [Int],
        hebrew: TranslationModule,
        septuagint: TranslationModule
    ) async throws -> [Int: String] {
        let database = TranslationDatabase.shared
        return try await LampSeptuagintSection.greek(
            for: references,
            hebrewNumbering: database.versification(of: hebrew),
            septuagintNumbering: database.versification(of: septuagint),
            readChapter: chapter(of: septuagint.id)
        )
    }
}

/// The Septuagint section's data. The judgement is core's
/// (`LampSeptuagintSection`); what is here is reading, paging and holding.
///
/// In four loads, each paid for only when something asks: the words and the
/// Septuagint's own analysis of the key with the page, since the section's
/// heading says what they come to; each word's verses in the Hebrew text,
/// crossed with the Septuagint's, when the section is opened; whether a
/// translation of the Greek Old Testament is installed, then too; and a page
/// of a word's verses, in English with the Greek under them, when the word is.
@MainActor @Observable
final class SeptuagintLoader {
    typealias Span = LampSeptuagintSection.Span

    struct Word: Identifiable {
        let hebrew: LampSeptuagintHebrew
        /// How to say it, for a reader who doesn't read Hebrew.
        let transliteration: String?
        /// What it means, from the lexicons, where the translation being read
        /// gives no rendering of its own.
        let gloss: String?
        /// The Old Testament verses the word stands in: nil until counted,
        /// and empty for a word with no number to count by.
        var references: [Int]?

        var id: String { "\(hebrew.text)|\(hebrew.strongs ?? "")" }
    }

    struct Verse: Identifiable, Equatable, Sendable {
        /// The Greek beside the verse. Three states, as on the Mac: the rows
        /// go up before the chapters are read, and "not read yet" must never
        /// say the text hasn't got the verse.
        enum Greek: Equatable, Sendable {
            case pending
            case absent
            case text(String)
        }

        /// The verse in English, on the same rule: "not read yet" and "the
        /// translation doesn't tag the word here" are different things.
        enum English: Equatable, Sendable {
            case pending
            /// The English translation has no counterpart for the verse.
            case none
            /// Its English number, and the verse with the word marked where
            /// the translation tags it there, or no text where it doesn't
            /// rather than a guess at a likely word.
            case read(LampSeptuagintSection.English)
        }

        /// In the Hebrew text's numbering.
        let reference: Int
        /// The verse to open, in the numbering of the translation being read.
        /// Not the English line's own number: that belongs to whichever text
        /// the line came from, and a Septuagint in English numbers some
        /// verses its own way.
        var opensAt: Int?
        /// Whether the row is a psalm's title, which it says it is whatever
        /// verse it opens: its verse 0 in English, a numbered superscription
        /// in the Hebrew's own scheme. Nil until its numbering is read.
        var isTitle: Bool?
        var english: English = .pending
        var greek: Greek = .pending
        /// The Hebrew text `reference` is numbered by, once read.
        var hebrewTranslationID: String? = nil

        var id: Int { reference }

        /// Where the row opens in a reader from: its own reference, in the
        /// Hebrew text's numbering, which the host maps into its reader's.
        /// Not the verse it previews, already mapped into the translation
        /// read: mapped again, a psalm's title that translation keeps as a
        /// heading (3:1 there) would open in a Hebrew-numbered reader at
        /// 3:2, not its title at 3:1 (found by Codex). Before the Hebrew is
        /// read, the verse shown, in `translationID`.
        func readerSource(shownIn translationID: String) -> ReaderSource {
            guard let hebrewTranslationID else {
                return ReaderSource(reference: shownReference, translationID: translationID)
            }
            return ReaderSource(reference: reference, translationID: hebrewTranslationID)
        }

        /// Where a row in the Hebrew text's numbering opens in the reader's
        /// text, by core's rule for going somewhere
        /// (`LampVersification.readerOpens`): a psalm's title opens as its
        /// title where the reader's Bible holds one, else at its verse 1
        /// under the heading; nil where it has nowhere to open.
        static func readerVerse(
            _ reference: Int, hebrewNumbering: LampVersification, readerNumbering: LampVersification,
            holds: (Int) -> Bool
        ) -> Int? {
            LampVersification.readerOpens(reference, from: hebrewNumbering, in: readerNumbering, holds: holds)?.start
        }

        /// Whether `reference`, in the Hebrew text's numbering, is a psalm's
        /// title: verse 0 of its English counterpart, so a Hebrew text
        /// numbering the superscription as verse 1 still names it the title.
        static func isTitle(_ reference: Int, hebrewNumbering: LampVersification) -> Bool {
            hebrewNumbering.opens(reference, in: .standard(.english)).map { $0 % 1_000 == 0 } ?? false
        }

        /// The number the row names, which is also the one it opens at:
        /// naming one verse and opening another would be worse than either.
        var shownReference: Int {
            if let opensAt { return opensAt }
            if case .read(let english) = english { return english.reference }
            return reference
        }
    }

    /// What opening a word gives: its verses, or why there are none. The
    /// bare cases are facts about the library, said once in place of the rows.
    enum Listing: Equatable {
        case rows([Verse])
        case withoutSeptuagint
        /// A text couldn't be read: the one named, where it is known.
        case unreadable(String?)
    }

    private(set) var words: [Word] = []
    /// What the translation being read most often renders each word by, by
    /// its id: the English a reader with no Hebrew goes by.
    private(set) var renderings: [String: String] = [:]
    /// What is listed under a word, by its id. Present means asked.
    private(set) var verses: [String: Listing] = [:]
    /// The Greek text's name, for saying which text is missing a verse.
    private(set) var septuagintName: String?
    /// What the installed Septuagint can say about the Greek word itself.
    private(set) var tagging = LampSeptuagintSection.Tagging.unknown
    /// What that text declares about its own tagging, for the method.
    private(set) var septuagintSources: [LampTranslationSource] = []
    /// The Septuagint's own analysis of the key, where it tags the word: the
    /// whole text, whichever books the page is narrowed to, since the
    /// section is about the Greek Old Testament and not the books chosen.
    private(set) var own: LampStrongsAnalysis?
    /// The same key in the Greek New Testament, for the two side by side.
    private(set) var newTestament: LampStrongsAnalysis?
    /// Each word's verses that the Septuagint renders with this Greek word,
    /// by word id, in the Hebrew text's numbering. Absent until crossed,
    /// which is not the same as empty.
    private(set) var renderedVerses: [String: [Int]] = [:]
    /// Where the Greek word stands in each crossed verse's Greek, by the
    /// Hebrew verse, in code points.
    private(set) var greekMarks: [Int: [Span]] = [:]
    /// What stands in the way of reading a verse as a pairing, by word id
    /// and verse. Absent means nothing does.
    private(set) var pairingDoubts: [String: [Int: String]] = [:]
    private(set) var hasCrossed = false
    /// An installed translation of the Greek Old Testament, for this key.
    private(set) var septuagintInEnglish: String?
    /// Its abbreviation, which names it where the reader chooses.
    private(set) var septuagintInEnglishName: String?
    /// Whether to read that text rather than the reader's own Bible.
    var readsSeptuagintInEnglish = true
    /// How many times the rows have been thrown away: part of a load's
    /// stamp, and of a group's task, which must read them again.
    private(set) var forgets = 0

    private var hebrewCounts: [String: [Int: Int]] = [:]
    private var hebrewSpans: [String: [Int: [Span]]] = [:]
    private var pairingCompeting: [String: [Int: LampSeptuagintSection.Competing]] = [:]
    /// The pages whose doubts have been settled, as `pageKey` gives them.
    private var settledPages: Set<String> = []
    private var loadedKey: String?
    private var countedKey: String?
    /// The key the Septuagint in English was looked for, once answered.
    /// Unset after a failed read, so the question is put again.
    private var septuagintInEnglishFor: String?

    /// The work in flight, one task per thing the loader does. SwiftUI
    /// cancels and restarts these as the section and its groups come and go,
    /// and cancellation only asks; so a replacement waits for its predecessor
    /// to stop, and no older body is still running to write after it. The
    /// Mac's loader found this out over eight rounds of review.
    private var running: [String: Task<Void, Never>] = [:]

    /// Run `work` as the only task for `concern`, once whatever was there
    /// has stopped.
    private func only(_ concern: String, _ work: @escaping @MainActor () async -> Void) async {
        // Cancelled already, it takes no part: on its way past it would
        // cancel the live replacement, and then the successor it queued.
        guard !Task.isCancelled else { return }
        // Claimed without suspending, so a second caller can't chain onto
        // the same predecessor.
        let previous = running[concern]
        let task = Task { @MainActor in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            await work()
        }
        previous?.cancel()
        running[concern] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if running[concern] == task { running[concern] = nil }
    }

    // MARK: Words

    private struct Library: Sendable {
        var words: [Word] = []
        var tagging = LampSeptuagintSection.Tagging.notInstalled
        var septuagintName: String?
        var sources: [LampTranslationSource] = []
        var own: LampStrongsAnalysis?
        var newTestament: LampStrongsAnalysis?
    }

    /// The Hebrew the lexicon names, and what the installed Septuagint says
    /// of the key itself.
    func loadWords(key: String) async {
        await only("words") { [self] in await loadWordsBody(key: key) }
    }

    private func loadWordsBody(key: String) async {
        guard loadedKey != key else { return }
        loadedKey = key
        words = []
        renderings = [:]
        verses = [:]
        tagging = .unknown
        septuagintSources = []
        own = nil
        newTestament = nil
        renderedVerses = [:]
        greekMarks = [:]
        pairingDoubts = [:]
        hasCrossed = false
        hebrewCounts = [:]
        hebrewSpans = [:]
        pairingCompeting = [:]
        settledPages = []
        countedKey = nil
        guard BundledModuleDatabase.Lexicon.language(ofStrongs: key) == "greek" else { return }
        let found = await Task.detached(priority: .userInitiated) { () -> Library in
            var library = Library()
            library.words = StrongsSeptuagint.words(forGreekKey: key).map { hebrew in
                let headword = hebrew.strongs.map(StrongsHeadword.lookUp)
                return Word(hebrew: hebrew, transliteration: headword?.transliteration, gloss: headword?.gloss)
            }
            let database = TranslationDatabase.shared
            let translations = (try? database.getAllTranslations()) ?? []
            guard let septuagint = StrongsSeptuagint.septuagintText(in: translations) else { return library }
            library.septuagintName = septuagint.name
            guard septuagint.features?.strongs == true else {
                library.tagging = .untagged(septuagint.name)
                return library
            }
            library.tagging = .tagged(septuagint.name)
            library.sources = database.tagSources(of: septuagint.id)
            // Counts and places, not the verses' text, which nothing here
            // reads: the rows read their chapters themselves.
            let own = try? database.analyzeStrongs(key: key, translationId: septuagint.id, includingVerseText: false)
            library.own = (own?.occurrenceCount ?? 0) > 0 ? own : nil
            library.newTestament = StrongsSeptuagint.newTestamentText(in: translations).flatMap {
                try? database.analyzeStrongs(key: key, translationId: $0.id, includingVerseText: false)
            }
            return library
        }.value
        // Another key's load has begun meanwhile: this one is not wanted.
        guard loadedKey == key else { return }
        words = found.words
        tagging = found.tagging
        septuagintName = found.septuagintName
        septuagintSources = found.sources
        own = found.own
        newTestament = found.newTestament
    }

    // MARK: Counts and the crossing

    private struct Counted: Sendable {
        var references: [[Int]] = []
        var renderings: [String?] = []
        var counts: [[Int: Int]] = []
        var spans: [[Int: [Span]]] = []
        var crossing: LampSeptuagintSection.Crossing?
    }

    /// Where each Hebrew word stands, counted in the Hebrew text itself
    /// rather than in a translation that tags it, and what the translation
    /// being read most often renders it by; then, where the Septuagint tags
    /// its words, the two crossed, so a list can be narrowed to the verses
    /// where that text reached for this Greek word. The verses and the
    /// crossing land together, so no page is ever read before its doubts.
    func loadCounts(key: String, translationId: String, lemma: String? = nil) async {
        await only("counts") { [self] in
            await loadCountsBody(key: key, translationId: translationId, lemma: lemma)
        }
    }

    private func loadCountsBody(key: String, translationId: String, lemma: String?) async {
        guard countedKey != key, loadedKey == key, !words.isEmpty else { return }
        countedKey = key
        let words = self.words
        let own = self.own
        let counted = await Task.detached(priority: .userInitiated) { () -> Counted in
            var counted = Counted()
            let database = TranslationDatabase.shared
            let translations = (try? database.getAllTranslations()) ?? []
            guard let text = StrongsSeptuagint.hebrewText(in: translations) else {
                counted.references = words.map { _ in [] }
                counted.renderings = words.map { _ in nil }
                counted.counts = words.map { _ in [:] }
                counted.spans = words.map { _ in [:] }
                return counted
            }
            for word in words {
                guard let strongs = word.hebrew.strongs else {
                    counted.references.append([])
                    counted.renderings.append(nil)
                    counted.counts.append([:])
                    counted.spans.append([:])
                    continue
                }
                let analysis = try? database.analyzeStrongs(key: strongs, translationId: text.id, includingVerseText: false)
                var counts: [Int: Int] = [:]
                var spans: [Int: [Span]] = [:]
                // Offsets only, in the code points the tags count in: a
                // common word stands in over a thousand verses, and their
                // text is read for the few rows that need it.
                for occurrence in analysis?.occurrences ?? [] {
                    counts[occurrence.reference, default: 0] += 1
                    spans[occurrence.reference, default: []].append(
                        Span(start: occurrence.startOffset, end: occurrence.endOffset)
                    )
                }
                counted.references.append(analysis?.references ?? [])
                counted.counts.append(counts)
                counted.spans.append(spans)
                // Reading the Hebrew text itself, its "rendering" would be
                // the Hebrew again. A rendering missed only leaves the
                // heading in Hebrew, so it isn't tried again.
                let english = translationId == text.id ? nil
                    : (try? database.analyzeStrongs(key: strongs, translationId: translationId, includingVerseText: false))
                counted.renderings.append(english.flatMap(LampSeptuagintSection.rendering(in:)))
            }
            if let own, let septuagint = StrongsSeptuagint.septuagintText(in: translations) {
                var greekOccurrences: [Int: [Span]] = [:]
                for occurrence in own.occurrences {
                    greekOccurrences[occurrence.reference, default: []].append(
                        Span(start: occurrence.startOffset, end: occurrence.endOffset)
                    )
                }
                counted.crossing = LampSeptuagintSection.cross(
                    words: zip(words, zip(counted.references, counted.counts)).map { word, counted in
                        LampSeptuagintSection.CrossingWord(
                            id: word.id,
                            printed: LampSeptuagintSection.word(word.hebrew),
                            references: counted.0,
                            occurrences: counted.1
                        )
                    },
                    greekForm: own.forms.first?.text ?? lemma,
                    septuagintReferences: Set(own.references),
                    greekOccurrences: greekOccurrences,
                    hebrewNumbering: database.versification(of: text),
                    septuagintNumbering: database.versification(of: septuagint)
                )
            }
            return counted
        }.value
        // Another key's load, or this key's words thrown away, meanwhile.
        guard countedKey == key, loadedKey == key, counted.references.count == self.words.count else {
            if countedKey == key { countedKey = nil }
            return
        }
        for index in self.words.indices {
            let id = self.words[index].id
            self.words[index].references = counted.references[index]
            hebrewCounts[id] = counted.counts[index]
            hebrewSpans[id] = counted.spans[index]
            if let rendering = counted.renderings[index] {
                renderings[id] = rendering
            }
        }
        if let crossing = counted.crossing {
            renderedVerses = crossing.rendered
            greekMarks = crossing.marks
            pairingDoubts = crossing.doubts
            pairingCompeting = crossing.competing
            hasCrossed = true
        }
    }

    // MARK: The Septuagint in English

    /// Whether a translation of the Greek Old Testament is installed, asked
    /// of this key and kept for it alone. A failed read is not an answer,
    /// so it is asked again next time rather than settled as "none".
    func resolveSeptuagintInEnglish(key: String) async {
        await only("english") { [self] in await resolveSeptuagintInEnglishBody(key: key) }
    }

    private func resolveSeptuagintInEnglishBody(key: String) async {
        guard septuagintInEnglishFor != key, loadedKey == key else { return }
        let result = await Task.detached(priority: .utility) { () -> Result<(id: String?, name: String?), Error> in
            let database = TranslationDatabase.shared
            do {
                let translations = try database.getAllTranslations()
                let found = try await LampSeptuagintSection.septuagintInEnglish(
                    among: translations.map {
                        (id: $0.id,
                         tagsStrongs: $0.features?.strongs == true,
                         isOriginalLanguage: StrongsSeptuagint.isOriginalLanguage($0))
                    },
                    key: key
                ) { id in
                    try database.analyzeStrongs(key: key, translationId: id, includingVerseText: false)
                }
                let module = translations.first { $0.id == found }
                return .success((found, module.map { $0.abbreviation.isEmpty ? $0.name : $0.abbreviation }))
            } catch {
                return .failure(error)
            }
        }.value
        guard loadedKey == key, case .success(let found) = result else { return }
        septuagintInEnglishFor = key
        septuagintInEnglishName = found.name
        guard found.id != septuagintInEnglish else { return }
        septuagintInEnglish = found.id
        // Rows already read came from the other text, and nothing in them
        // would say so.
        forgetVerses()
    }

    /// Whether the rows read the Septuagint in English. The reader's choice
    /// where it is offered; where it isn't, their own Bible is that text,
    /// and a choice kept from another Bible must not blank the rows.
    func readsSeptuagintInEnglish(reading translationId: String) -> Bool {
        guard septuagintInEnglish != nil else { return false }
        return readsSeptuagintInEnglish || !LampSeptuagintSection.EnglishChoice.isOffered(
            septuagintInEnglish: septuagintInEnglish,
            readersTranslationID: translationId
        )
    }

    /// Forget the rows so they are read again from the other English. The
    /// counts, the crossing and the doubts don't depend on the English.
    func forgetVerses() {
        verses = [:]
        settledPages = []
        forgets += 1
    }

    // MARK: Verses

    /// What a page load is for. It writes only while this still describes
    /// the loader, whichever order the tasks reach their writes in.
    private struct Stamp: Equatable {
        let key: String?
        let word: String
        let page: String
        let translationId: String
        let readsSeptuagintInEnglish: Bool
        let septuagintInEnglish: String?
        let forgets: Int
    }

    private func stamp(word: String, page: String, translationId: String) -> Stamp {
        Stamp(
            key: loadedKey, word: word, page: page, translationId: translationId,
            readsSeptuagintInEnglish: readsSeptuagintInEnglish,
            septuagintInEnglish: septuagintInEnglish, forgets: forgets
        )
    }

    /// Which page of which word's verses. Not the count alone: one book of
    /// the Septuagint gives a different page, which can be the same length.
    private func pageKey(_ word: String, _ shown: [Int]) -> String {
        "\(word)|\(shown.count)|\(shown.first ?? 0)|\(shown.last ?? 0)"
    }

    private enum Outcome: Sendable {
        case read(septuagint: String, rows: [Verse], settled: [Int: String?], isSettled: Bool)
        case withoutSeptuagint
        case unreadable(String?)
        /// Stopped part way, when the word or the sheet was closed.
        case cutShort
    }

    /// The first `limit` of a word's verses, or of `listed` where the list is
    /// narrowed, each in English with the word marked, with the Septuagint's
    /// Greek under it and the Greek word marked in that, and with any doubt
    /// the words' places settle taken away.
    func loadVerses(
        for word: Word,
        translationId: String,
        showing limit: Int = StrongsSeptuagint.shownVerses,
        references listed: [Int]? = nil
    ) async {
        // One concern per word: two words' pages may be read at once, but a
        // word's own second load replaces its first.
        await only("verses:\(word.id)") { [self] in
            await loadVersesBody(for: word, translationId: translationId, showing: limit, references: listed)
        }
    }

    private func loadVersesBody(
        for word: Word,
        translationId: String,
        showing limit: Int,
        references listed: [Int]?
    ) async {
        guard let key = loadedKey, let references = listed ?? word.references, !references.isEmpty
        else { return }
        let shown = Array(references.prefix(limit))
        let page = pageKey(word.id, shown)
        let began = stamp(word: word.id, page: page, translationId: translationId)
        // A read that failed is worth trying again. The other outcomes are
        // settled: read, or there is no Septuagint to read them from.
        if case .unreadable = verses[word.id] { verses[word.id] = nil }
        if case .rows(let rows) = verses[word.id], rows.map(\.reference) == shown,
           settledPages.contains(page) { return }
        // The references at once, each waiting for its English and Greek, so
        // they are there to read meanwhile. Rows already read keep what they
        // have: asked for more, the first page doesn't blank while the next
        // is read.
        var kept: [Int: Verse] = [:]
        if case .rows(let rows) = verses[word.id] {
            for row in rows where row.english != .pending && row.greek != .pending {
                kept[row.reference] = row
            }
        }
        verses[word.id] = .rows(shown.map { kept[$0] ?? Verse(reference: $0) })
        let source = LampSeptuagintSection.englishSource(
            hebrewKey: word.hebrew.strongs,
            greekKey: key,
            readersTranslationID: translationId,
            septuagintInEnglish: readsSeptuagintInEnglish(reading: translationId) ? septuagintInEnglish : nil
        )
        let doubted = Set((pairingDoubts[word.id] ?? [:]).keys)
        let hebrewSpans = self.hebrewSpans[word.id] ?? [:]
        let greekMarks = self.greekMarks
        let competing = pairingCompeting[word.id] ?? [:]
        let printed = LampSeptuagintSection.word(word.hebrew)
        let reader = Task.detached(priority: .userInitiated) {
            await Self.read(
                shown: shown, translationId: translationId, source: source, doubted: doubted,
                printed: printed, hebrewSpans: hebrewSpans, greekMarks: greekMarks, competing: competing
            )
        }
        let outcome = await withTaskCancellationHandler {
            await reader.value
        } onCancel: {
            reader.cancel()
        }
        // A load that no longer describes the loader writes nothing: a newer
        // one has its own rows to put up.
        guard stamp(word: word.id, page: page, translationId: translationId) == began else { return }
        // Cut short: forget the rows rather than keep them, since a verse not
        // reached would read as missing from the Greek. Opening the word
        // again reads them afresh.
        guard !Task.isCancelled else {
            verses[word.id] = nil
            return
        }
        switch outcome {
        case .read(let name, let rows, let settled, let isSettled):
            septuagintName = name
            verses[word.id] = .rows(rows)
            for (reference, note) in settled {
                pairingDoubts[word.id]?[reference] = note
            }
            if isSettled { settledPages.insert(page) }
        case .withoutSeptuagint:
            verses[word.id] = .withoutSeptuagint
        case .unreadable(let name):
            verses[word.id] = .unreadable(name)
        case .cutShort:
            verses[word.id] = nil
        }
    }

    /// One page's reading, off the main actor: the English, where each row
    /// opens, the Greek, and the Hebrew of the rows whose doubt position may
    /// settle, which are worked out before anything is read so the usual
    /// page, where most rows have nothing to settle, reads none of it.
    nonisolated private static func read(
        shown: [Int],
        translationId: String,
        source: LampSeptuagintSection.EnglishSource?,
        doubted: Set<Int>,
        printed: String,
        hebrewSpans: [Int: [Span]],
        greekMarks: [Int: [Span]],
        competing: [Int: LampSeptuagintSection.Competing]
    ) async -> Outcome {
        let database = TranslationDatabase.shared
        guard let translations = try? database.getAllTranslations() else { return .unreadable(nil) }
        guard let septuagint = StrongsSeptuagint.septuagintText(in: translations) else {
            return .withoutSeptuagint
        }
        guard let hebrew = StrongsSeptuagint.hebrewText(in: translations) else {
            return .unreadable(septuagint.name)
        }
        let hebrewNumbering = database.versification(of: hebrew)
        let septuagintNumbering = database.versification(of: septuagint)

        // The English: the reader's own Bible marked where it renders the
        // Hebrew, or a Septuagint in English marked where it renders the
        // Greek. With neither to mark, the reader's numbers alone.
        let englishModule: String
        let englishMark: String?
        switch source {
        case .septuagintInEnglish(let moduleID, let key), .readersBible(let moduleID, let key):
            englishModule = moduleID
            englishMark = key
        case nil:
            englishModule = translationId
            englishMark = nil
        }
        var english: [Int: LampSeptuagintSection.English] = [:]
        if englishModule != hebrew.id, let module = translations.first(where: { $0.id == englishModule }) {
            do {
                // Each row's verse whole, marked everywhere the word is
                // tagged in it, as the Greek under it is.
                english = LampSeptuagintSection.english(
                    for: shown,
                    hebrewNumbering: hebrewNumbering,
                    englishNumbering: database.versification(of: module),
                    analysis: try englishMark.flatMap {
                        try database.analyzeStrongs(key: $0, translationId: module.id)
                    }
                )
            } catch {
                return Task.isCancelled ? .cutShort : .unreadable(module.name)
            }
        }
        if Task.isCancelled { return .cutShort }

        // Where each row opens: in the reader's own text, even when its
        // English came from a Septuagint in English.
        var opensAt: [Int: Int] = [:]
        if let reading = translations.first(where: { $0.id == translationId }) {
            let readerNumbering = reading.id == hebrew.id ? hebrewNumbering : database.versification(of: reading)
            for reference in shown {
                opensAt[reference] = SeptuagintLoader.Verse.readerVerse(
                    reference, hebrewNumbering: hebrewNumbering, readerNumbering: readerNumbering,
                    holds: { (try? database.verseExists(translationId: reading.id, ref: $0)) ?? false }
                )
            }
        }

        let greek: [Int: String]
        do {
            greek = try await LampSeptuagintSection.greek(
                for: shown,
                hebrewNumbering: hebrewNumbering,
                septuagintNumbering: septuagintNumbering,
                readChapter: StrongsSeptuagint.chapter(of: septuagint.id)
            )
        } catch {
            return error is CancellationError || Task.isCancelled ? .cutShort : .unreadable(septuagint.name)
        }
        let rows = shown.map {
            Verse(
                reference: $0,
                opensAt: opensAt[$0],
                isTitle: Verse.isTitle($0, hebrewNumbering: hebrewNumbering),
                english: english[$0].map(Verse.English.read) ?? .none,
                greek: greek[$0].map(Verse.Greek.text) ?? .absent,
                hebrewTranslationID: hebrew.id
            )
        }

        // Settling. Only rows with a doubt and one Greek verse; never which
        // Hebrew word a Greek word renders, only whether to warn.
        let wanted = LampSeptuagintSection.versesNeedingHebrew(
            among: shown,
            doubted: doubted,
            hebrewNumbering: hebrewNumbering,
            septuagintNumbering: septuagintNumbering
        )
        guard !wanted.isEmpty, !hebrewSpans.isEmpty else {
            return .read(septuagint: septuagint.name, rows: rows, settled: [:], isSettled: true)
        }
        let texts = (try? await LampSeptuagintSection.verses(
            for: wanted,
            numbering: hebrewNumbering,
            textNumbering: hebrewNumbering,
            readChapter: StrongsSeptuagint.chapter(of: hebrew.id)
        )) ?? [:]
        // Part of a page is not a settled page: the rows in a chapter that
        // failed would keep their warnings for good.
        guard wanted.allSatisfy({ texts[$0] != nil }) else {
            return .read(septuagint: septuagint.name, rows: rows, settled: [:], isSettled: false)
        }
        let settled = LampSeptuagintSection.settle(
            verses: wanted,
            hebrewWord: printed,
            hebrewSpans: hebrewSpans,
            hebrewLengths: texts.mapValues { $0.unicodeScalars.count },
            greekSpans: greekMarks,
            greekLengths: greek.mapValues { $0.unicodeScalars.count },
            competing: competing
        )
        return .read(septuagint: septuagint.name, rows: rows, settled: settled, isSettled: true)
    }
}

/// A Septuagint verse to open over the analysis, with the Hebrew word's key
/// to mark in the translation being read.
private struct SeptuagintPreview: Identifiable {
    let id: Int
    let key: String
    /// Where Open in Reader opens from: the row's Hebrew reference.
    let source: ReaderSource
}

/// One Hebrew word's Old Testament verses, a page at a time: each in English
/// with the word marked, the Septuagint's Greek under it with the Greek word
/// marked, and the doubt a row carries where it carries one. A verse tapped
/// opens in the translation being read, at its own number there.
private struct SeptuagintWordGroup: View {
    let word: SeptuagintLoader.Word
    /// The Greek word the list was narrowed by, when it was, for the count.
    var usingGreek: String?
    /// How many verses the word stands in all told, for a narrowed list's
    /// heading to say "of" how many.
    var total: Int?
    /// The verses listed: the word's own, narrowed or not. Their count is
    /// the heading's even when only the first page is read.
    let references: [Int]
    /// The translation being read.
    let translationId: String
    /// Whether the Septuagint's Greek is drawn under each verse.
    var showsGreek = false
    let loader: SeptuagintLoader
    /// A row tapped: the verse to preview, the key to mark, and where it
    /// opens in a reader from.
    let onPreview: (Int, String, ReaderSource) -> Void

    @State private var shownVerses = StrongsSeptuagint.shownVerses
    /// The rows whose doubt is open, by reference.
    @State private var openDoubts: Set<Int> = []

    /// Everything a page is read for. The verses themselves and not only
    /// their count: one book of the Septuagint can give another page of the
    /// same length. `forgets`, because forgetting the rows is the moment they
    /// must be read again, and the English chosen, for the same reason.
    private var loadID: String {
        "\(shownVerses)|\(references.count)|\(references.first ?? 0)|\(references.last ?? 0)"
            + "|\(loader.readsSeptuagintInEnglish)|\(loader.forgets)|\(loader.hasCrossed)"
    }

    /// A card of its own: the word as its heading, then its first verses,
    /// read when the card scrolls into view rather than with the page, and
    /// the way to the word's own analysis at its foot.
    var body: some View {
        Section {
            if references.isEmpty {
                // None of its verses is one the Septuagint uses this Greek
                // word in; the word's own analysis has all of them. Without
                // a number there's nothing to count them by, and it says so.
                if word.hebrew.strongs == nil {
                    note("The lexicon names this word without a Strong’s number, so its verses can’t be counted.")
                } else {
                    analyse
                }
            } else {
                verses
            }
        } header: {
            header
                .task(id: loadID) { if !references.isEmpty { read(shownVerses) } }
        }
    }

    /// The word in Hebrew, then as someone with no Hebrew says it and how
    /// many of its verses are listed: core's heading, which names it again
    /// in Hebrew only where it has nothing else to name it by.
    private var header: some View {
        let rendering = loader.renderings[word.id]
        let transliteration = word.transliteration.flatMap { $0.isEmpty ? nil : $0 }
        return VStack(alignment: .leading, spacing: 3) {
            // In the label colour by name, as `sectionHeader` is: a list's
            // section header greys whatever it is given otherwise.
            if transliteration != nil || rendering != nil {
                Text(LampSeptuagintSection.word(word.hebrew))
                    .font(.title2)
                    .foregroundStyle(Color(uiColor: .label))
            }
            Text(LampSeptuagintSection.heading(
                word.hebrew,
                transliteration: transliteration,
                rendering: rendering,
                verses: references.count,
                of: total,
                usingGreek: usingGreek
            ))
            .font(.headline)
            .foregroundStyle(Color(uiColor: .label))
            // What it means, where the translation being read gives no
            // English of its own to name it by.
            if rendering == nil, let gloss = word.gloss, !gloss.isEmpty {
                Text(gloss)
                    .font(.subheadline)
                    .foregroundStyle(LampTheme.caption)
                    .lineLimit(2)
            }
        }
        .textCase(nil)
        .padding(.top, 10)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var verses: some View {
        switch loader.verses[word.id] {
        case .rows(let listed):
            ForEach(listed) { verse in
                row(verse)
            }
            // One spinner for the page, not one per row.
            if listed.contains(where: { $0.greek == .pending || $0.english == .pending }) {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
            more(beyond: listed.count)
        case .withoutSeptuagint:
            note(LampSeptuagintSection.withoutSeptuagint)
            analyse
        case .unreadable(let name):
            note(LampSeptuagintSection.unreadable(name))
            analyse
        case nil:
            // Asks too, so rows thrown away while the heading was out of view
            // are read again by whatever of the group is showing.
            ProgressView()
                .frame(maxWidth: .infinity)
                .task(id: loadID) { read(shownVerses) }
        }
    }

    /// Read a page of the word's verses, in a task the row doesn't own.
    /// The rows a List shows come and go with the scroll, and a load owned
    /// by the heading was cancelled as it scrolled away, which forgets the
    /// rows: the reader was left with a spinner nothing would fill. The
    /// loader's one-task-per-word keeps a second ask from doubling the work.
    private func read(_ limit: Int) {
        Task {
            await loader.loadVerses(
                for: word, translationId: translationId, showing: limit, references: references
            )
        }
    }

    /// The next page, read in place, where more stand than are shown, and
    /// the word's own analysis for all of them: the one way to it now that
    /// the words have no rows of their own above.
    @ViewBuilder
    private func more(beyond listed: Int) -> some View {
        if references.count > listed {
            Button {
                let next = listed + StrongsSeptuagint.shownVerses
                shownVerses = next
                // Read from here, not left to the heading's task: by the
                // foot of a long list the heading has scrolled away, and a
                // List runs no task for a row it isn't showing.
                read(next)
            } label: {
                HStack {
                    Text("Show \(min(StrongsSeptuagint.shownVerses, references.count - listed)) More")
                    Spacer(minLength: 8)
                    Text("\(listed) of \(references.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        analyse
    }

    @ViewBuilder
    private var analyse: some View {
        if let strongs = word.hebrew.strongs {
            NavigationLink(value: StrongsAnalysisItem(key: strongs)) {
                Text("Analyse \(strongs)")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(LampTheme.caption)
    }

    /// The reference at reading size; the English as scripture is set in a
    /// search result; the Greek a step smaller, not faded out; and the doubt
    /// where there is one. A row with nothing under it is the strong case.
    private func row(_ verse: SeptuagintLoader.Verse) -> some View {
        let reference = verse.shownReference
        // A psalm's title is verse 0 in the Hebrew's numbering: the row says
        // it is the title, and opens where core says the reader's Bible shows
        // it (`readerVerse`), its title or its verse 1 under the heading.
        let isTitle = verse.isTitle ?? (verse.reference % 1_000 == 0)
        // Not before its English is read: until then the number may be the
        // Hebrew one. Refused in the action rather than disabled, which would
        // dim every row while the page loads.
        let isKnown = verse.english != .pending
        let open = {
            // A title with nowhere found to open stays put rather than
            // opening a verse 0 the reader's Bible may not hold.
            guard isKnown, let target = verse.opensAt ?? (isTitle ? nil : reference) else { return }
            onPreview(target, word.hebrew.strongs ?? "", verse.readerSource(shownIn: translationId))
        }
        // Tapped for the verse, not a Button: a row's doubt is a button of
        // its own, and a button inside a button's label never gets the tap.
        return VStack(alignment: .leading, spacing: 6) {
            Text(isTitle
                ? "\(BookOsisCache.shared.displayName(for: reference / 1_000_000)) \((reference % 1_000_000) / 1_000), title"
                : StrongsAnalysisView.referenceTitle(reference, bookNames: [:]))
                .font(.headline)
                .foregroundStyle(.primary)
            // No English where the translation doesn't tag the word here:
            // shown unmarked it would be a guess at which English it is.
            if case .read(let english) = verse.english, let text = english.text {
                Self.englishLine(
                    StrongsSeptuagint.englishPieces(text, marks: english.marks, isInterlinear: isInterlinear)
                )
                    .font(.system(size: 16, design: .serif))
                    .foregroundStyle(LampTheme.readerText)
                    .lineSpacing(2)
            }
            switch showsGreek ? verse.greek : .pending {
            case .text(let greek):
                // The Greek word marked where the tagging puts it, so why
                // the verse is in a narrowed list can be seen.
                SearchResultRow.snippetText(
                    fromMarked: StrongsSeptuagint.marked(greek, at: loader.greekMarks[verse.reference] ?? []),
                    limit: 400
                )
                .font(.system(size: 15, design: .serif))
                .foregroundStyle(LampTheme.readerText)
                .lineSpacing(2)
            case .absent:
                note(LampSeptuagintSection.missingVerse(in: loader.septuagintName))
            case .pending:
                // The reference is worth reading on its own; anything
                // said about the Greek here would be a guess.
                EmptyView()
            }
            if let doubt = loader.pairingDoubts[word.id]?[verse.reference] {
                doubtNote(doubt, for: verse.reference)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open \(StrongsAnalysisView.referenceTitle(reference, bookNames: [:]))", open)
    }

    /// A row that isn't simply one word answering to one word says so in a
    /// word, and why in full on a tap: as a sentence on every such row the
    /// list read as hedging from end to end. A row with nothing under it is
    /// still the strong case.
    private func doubtNote(_ doubt: String, for reference: Int) -> some View {
        let isOpen = openDoubts.contains(reference)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                if isOpen { openDoubts.remove(reference) } else { openDoubts.insert(reference) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "questionmark.circle")
                    Text("Uncertain match")
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .font(.footnote)
                .foregroundStyle(LampTheme.caption)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isOpen ? "Uncertain match, hide why" : "Uncertain match, show why")
            if isOpen {
                Text(doubt)
                    .font(.footnote)
                    .foregroundStyle(LampTheme.caption)
            }
        }
    }

    /// Whether the rows' English is the Septuagint in English, an
    /// interlinear whose word-order numerals are set as superscripts. Only
    /// then: in an ordinary Bible a numeral against a word ("1st") is text.
    private var isInterlinear: Bool {
        loader.readsSeptuagintInEnglish(reading: translationId)
    }

    /// The English with its word marked as a find, and any word-order
    /// numerals raised and small in the caption grey.
    private static func englishLine(_ pieces: [StrongsSeptuagint.EnglishPiece]) -> Text {
        pieces.reduce(Text("")) { line, piece in
            switch piece {
            case .plain(let text): line + Text(text)
            case .match(let text): line + Text.findMatch(text)
            case .marker(let text):
                line + Text(text)
                    .font(.system(size: 11, design: .serif))
                    .baselineOffset(5)
                    .foregroundStyle(LampTheme.caption)
            }
        }
    }
}

/// A bar's share of every occurrence, in a column as wide as "100%" at the
/// reader's text size, so the column lines up from row to row and never
/// breaks "100%" over two lines, as a fixed 34 points did at larger sizes.
private struct PercentColumn: View {
    let text: String

    var body: some View {
        Text(LampStrongsSpread.percent(1))
            .hidden()
            .overlay(alignment: .trailing) {
                Text(text)
                    .foregroundStyle(LampTheme.caption)
            }
            .font(.footnote)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
    }
}

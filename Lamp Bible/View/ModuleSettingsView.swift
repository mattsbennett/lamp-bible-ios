//
//  ModuleSettingsView.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-03.
//

import SwiftUI
import LampCore
import LampModuleKit

struct ModuleSettingsView: View {
    @State var userSettings: UserSettings
    @State private var writes = VisibilityWrites()

    private let generator = UINotificationFeedbackGenerator()

    /// The translations and lexicons listed, read once off the main actor
    /// and again when the library changes, rather than on every access by
    /// the lists' rows and swipe actions.
    @State private var translations: [TranslationModule] = []
    @State private var translationAliases: [String: String] = [:]
    @State private var greekLexicons: [(key: String, name: String)] = []
    @State private var hebrewLexicons: [(key: String, name: String)] = []
    @State private var commentarySeries: [String] = []
    @State private var commentaryLoadFailed = false
    @State private var loadGeneration = 0

    /// Keep distinct stored spellings, including IDs Swift considers canonically equivalent.
    struct HiddenModules {
        private let entries: [(stored: String, id: LampExactID)]

        init(_ value: String, aliases: [String: String] = [:]) {
            entries = value.split(separator: ",").compactMap { part in
                let key = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { return nil }
                return (key, LampExactID(aliases[key] ?? key))
            }
        }

        var ids: Set<LampExactID> { Set(entries.map(\.id)) }

        func showing(_ id: LampExactID) -> String {
            entries.filter { $0.id != id }.map(\.stored).joined(separator: ",")
        }
    }

    struct VisibilityEdit: Sendable {
        let field: WritableKeyPath<UserSettings, String> & Sendable
        let installed: [String]
        let id: String
        let hide: Bool
        var aliases: [String: String] = [:]

        /// Apply the same swipe to the row on screen and to the row inside
        /// the write. An older translation spelling can hide the same ID.
        func apply(to settings: inout UserSettings) {
            let value = settings[keyPath: field]
            let hidden = HiddenModules(value, aliases: aliases)
            let target = LampExactID(id)
            let ids = hidden.ids
            if hide {
                guard !ids.contains(target),
                      installed.lazy.map(LampExactID.init).contains(where: { $0 != target && !ids.contains($0) })
                else { return }
                settings[keyPath: field] = value.isEmpty ? id : value + "," + id
            } else if ids.contains(target) {
                settings[keyPath: field] = hidden.showing(target)
            }
        }
    }

    struct VisibilityWrites {
        var pending: Task<Void, Never>?

        mutating func submit(_ edit: VisibilityEdit, to displayed: inout UserSettings,
                             in database: UserDatabase? = nil) {
            edit.apply(to: &displayed)
            pending = Task.detached { [previous = pending] in
                await previous?.value
                try? (database ?? .shared).updateSettingsIfChanged(edit.apply)
            }
        }

        @MainActor func reload(_ read: () async -> Void) async {
            await pending?.value
            await read()
        }
    }

    private func editVisibility(
        _ field: WritableKeyPath<UserSettings, String> & Sendable, installed: [String]
    ) -> (String, Bool) -> Void {
        { id, hide in
            let edit = VisibilityEdit(field: field, installed: installed, id: id, hide: hide,
                                      aliases: field == \.hiddenTranslations ? translationAliases : [:])
            writes.submit(edit, to: &userSettings)
            loadGeneration &+= 1
        }
    }

    private var showStrongsHints: Binding<Bool> {
        Binding(
            get: { userSettings.showStrongsHints },
            set: { newValue in
                userSettings.showStrongsHints = newValue
                try? UserDatabase.shared.updateSettings { $0.showStrongsHints = newValue }
            }
        )
    }

    private var greekLexiconOrder: Binding<String> {
        Binding(
            get: { userSettings.greekLexiconOrder },
            set: { newValue in
                userSettings.greekLexiconOrder = newValue
                try? UserDatabase.shared.updateSettings { $0.greekLexiconOrder = newValue }
            }
        )
    }

    private var hebrewLexiconOrder: Binding<String> {
        Binding(
            get: { userSettings.hebrewLexiconOrder },
            set: { newValue in
                userSettings.hebrewLexiconOrder = newValue
                try? UserDatabase.shared.updateSettings { $0.hebrewLexiconOrder = newValue }
            }
        )
    }

    /// The commentary the panel opens on when none is open on this device.
    private var defaultCommentarySeries: Binding<String> {
        Binding(
            get: { userSettings.defaultCommentarySeries ?? "" },
            set: { newValue in
                // "None" is a choice too, stored as an empty name: nil means
                // no one has chosen, which sync leaves alone, so a default
                // cleared as nil never reached the other devices.
                userSettings.defaultCommentarySeries = newValue
                try? UserDatabase.shared.updateSettings { $0.defaultCommentarySeries = newValue }
            }
        )
    }

    var body: some View {
        Form {
            SettingsPageTitle("Translations & Lexicons")
            // MARK: - Translations Section
            Section {
                TranslationList(
                    translations: translations,
                    aliases: translationAliases,
                    userSettings: userSettings,
                    editVisibility: editVisibility(\.hiddenTranslations, installed: translations.map(\.id)),
                    onSetDefault: { translationId in
                        setDefaultTranslation(translationId)
                    }
                )
            } header: {
                Text("Translations")
            } footer: {
                Text("Tap to set default. Swipe to hide.")
            }

            // MARK: - Commentaries Section
            if commentaryLoadFailed || !commentarySeries.isEmpty {
                Section {
                    if commentaryLoadFailed {
                        Button("Retry Loading Commentaries") { loadGeneration &+= 1 }
                    }
                    if !commentarySeries.isEmpty {
                        Picker("Default Commentary", selection: defaultCommentarySeries) {
                            Text("None").tag("")
                            ForEach(commentarySeries, id: \.self) { series in
                                Text(series).tag(series)
                            }
                        }
                        .tint(.primary)
                    }
                } header: {
                    Text("Commentaries")
                } footer: {
                    Text("Opened in the tools when no commentary is open on this device, as after reinstalling.")
                }
            }

            // MARK: - Lexicons Section
            Section {
                Toggle(isOn: showStrongsHints) {
                    Text("Show Word Hints")
                }.tint(.accentColor)
            } header: {
                Text("Lexicons")
            } footer: {
                Text("Show visual hints for words in translations with word-level Strong's tagging.")
            }

            Section {
                LexiconOrderListWithHiding(
                    allLexicons: greekLexicons,
                    orderString: greekLexiconOrder,
                    hiddenString: userSettings.hiddenGreekLexicons,
                    editVisibility: editVisibility(\.hiddenGreekLexicons, installed: greekLexicons.map(\.key))
                )
            } header: {
                Text("Greek Lexicons")
            } footer: {
                Text("Drag to reorder (to set order shown in Lexicon view). Swipe to hide.")
            }

            Section {
                LexiconOrderListWithHiding(
                    allLexicons: hebrewLexicons,
                    orderString: hebrewLexiconOrder,
                    hiddenString: userSettings.hiddenHebrewLexicons,
                    editVisibility: editVisibility(\.hiddenHebrewLexicons, installed: hebrewLexicons.map(\.key))
                )
            } header: {
                Text("Hebrew Lexicons")
            } footer: {
                Text("Drag to reorder. Swipe to hide.")
            }
        }
        .settingsPage { EmptyView() }
        .task(id: loadGeneration) { await loadModules() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
            if !LibraryModulesChange.types(in: notification).isDisjoint(with: [.commentary, .dictionary]) {
                loadGeneration &+= 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in
            loadGeneration &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in
            loadGeneration &+= 1
        }
    }

    private struct ListedModules {
        let settings: UserSettings?
        let translations: [TranslationModule]
        let aliases: [String: String]
        let greek: [(key: String, name: String)]
        let hebrew: [(key: String, name: String)]
        let commentaries: ToolPanelView.SeriesList
    }

    private func loadModules() async {
        let generation = loadGeneration
        await writes.reload { await readModules(generation: generation) }
    }

    private func readModules(generation: Int) async {
        guard !Task.isCancelled, generation == loadGeneration else { return }
        let listed = await Task.detached(priority: .userInitiated) {
            ListedModules(
                settings: try? UserDatabase.shared.storedSettings(),
                translations: (try? TranslationDatabase.shared.getAllTranslations()) ?? [],
                aliases: Self.translationAliases(in: .shared),
                greek: Self.lexicons(in: "greek"),
                hebrew: Self.lexicons(in: "hebrew"),
                commentaries: await ToolPanelView.commentarySeriesList(bundled: .shared, user: .shared)
            )
        }.value
        guard !Task.isCancelled, generation == loadGeneration else { return }
        if let settings = listed.settings { userSettings = settings }
        translations = listed.translations
        translationAliases = listed.aliases
        greekLexicons = listed.greek
        hebrewLexicons = listed.hebrew
        commentaryLoadFailed = listed.commentaries.failed
        commentarySeries = listed.commentaries.names
    }

    /// Resolve both spellings before a swipe. The settings write only needs this snapshot.
    nonisolated static func translationAliases(in database: TranslationDatabase) -> [String: String] {
        var aliases: [String: String] = [:]
        for (old, current) in LampTranslationID.renamed {
            aliases[old] = database.held(old)
            aliases[current] = database.held(current)
        }
        return aliases
    }

    /// The bundle's lexicons in a language ("greek" or "hebrew"), and the
    /// user's dictionaries keyed by its Strong's numbers.
    private nonisolated static func lexicons(in language: String) -> [(key: String, name: String)] {
        var available = BundledModuleDatabase.shared.lexicons()
            .filter { $0.language == language }
            .map { (key: $0.lexiconKey, name: $0.shortName) }

        // Discover user dictionary modules with matching keyType
        if let modules = try? ModuleDatabase.shared.registry.getAllModules(type: .dictionary) {
            for module in modules {
                if module.keyType == "strongs-\(language)" {
                    available.append((key: "user-\(module.id)", name: module.name))
                }
            }
        }

        return available
    }

    private func setDefaultTranslation(_ translationId: String) {
        userSettings.readerTranslationId = translationId
        try? UserDatabase.shared.updateSettings { $0.readerTranslationId = translationId }
        generator.notificationOccurred(.success)
    }
}

// MARK: - Translation List

struct TranslationList: View {
    /// Every translation, bundled and installed, as the settings screen read them.
    let translations: [TranslationModule]
    let aliases: [String: String]
    let userSettings: UserSettings
    let editVisibility: (String, Bool) -> Void
    let onSetDefault: (String) -> Void

    /// The one chosen, whether or not it is here: another read in its place
    /// meanwhile isn't the default.
    static func isDefault(_ id: String, stored: String, in database: TranslationDatabase = .shared) -> Bool {
        LampExactID.same(id, database.held(stored))
    }

    /// The installed translations hidden, the stored list read through
    /// the rename of the IDs ending in "s".
    private var hiddenIds: Set<LampExactID> {
        ModuleSettingsView.HiddenModules(userSettings.hiddenTranslations, aliases: aliases).ids
    }

    private var visibleTranslationsList: [TranslationModule] {
        let hidden = hiddenIds
        return translations.filter { !hidden.contains(LampExactID($0.id)) }
    }

    private var hiddenTranslationsList: [TranslationModule] {
        let hidden = hiddenIds
        return translations.filter { hidden.contains(LampExactID($0.id)) }
    }

    var body: some View {
        // Under their languages, as the pickers list them; inside the one
        // Translations section, so as headings in it like Hidden's.
        // Whole Bibles first in each language, then the parts of the Bible
        // under a heading of their own.
        let groups = LampTranslationLanguages.grouped(
            visibleTranslationsList,
            language: { $0.language },
            holdsWholeBible: { TranslationDatabase.shared.holdsWholeBible(translationId: $0.id) }
        )
        ForEach(groups) { group in
            if groups.count > 1 {
                subheader(group.title, isFirst: group.id == groups.first?.id)
            }
            ForEach(group.parts) { part in
            if let title = part.title {
                partHeader(title)
            }
            ForEach(part.items) { translation in
                TranslationRow(
                    translation: translation,
                    isDefault: Self.isDefault(translation.id, stored: userSettings.readerTranslationId),
                    onTap: { onSetDefault(translation.id) }
                )
                .swipeActions(edge: .trailing) {
                    if visibleTranslationsList.count > 1 {
                        Button {
                            editVisibility(translation.id, true)
                        } label: {
                            Label("Hide", systemImage: "eye.slash")
                        }
                        .tint(.orange)
                    }
                }
            }
            }
        }

        if !hiddenTranslationsList.isEmpty {
            subheader("Hidden")

            ForEach(hiddenTranslationsList) { translation in
                HStack {
                    Text(translation.name)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "eye.slash")
                        .foregroundStyle(.tertiary)
                }
                .swipeActions(edge: .trailing) {
                    Button {
                        editVisibility(translation.id, false)
                    } label: {
                        Label("Show", systemImage: "eye")
                    }
                    .tint(.green)
                }
            }
        }
    }

    /// A lesser heading inside a language, over its parts of the Bible.
    private func partHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 4, trailing: 20))
            .listRowSeparator(.hidden, edges: .bottom)
    }

    /// A heading among the rows, the first one close under the section's own.
    private func subheader(_ title: String, isFirst: Bool = false) -> some View {
        Text(title)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: isFirst ? 12 : 24, leading: 20, bottom: 8, trailing: 20))
            .listRowSeparator(.hidden, edges: .bottom)
    }
}

struct TranslationRow: View {
    let translation: TranslationModule
    let isDefault: Bool
    let onTap: () -> Void

    var body: some View {
        HStack {
            Button(action: onTap) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(translation.name)
                    if translation.features?.strongs == true {
                        StrongsBadge()
                    }
                }
                .tint(.primary)
            }
            Spacer()
            if isDefault {
                Image(systemName: "checkmark")
                    .foregroundColor(.accentColor)
            }
        }
    }
}

/// Translations under the languages they are written in (core
/// `LampTranslationLanguages`): the reader's own first, any other modern
/// language, then Biblical Languages, a section each; one plain run where
/// they share a language. For a menu's or a picker's content.
struct TranslationLanguageSections<Rows: View>: View {
    let translations: [TranslationModule]
    @ViewBuilder let rows: ([TranslationModule]) -> Rows

    var body: some View {
        // Whole Bibles first in each language, then the parts of the Bible
        // below a divider. Not a nested Section: in a menu its rows come
        // out disabled, as the Mac found.
        let groups = LampTranslationLanguages.grouped(
            translations,
            language: { $0.language },
            holdsWholeBible: { TranslationDatabase.shared.holdsWholeBible(translationId: $0.id) }
        )
        if groups.count > 1 {
            ForEach(groups) { group in
                Section(group.title) { parts(group) }
            }
        } else if let group = groups.first {
            parts(group)
        }
    }

    @ViewBuilder
    private func parts(_ group: LampTranslationLanguages.Group<TranslationModule>) -> some View {
        ForEach(group.parts) { part in
            if part.id != group.parts.first?.id {
                Divider()
            }
            rows(part.items)
        }
    }
}

// MARK: - Lexicon Order List with Hiding

struct LexiconOrderListWithHiding: View {
    /// The language's lexicons, as the settings screen read them: the
    /// bundle's, and the user's dictionaries keyed by its Strong's numbers.
    let allLexicons: [(key: String, name: String)]
    @Binding var orderString: String
    let hiddenString: String
    let editVisibility: (String, Bool) -> Void

    private var orderedLexicons: [(key: String, name: String)] {
        LampModuleSelection.ordered(
            allLexicons, preferredIDs: LexiconLookup.preferredKeys(in: orderString), id: { $0.key }
        )
    }

    private var visibleLexicons: [(key: String, name: String)] {
        let hidden = ModuleSettingsView.HiddenModules(hiddenString).ids
        return orderedLexicons.filter { !hidden.contains(LampExactID($0.key)) }
    }

    private var hiddenLexiconsList: [(key: String, name: String)] {
        let hidden = ModuleSettingsView.HiddenModules(hiddenString).ids
        return orderedLexicons.filter { hidden.contains(LampExactID($0.key)) }
    }

    var body: some View {
        ForEach(Array(visibleLexicons.enumerated()), id: \.element.key) { _, lexicon in
            HStack {
                Text(lexicon.name)
                Spacer()
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
            }
            .swipeActions(edge: .trailing) {
                if visibleLexicons.count > 1 {
                    Button {
                        editVisibility(lexicon.key, true)
                    } label: {
                        Label("Hide", systemImage: "eye.slash")
                    }
                    .tint(.orange)
                }
            }
        }
        .onMove { from, to in
            var items = visibleLexicons
            items.move(fromOffsets: from, toOffset: to)

            // Rebuild full order: moved visible items + hidden items
            let visibleKeys = items.map { $0.key }
            let hiddenKeysArray = hiddenLexiconsList.map { $0.key }
            orderString = (visibleKeys + hiddenKeysArray).joined(separator: ",")
        }

        if !hiddenLexiconsList.isEmpty {
            Text("Hidden")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowSeparator(.hidden, edges: .bottom)

            ForEach(Array(hiddenLexiconsList.enumerated()), id: \.element.key) { _, lexicon in
                HStack {
                    Text(lexicon.name)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "eye.slash")
                        .foregroundStyle(.tertiary)
                }
                .swipeActions(edge: .trailing) {
                    Button {
                        editVisibility(lexicon.key, false)
                    } label: {
                        Label("Show", systemImage: "eye")
                    }
                    .tint(.green)
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        ModuleSettingsView(userSettings: UserSettings())
    }
}

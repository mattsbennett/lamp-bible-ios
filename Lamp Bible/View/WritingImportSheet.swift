//
//  WritingImportSheet.swift
//  Lamp Bible
//

import LampCore
import SwiftUI

/// Markdown files that have been read and planned, waiting for the person to
/// choose which become writing. The Mac's sheet of the same name, for the
/// phone.
struct PendingWritingImport: Identifiable {
    let id = UUID()
    /// The folder or file chosen, as the sheet names it.
    let sourceName: String
    let plan: LampWritingImportPlan
    /// The writings the plan compared with, exactly as stored then, which
    /// applying checks each write against.
    var planned: [String: Data] = [:]
    /// For the iCloud drop folder: what it held when planned, so a plan the
    /// person cancelled isn't offered again until the folder changes.
    var dropFolderFingerprint: String?
    /// Files chosen in the picker, open until the import is done with, since
    /// their pictures are copied in only as it's applied.
    var access: SecurityScopedAccess?
    /// What this device had ended before the library was read for the plan.
    let since: Int

    /// Whether there is anything to choose: a folder of unchanged and
    /// unreadable files only is not worth a sheet.
    var offersAnything: Bool {
        plan.items.contains { [.create, .update, .conflict].contains($0.action) }
    }
}

/// What importing a folder or files of writing would do, file by file, with
/// nothing written until Import. New and updated writings come ticked; one
/// changed in Lamp since its file was saved waits to be chosen, and one that
/// cannot be imported says why.
struct WritingImportSheet: View {
    let pending: PendingWritingImport
    /// The collections a new writing can go to; asked only when there are two
    /// or more. A writing already in Lamp stays where it is.
    let modules: [Module]
    let defaultModuleID: String
    let onImport: (Set<String>, String) -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String>
    @State private var moduleID: String

    init(
        pending: PendingWritingImport,
        modules: [Module] = [],
        defaultModuleID: String = WritingCollection.id,
        onImport: @escaping (Set<String>, String) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        self.pending = pending
        self.modules = modules.filter { $0.type == .devotional && $0.isEditable }
        self.defaultModuleID = defaultModuleID
        self.onImport = onImport
        self.onCancel = onCancel
        _selection = State(initialValue: Set(
            pending.plan.items.filter(\.importsByDefault).map(\.id)
        ))
        _moduleID = State(initialValue: defaultModuleID)
    }

    private var items: [LampWritingImportItem] { pending.plan.items }

    /// The sheet's sections, in order, and which rows each holds. A conflict
    /// whose text is the file's has a section of its own, since only its
    /// details differ. A writing's documents and sources are the Mac's to
    /// import, and are said to be in a section of their own, rather than
    /// among the files that cannot be imported.
    static var sections: [(title: String, holds: (LampWritingImportItem) -> Bool)] { [
        ("New", { $0.kind != .workspace && $0.action == .create }),
        ("Updated", { $0.action == .update }),
        ("Changed in Lamp", { $0.action == .conflict && !$0.differsInDetailsOnly }),
        ("Details Differ", \.differsInDetailsOnly),
        ("Can’t Import", { $0.kind != .workspace && $0.action == .rejected }),
        ("Unchanged", { $0.kind != .workspace && $0.action == .unchanged }),
        ("Imported on the Mac", { $0.kind == .workspace }),
    ] }

    /// A workspace row's files in a line: how many documents and sources the
    /// manifest names for the writing.
    static func workspaceFacts(_ summary: LampWritingImportWorkspaceSummary?) -> String? {
        guard let summary else { return nil }
        let documents = summary.files.filter { $0.kind == .document && $0.name != nil }.count
        let sources = summary.files.filter { $0.kind == .source && $0.name != nil }.count
        var parts: [String] = []
        if documents > 0 { parts.append("\(documents) document\(documents == 1 ? "" : "s")") }
        if sources > 0 { parts.append("\(sources) source\(sources == 1 ? "" : "s")") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// A deck row's slides in a line, as the Mac's review shows them: how
    /// many, how many hidden, and the pictures they show.
    static func deckFacts(_ deck: LampWritingImportDeckSummary?) -> String? {
        guard let deck else { return nil }
        var parts = ["\(deck.slides) slide\(deck.slides == 1 ? "" : "s")"]
        if deck.hiddenSlides > 0 { parts.append("\(deck.hiddenSlides) hidden") }
        if deck.pictures > 0 { parts.append("\(deck.pictures) picture\(deck.pictures == 1 ? "" : "s")") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var defaultSelection: Set<String> {
        Set(items.filter(\.importsByDefault).map(\.id))
    }

    /// Asked only when a new writing is ticked and there is a choice.
    private var asksForModule: Bool {
        modules.count > 1 && items.contains { $0.action == .create && selection.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(pending.plan.reviewSummary)
                        .foregroundStyle(.secondary)
                    if !defaultSelection.isEmpty {
                        Button(selection.isEmpty ? "Tick New and Updated" : "Untick All") {
                            selection = selection.isEmpty ? defaultSelection : []
                        }
                    }
                    let detailsOnly = pending.plan.detailsOnlyItemIDs
                    if !detailsOnly.isEmpty, !detailsOnly.isSubset(of: selection) {
                        Button("Tick Details-Only Changes") {
                            selection.formUnion(detailsOnly)
                        }
                    }
                    if asksForModule {
                        Picker("New Writing Goes To", selection: $moduleID) {
                            ForEach(modules) { module in
                                Text(module.name).tag(module.id)
                            }
                        }
                        .tint(.primary)
                    }
                } footer: {
                    Text("Nothing is written until you import. A file with no id of its own keeps one made from its path in the folder, so importing the folder again updates these writings rather than adding copies.")
                }

                ForEach(Self.sections, id: \.title) { title, holds in
                    let rows = items.filter(holds)
                    if !rows.isEmpty {
                        Section(title) {
                            ForEach(rows) { item in
                                WritingImportRow(
                                    item: item,
                                    isSelected: selection.contains(item.id)
                                ) {
                                    if selection.contains(item.id) {
                                        selection.remove(item.id)
                                    } else {
                                        selection.insert(item.id)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(pending.sourceName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selection.count == 1 ? "Import 1" : "Import \(selection.count)") {
                        onImport(selection, moduleID)
                        dismiss()
                    }
                    .disabled(selection.isEmpty)
                }
            }
        }
        .onAppear {
            if !modules.contains(where: { $0.id == moduleID }), let first = modules.first {
                moduleID = first.id
            }
        }
    }
}

private struct WritingImportRow: View {
    let item: LampWritingImportItem
    let isSelected: Bool
    let toggle: () -> Void

    private var canImport: Bool {
        [.create, .update, .conflict].contains(item.action)
    }

    var body: some View {
        // Not disabled: a disabled button greys the reason a file can't be
        // imported, which is the one thing that row is there to say.
        Button { if canImport { toggle() } } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if canImport {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .font(.title3)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.kind == .workspace ? "Documents and sources of \(item.title)" : item.title)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text(item.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    if let facts = WritingImportSheet.deckFacts(item.deck) ?? WritingImportSheet.workspaceFacts(item.workspace) {
                        Text(facts)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(noteLines.enumerated()), id: \.offset) { _, note in
                        Text(note.text)
                            .font(.caption)
                            .foregroundStyle(note.isError ? Color.red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .opacity(canImport || item.action == .rejected ? 1 : 0.6)
        .accessibilityAddTraits(canImport && isSelected ? .isSelected : [])
    }

    private var noteLines: [(text: String, isError: Bool)] {
        // The Mac imports a writing's documents and sources: said plainly,
        // not as a fault in the file.
        if item.kind == .workspace {
            return [("Import this folder on the Mac to add them to the writing\u{2019}s workspace.", false)]
        }
        var lines = item.errors.map { ($0, true) }
        if let note = item.conflictNote {
            lines.append((note, false))
        }
        if item.action == .update || item.action == .conflict, !item.changes.isEmpty {
            lines.append(("Differs in: \(item.changes.joined(separator: ", ")).", false))
        }
        lines += item.warnings.map { ($0, false) }
        return lines
    }
}

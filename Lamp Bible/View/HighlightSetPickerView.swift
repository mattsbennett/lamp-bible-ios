//
//  HighlightSetPickerView.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-21.
//

import SwiftUI
import LampModuleKit

/// Sheet view for selecting and managing highlight sets
struct HighlightSetPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var highlightManager = HighlightManager.shared
    @State private var showingNewSetSheet = false
    @State private var setToDelete: HighlightManager.SetDeletion?
    @State private var showingDeleteConfirmation = false
    @State private var setForThemes: HighlightSet?
    @State private var unrecorded: RemovalNotRecorded?
    /// Bumped when the themes sheet closes, so the rows count again.
    @State private var countsGeneration = 0

    var body: some View {
        NavigationView {
            List {
                if highlightManager.availableSets.isEmpty {
                    Text("No highlight sets for this translation.")
                        .foregroundColor(.secondary)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(highlightManager.availableSets, id: \.exactID) { set in
                        HighlightSetRow(
                            set: set,
                            countsGeneration: countsGeneration,
                            isSelected: LampExactID.same(highlightManager.activeSetId, set.id),
                            onSelect: {
                                highlightManager.selectSet(set.id)
                                dismiss()
                            },
                            onEditThemes: {
                                setForThemes = set
                            }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                setToDelete = highlightManager.deletion(of: set)
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .sheet(item: $setForThemes, onDismiss: { countsGeneration &+= 1 }) { set in
                NavigationStack {
                    HighlightThemesListView(set: set)
                }
            }
            .navigationTitle("Highlight Sets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: { showingNewSetSheet = true }) {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingNewSetSheet) {
                NewHighlightSetSheet()
            }
            .confirmationDialog(
                "Delete Highlight Set",
                isPresented: $showingDeleteConfirmation,
                presenting: setToDelete
            ) { chosen in
                Button("Delete \"\(chosen.set.name)\"", role: .destructive) {
                    delete(chosen)
                }
            } message: { chosen in
                Text("This will permanently delete all highlights in \"\(chosen.set.name)\". This action cannot be undone.")
            }
            // The reader's alert would wait behind this sheet.
            .alert(RemovalNotRecorded.title, isPresented: .init(get: { unrecorded != nil }, set: { if !$0 { unrecorded = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(unrecorded?.localizedDescription ?? "")
            }
        }
    }

    private func delete(_ chosen: HighlightManager.SetDeletion) {
        Task {
            do {
                try await highlightManager.delete(chosen)
            } catch let error as RemovalNotRecorded {
                unrecorded = error
            } catch {
                print("[HighlightSetPicker] Error deleting set: \(error)")
                highlightManager.report(error)
            }
        }
    }
}

// MARK: - Highlight Set Row

struct HighlightSetRow: View {
    let set: HighlightSet
    /// Changed by the picker when the counts may be stale.
    var countsGeneration = 0
    let isSelected: Bool
    let onSelect: () -> Void
    var onEditThemes: (() -> Void)? = nil

    var body: some View {
        Button(action: onSelect) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(set.name)
                        .foregroundColor(.primary)

                    if let description = set.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    // Show highlight and theme counts
                    HStack(spacing: 8) {
                        if let count = highlightCount {
                            Text("\(count) highlight\(count == 1 ? "" : "s")")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        if let themeCount = themeCount, themeCount > 0 {
                            Text("\(themeCount) theme\(themeCount == 1 ? "" : "s")")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                }
            }
        }
        .buttonStyle(.plain)
        .task(id: countsKey) { await loadCounts() }
        .contextMenu {
            if let editThemes = onEditThemes {
                Button {
                    editThemes()
                } label: {
                    Label("Edit Themes", systemImage: "tag")
                }
            }
        }
    }

    /// Counted off the main actor when the row appears and when the set or
    /// its themes change, not with every render: the picker re-renders with
    /// each change the highlight manager publishes.
    @State private var highlightCount: Int?
    @State private var themeCount: Int?

    private struct CountsKey: Equatable {
        let setId: LampExactID
        let lastModified: Int
        let generation: Int
    }

    private var countsKey: CountsKey {
        CountsKey(setId: set.exactID, lastModified: set.lastModified, generation: countsGeneration)
    }

    private func loadCounts() async {
        let setId = set.id
        await HighlightManager.shared.writeTail?.value
        guard !Task.isCancelled else { return }
        let store = HighlightStore(database: .shared)
        let highlights = try? await store.count(setID: setId)
        let themes = try? await store.themes(setID: setId).count
        guard !Task.isCancelled else { return }
        highlightCount = highlights
        themeCount = themes
    }
}

// MARK: - New Highlight Set Sheet

struct NewHighlightSetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var highlightManager = HighlightManager.shared
    @State private var name: String = ""
    @State private var description: String = ""
    @State private var errorMessage: String?
    @State private var creation: Task<Void, Never>?
    /// What this device had ended as the sheet opened.
    @State private var since = HighlightManager.shared.since

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Name (optional)", text: $name)
                    TextField("Description (optional)", text: $description)
                }

                if let error = errorMessage {
                    Section {
                        Text(error)
                            .foregroundColor(.red)
                    }
                }
            }
            .disabled(creation != nil)
            .onDisappear { creation?.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in dismiss() }
            .navigationTitle("New Highlight Set")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        creation?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        creation = Task {
                            defer { creation = nil }
                            await createSet()
                        }
                    }
                    .disabled(creation != nil)
                }
            }
        }
    }

    private func createSet() async {
        do {
            _ = try await highlightManager.createHighlightSet(
                name: name.isEmpty ? nil : name,
                description: description.isEmpty ? nil : description, since: since
            )
            dismiss()
        } catch PersonalWriteEnded.wiped {
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Preview

#Preview {
    HighlightSetPickerView()
}

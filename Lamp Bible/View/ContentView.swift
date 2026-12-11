//
//  ContentView.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2023-10-14.
//

import SwiftUI
import LampCore
import LampModuleKit

struct ContentView: View {
    @State private var showingPicker = false
    @State private var date = Date.now
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared
    @State private var importAlertMessage: String?
    @State private var showingImportAlert = false
    @State private var showingDuplicateAlert = false
    @State private var duplicateModuleName = ""
    /// A module file read and waiting on the overwrite question; its
    /// unpacked copy goes when this lets it go.
    @State private var pendingImport: ModuleDocument?
    @State private var pendingImportHasSecurityScope = false
    @State private var devotionalImportPreview: LampFilePreview?
    @State private var stagedDevotionalURL: URL?
    @State private var devotionalModules: [Module] = []
    @State private var showingDevotionalImport = false
    /// A finished import, said without an alert to dismiss.
    @State private var importToast: LampToast?
    /// What the iCloud Import/Writing folder holds that's new, offered
    /// for review.
    @State private var dropFolderImport: PendingWritingImport?
    /// A writing a link opened from anywhere but another writing.
    @State private var linkedWriting: LinkedWriting?
    @Environment(\.scenePhase) private var scenePhase
    /// The translation this scene's reader last showed: a commentary link
    /// from outside opens the reader in it.
    @SceneStorage("readerTranslationId") private var sceneReaderTranslationID: String = ""

    /// The translation a reader opened from the link sheet shows.
    private var linkReaderTranslationID: String {
        sceneReaderTranslationID.isEmpty ? UserDatabase.shared.getSettings().readerTranslation : sceneReaderTranslationID
    }

    var body: some View {
        PlanView()
            .lampToast($importToast)
            // A writing put back with no writing view of it showing, which
            // would say so itself.
            .onReceive(NotificationCenter.default.publisher(for: .writingPutBack)) { note in
                guard let id = note.userInfo?["id"] as? String, let title = note.userInfo?["title"] as? String,
                      DevotionalView.openWritings[LampExactID(id)] == nil else { return }
                importToast = DevotionalView.putBackNotice(title)
            }
            .onChange(of: deepLinkManager.pendingFileImportURL) { _, url in
                guard let url else { return }
                deepLinkManager.pendingFileImportURL = nil
                Task {
                    await handleLampFileImport(url: url)
                }
            }
            .alert("Import", isPresented: $showingImportAlert) {
                Button("OK") {}
            } message: {
                Text(importAlertMessage ?? "")
            }
            .alert("Module Already Exists", isPresented: $showingDuplicateAlert) {
                Button("Overwrite") {
                    if let document = pendingImport {
                        Task {
                            let url = document.source
                            let hasSecurityScope = pendingImportHasSecurityScope
                            pendingImportHasSecurityScope = false
                            let accessing = hasSecurityScope ? false : url.startAccessingSecurityScopedResource()
                            defer {
                                if hasSecurityScope || accessing {
                                    url.stopAccessingSecurityScopedResource()
                                }
                            }
                            do {
                                let media = try await ModuleSyncManager.shared.importDocument(document)
                                announceImport(name: duplicateModuleName, type: document.type, replaced: true, media: media)
                            } catch {
                                importAlertMessage = "Import failed: \(error.localizedDescription)"
                                showingImportAlert = true
                            }
                            pendingImport = nil
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    if pendingImportHasSecurityScope {
                        pendingImport?.source.stopAccessingSecurityScopedResource()
                    }
                    pendingImport = nil
                    pendingImportHasSecurityScope = false
                }
            } message: {
                Text("\"\(duplicateModuleName)\" is already installed. Overwrite it?")
            }
            .onChange(of: deepLinkManager.pendingWritingID) { _, id in
                guard let id else { return }
                deepLinkManager.pendingWritingID = nil
                Task { linkedWriting = await LinkedWriting.load(id: id) }
            }
            // A tapped notification of the assistant finishing: the writing,
            // with its chat over it.
            .onChange(of: deepLinkManager.pendingAssistantWritingID, initial: true) { _, id in
                guard let id else { return }
                deepLinkManager.pendingAssistantWritingID = nil
                Task { linkedWriting = await LinkedWriting.load(id: id, opensAssistant: true) }
            }
            .sheet(item: $deepLinkManager.pendingReaderChat) { _ in
                ReaderChatSheet()
            }
            // A commentary link from outside: its note over whatever screen
            // Lamp is on, as a reader chat is; a verse, or the note's arrow,
            // opens a reader as a verse link does, in the scene's
            // translation, which the sheet maps the note's passage into.
            .sheet(item: $deepLinkManager.pendingCommentaryPage) { page in
                let reader = linkReaderTranslationID
                CommentaryLinkSheet(
                    root: page,
                    translationID: reader,
                    readerTranslationID: reader,
                    onNavigateToVerse: { verse in deepLinkManager.openReader(at: verse, translationID: reader) }
                )
            }
            .bookPlaceAlert($deepLinkManager.pendingCommentaryAlert)
            .sheet(item: $linkedWriting) { linked in
                LinkedWritingSheet(linked: linked)
            }
            .task { await offerDropFolderImport() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await offerDropFolderImport() } }
            }
            .sheet(item: $dropFolderImport) { pending in
                WritingImportSheet(
                    pending: pending,
                    modules: devotionalModules,
                    defaultModuleID: defaultDevotionalModuleId,
                    onImport: { itemIDs, moduleID in
                        Task {
                            do {
                                let result = try await WritingImporter.apply(pending, selecting: itemIDs, into: moduleID)
                                // Seen only once it went in: a writing left out
                                // because it changed meanwhile is offered again.
                                if WritingImporter.isComplete(result) { WritingDropFolder.reviewed(pending) }
                                let summary = WritingImporter.summary(of: result)
                                importToast = LampToast(title: summary.title, message: summary.message)
                            } catch {
                                importAlertMessage = "Import failed: \(error.localizedDescription)"
                                showingImportAlert = true
                            }
                        }
                    },
                    onCancel: { WritingDropFolder.reviewed(pending) }
                )
                .interactiveDismissDisabled()
            }
            .sheet(isPresented: $showingDevotionalImport, onDismiss: cleanupStagedDevotional) {
                if let preview = devotionalImportPreview {
                    ImportPreviewSheet(
                        preview: preview,
                        devotionalModules: devotionalModules,
                        defaultModuleId: defaultDevotionalModuleId,
                        onImport: { moduleId in
                            importStagedDevotional(into: moduleId)
                        },
                        onCancel: {
                            cleanupStagedDevotional()
                        }
                    )
                }
            }
    }

    private func handleLampFileImport(url: URL) async {
        let accessing = url.startAccessingSecurityScopedResource()
        var shouldReleaseAccess = accessing
        defer { if shouldReleaseAccess { url.stopAccessingSecurityScopedResource() } }

        do {
            // Read once: streamed to a temporary database and named by what
            // it holds. A .lamp that isn't a module's is a shared writing.
            let document: ModuleDocument
            do {
                document = try await ModuleSyncManager.readDocument(at: url)
            } catch ModuleDocumentError.notAModule {
                // Try as devotional or devotional collection (JSON or ZIP bundle)
                let preview = try DevotionalSharingManager.shared.previewFile(url)
                if preview.devotionalCount > 0 {
                    // Stage a copy while the security scope is still held, so the import can
                    // run after the user has chosen a destination module.
                    let staged = try DevotionalSharingManager.shared.stageForImport(url)
                    await presentDevotionalImport(preview: preview, stagedURL: staged)
                    return
                }
                importAlertMessage = "Could not read .lamp file."
                showingImportAlert = true
                return
            }

            // Check for duplicate. One question at a time: a file that
            // arrives while another waits on it is let go.
            if let existingName = ModuleSyncManager.shared.existingModuleName(of: document) {
                guard pendingImport == nil else {
                    importAlertMessage = "Answer the question about the module already being imported first."
                    showingImportAlert = true
                    return
                }
                pendingImport = document
                pendingImportHasSecurityScope = accessing
                duplicateModuleName = existingName
                showingDuplicateAlert = true
                shouldReleaseAccess = false
                return
            }

            let media = try await ModuleSyncManager.shared.importDocument(document)
            announceImport(name: ModuleSyncManager.shared.existingModuleName(of: document), type: document.type, media: media)
        } catch {
            importAlertMessage = "Import failed: \(error.localizedDescription)"
            showingImportAlert = true
        }
    }

    // MARK: - Devotional Import

    /// Offers what's new in the drop folder, unless something is already
    /// being shown.
    @MainActor
    private func offerDropFolderImport() async {
        guard dropFolderImport == nil, !showingDevotionalImport,
              let pending = await WritingDropFolder.pendingImport(),
              dropFolderImport == nil, !showingDevotionalImport else { return }
        do {
            try await ModuleSyncManager.shared.ensureDefaultDevotionalsModule()
            devotionalModules = try ModuleDatabase.shared.getAllModules(type: .devotional)
        } catch {
            devotionalModules = []
        }
        dropFolderImport = pending
    }

    /// Module used when the recipient has only one place to put the devotional
    private var defaultDevotionalModuleId: String {
        devotionalModules.first(where: { $0.isEditable })?.id ?? WritingCollection.id
    }

    @MainActor
    private func presentDevotionalImport(preview: LampFilePreview, stagedURL: URL) async {
        do {
            // Guarantee there is at least one editable module to import into
            try await ModuleSyncManager.shared.ensureDefaultDevotionalsModule()
            devotionalModules = try ModuleDatabase.shared.getAllModules(type: .devotional)
        } catch {
            devotionalModules = []
        }

        devotionalImportPreview = preview
        stagedDevotionalURL = stagedURL
        showingDevotionalImport = true
    }

    private func importStagedDevotional(into moduleId: String) {
        guard let staged = stagedDevotionalURL else { return }
        let targetModuleId = moduleId.isEmpty ? defaultDevotionalModuleId : moduleId
        let moduleName = devotionalModules.first(where: { $0.id == targetModuleId })?.name

        // Ownership of the staged file moves to this task so dismissal can't delete it
        // out from under the import.
        stagedDevotionalURL = nil

        Task {
            do {
                let imported = try await DevotionalSharingManager.shared.importAndSave(
                    staged,
                    moduleId: targetModuleId
                )
                let subject = imported.count == 1
                    ? "Writing"
                    : "\(imported.count) writings"
                importToast = LampToast(
                    title: "\(subject) imported",
                    message: moduleName.map { "Now in \($0)" }
                )
            } catch {
                importAlertMessage = "Import failed: \(error.localizedDescription)"
                showingImportAlert = true
            }
            DevotionalSharingManager.shared.discardStagedImport(staged)
        }
    }

    private func announceImport(
        name: String?, type: ModuleType, replaced: Bool = false, media: LampModuleMediaReport = .init()
    ) {
        let verb = replaced ? "Updated" : "Imported"
        let title = name.flatMap { $0.isEmpty ? nil : "\(verb) “\($0)”" } ?? "\(type.displayName) \(verb)"
        importToast = .imported(title: title, message: "\(type.displayName) · ready to use", media: media)
    }

    private func cleanupStagedDevotional() {
        if let staged = stagedDevotionalURL {
            DevotionalSharingManager.shared.discardStagedImport(staged)
            stagedDevotionalURL = nil
        }
        devotionalImportPreview = nil
    }

}

#Preview {
    ContentView()
}

// MARK: - Toast

/// A short confirmation that something finished, shown without stopping the
/// person with an alert they have to dismiss.
struct LampToast: Equatable, Identifiable {
    let id = UUID()
    let title: String
    var message: String? = nil
    var systemImage: String = "checkmark.circle.fill"
    var isError = false
    /// How long it stays: longer for a message with more to read.
    var seconds: Double = 3.5

    /// An import's confirmation, `message` followed by what became of the
    /// media the module carried. Anything not added is said, and the
    /// confirmation is marked and stays longer, so it is seen.
    static func imported(title: String, message: String, media: LampModuleMediaReport) -> LampToast {
        let account = media.account
        var toast = LampToast(title: title, message: ([message] + account.lines).joined(separator: "\n"))
        if account.keptOut {
            toast.systemImage = "exclamationmark.circle.fill"
            toast.isError = true
            toast.seconds = 8
        }
        return toast
    }
}

extension LampModuleMediaReport {
    /// What an import did with the media a module carried, a sentence for
    /// each outcome that happened, in the Mac's words (core record 0146):
    /// "media files", since a report names each by its path alone. None
    /// when it carried none. `keptOut`: any of it was not added.
    var account: (lines: [String], keptOut: Bool) {
        func count(_ outcome: Outcome) -> Int { files.filter { $0.outcome == outcome }.count }
        func mediaFiles(_ n: Int) -> String { n == 1 ? "1 media file" : "\(n) media files" }
        let added = count(.placed), here = count(.alreadyHere)
        let kept = count(.leftAlone(.otherBytes)), blocked = count(.leftAlone(.notAFile))
        let placeless = count(.leftAlone(.noPlaceHere))
        var lines: [String] = []
        if added > 0 { lines.append("\(mediaFiles(added)) added.") }
        if here > 0 { lines.append("\(mediaFiles(here)) already here.") }
        if kept > 0 {
            lines.append("\(mediaFiles(kept)) kept as \(kept == 1 ? "it was" : "they were") (a different file with the same name was already here).")
        }
        if blocked > 0 {
            lines.append("\(mediaFiles(blocked)) couldn't be put in place: something else is already at that path.")
        }
        if placeless > 0 {
            lines.append("\(mediaFiles(placeless)) couldn't be put in place: \(placeless == 1 ? "its path isn't" : "their paths aren't") one Lamp writes this module's media to on this device.")
        }
        if skippedForKind > 0 {
            lines.append("\(mediaFiles(skippedForKind)) skipped: this kind of module doesn't carry media files in this version.")
        }
        return (lines, kept + blocked + placeless + skippedForKind > 0)
    }
}

private struct LampToastModifier: ViewModifier {
    @Binding var toast: LampToast?

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let toast {
                toastView(toast)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast.id) {
                        let spoken = [toast.title, toast.message].compactMap { $0 }.joined(separator: ". ")
                        UIAccessibility.post(notification: .announcement, argument: spoken)
                        try? await Task.sleep(for: .seconds(toast.seconds))
                        withAnimation(.easeInOut(duration: 0.3)) {
                            if self.toast?.id == toast.id { self.toast = nil }
                        }
                    }
            }
        }
        .animation(.spring(duration: 0.35), value: toast)
    }

    @ViewBuilder
    private func toastView(_ toast: LampToast) -> some View {
        let label = HStack(spacing: 12) {
            Image(systemName: toast.systemImage)
                .font(.title2)
                .foregroundStyle(toast.isError ? Color.orange : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if let message = toast.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 480)
        .contentShape(Rectangle())
        .onTapGesture { self.toast = nil }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ImportConfirmation")
        .accessibilityAddTraits(.isStaticText)

        if #available(iOS 26, *) {
            label.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            label
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        }
    }
}

extension View {
    /// Shows `toast` over the top of the view for a few seconds.
    func lampToast(_ toast: Binding<LampToast?>) -> some View {
        modifier(LampToastModifier(toast: toast))
    }
}

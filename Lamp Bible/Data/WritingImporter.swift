//
//  WritingImporter.swift
//  Lamp Bible
//

import CryptoKit
import Foundation
import GRDB
import LampCore
import LampModuleKit

/// Writing imported from Markdown, as the Mac imports it: core reads the
/// files and plans what importing them would do, the person chooses in
/// `WritingImportSheet`, and core writes what they chose. A file with no id
/// of its own takes one from its path, so importing it again updates the
/// writing rather than adding a copy.
enum WritingImporter {
    /// Reads and plans the files or folders chosen. Nothing is written. The
    /// text is read here, but pictures and recordings are copied in only when
    /// the plan is applied, so `access` keeps chosen files open until then.
    /// `since` is what this device had ended as they were chosen: a wipe since
    /// then refuses them.
    static func plan(
        _ urls: [URL], sourceName: String? = nil, access: SecurityScopedAccess? = nil,
        in store: WritingStore = .shared, since: Int
    ) async throws -> PendingWritingImport {
        let name = sourceName ?? Self.sourceName(of: urls)
        let plan = try await Task.detached(priority: .userInitiated) {
            let files = try urls.flatMap { try LampWritingImport.files(at: $0) }
            let imports = try await store.importStore(newWritingsInto: WritingCollection.id, since: since)
            return try await LampWritingImport.plan(files, in: imports, workspace: LampWritingImportNoWorkspace(), comparingWithLibrary: true)
        }.value
        try store.database.personalWrites.check(since: since)
        return PendingWritingImport(sourceName: name, plan: plan, access: access, since: since)
    }

    /// Writes the chosen items, new writings into `moduleID`, and publishes
    /// each collection that changed.
    @discardableResult
    static func apply(
        _ pending: PendingWritingImport, selecting itemIDs: Set<String>, into moduleID: String,
        in writings: WritingStore = .shared
    ) async throws -> LampWritingImportResult {
        let plan = pending.plan
        let store = try await writings.importStore(newWritingsInto: moduleID, since: pending.since)
        let outcome: Result<LampWritingImportResult, Error> = await Task.detached(priority: .userInitiated) {
            do {
                return .success(try await LampWritingImport.apply(
                    plan, selecting: itemIDs, to: store, workspace: LampWritingImportNoWorkspace()
                ))
            } catch {
                return .failure(error)
            }
        }.value
        // Held to here: the files chosen stay open until their media is in.
        withExtendedLifetime(pending.access) {}
        // Core gives a file it couldn't write a reason of its own. A wipe
        // isn't one: what went in before it went with the rest.
        try writings.database.personalWrites.check(since: pending.since)
        // Each writing is saved as it goes, so what went in before a later
        // file failed is published too.
        await store.publishChanges()
        return try outcome.get()
    }

    /// What the sheet calls an import: the folder, the file, or how many.
    static func sourceName(of urls: [URL]) -> String {
        guard urls.count == 1, let url = urls.first else { return "\(urls.count) Files" }
        return url.deletingPathExtension().lastPathComponent
    }

    /// The toast's words for what was written, and for what wasn't.
    static func summary(of result: LampWritingImportResult) -> (title: String, message: String?) {
        let count = result.imported.count
        let title = count == 1 ? "1 writing imported" : "\(count) writings imported"
        var notes: [String] = []
        let refused = result.refused.count
        if refused > 0 {
            notes.append(refused == 1
                ? "1 was changed in Lamp meanwhile and was left as it is"
                : "\(refused) were changed in Lamp meanwhile and were left as they are")
        }
        if let first = result.failed.first {
            notes.append(result.failed.count == 1
                ? "“\(first.item.title)” couldn’t be imported: \(first.reason)"
                : "\(result.failed.count) couldn’t be imported, “\(first.item.title)” first: \(first.reason)")
        }
        notes += result.problems
        return (title, notes.isEmpty ? nil : notes.joined(separator: ". "))
    }

    /// Whether every writing chosen went in.
    static func isComplete(_ result: LampWritingImportResult) -> Bool {
        result.refused.isEmpty && result.failed.isEmpty
    }
}

/// The iCloud Documents/Import/Writing folder, read as an import offered
/// for review. Nothing in it is written or deleted: a file stays where the
/// person put it, and importing the folder again updates what it made.
enum WritingDropFolder {
    /// What the folder held when the person last saw it planned, so a sheet
    /// they cancelled isn't put in front of them again until it changes.
    static let reviewedKey = "writingDropFolder.reviewedFingerprint"

    /// The folder's import, if it holds anything new to choose and the
    /// person hasn't already been shown it as it is. `since` is what this
    /// device had ended as the check began: after a wipe since then there is
    /// nothing to offer until the next check.
    static func pendingImport(since: Int) async -> PendingWritingImport? {
        guard await SyncCoordinator.shared.settings.backend.usesICloudDocuments,
              let folder = DevotionalImportExportManager.shared.importDirectoryURL else { return nil }
        return await pendingImport(
            in: folder, earlierFolder: DevotionalImportExportManager.shared.earlierImportDirectoryURL, since: since
        )
    }

    /// `earlierFolder`, the folder's name before writing was renamed, is
    /// moved to `folder` first. Neither is touched before the library holds
    /// writing.
    static func pendingImport(
        in folder: URL, earlierFolder: URL? = nil, defaults: UserDefaults = .standard,
        store: WritingStore = .shared, since: Int
    ) async -> PendingWritingImport? {
        let reviewed = defaults.string(forKey: reviewedKey)
        return await Task.detached(priority: .utility) { () -> PendingWritingImport? in
            guard (try? store.database.requireClaimed(.devotional)) != nil else { return nil }
            let fileManager = FileManager.default
            var folder = folder
            // A move that couldn't be made this time leaves the earlier
            // folder the one to read, rather than its files unoffered.
            if let earlierFolder,
               DevotionalImportExportManager.moveEarlierFolder(from: earlierFolder, to: folder) == .failed {
                folder = earlierFolder
            }
            guard fileManager.fileExists(atPath: folder.path) else {
                try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                return nil
            }
            // A file iCloud is still bringing down would read as missing; wait
            // for it rather than settle on a plan without it.
            let downloading = requestDownloads(in: folder)
            guard let files = try? LampWritingImport.files(at: folder), !files.isEmpty else { return nil }
            let fingerprint = Self.fingerprint(of: files) + (downloading ? "+downloading" : "")
            guard fingerprint != reviewed,
                  let imports = try? await store.importStore(
                      newWritingsInto: WritingCollection.id, since: since
                  ),
                  let plan = try? await LampWritingImport.plan(files, in: imports, workspace: LampWritingImportNoWorkspace(), comparingWithLibrary: true),
                  (try? store.database.personalWrites.check(since: since)) != nil
            else { return nil }
            let pending = PendingWritingImport(
                sourceName: "Import Folder", plan: plan, dropFolderFingerprint: fingerprint,
                since: since
            )
            guard pending.offersAnything else {
                if !downloading { defaults.set(fingerprint, forKey: reviewedKey) }
                return nil
            }
            return pending
        }.value
    }

    /// The person has seen this plan, imported from it or not.
    static func reviewed(_ pending: PendingWritingImport, defaults: UserDefaults = .standard) {
        guard let fingerprint = pending.dropFolderFingerprint else { return }
        defaults.set(fingerprint, forKey: reviewedKey)
    }

    /// The files' paths and texts, and the pictures and decks found beside
    /// them: the same folder gives the same print, and one whose picture has
    /// since arrived gives another.
    static func fingerprint(of files: [LampWritingImportFile]) -> String {
        var hasher = SHA256()
        for file in files.sorted(by: { $0.path < $1.path }) {
            hasher.update(data: Data(file.path.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data(file.markdown.utf8))
            hasher.update(data: Data([0]))
            // A picture replaced under the same name is a change too: told by
            // its size and when it was saved, rather than reading every byte
            // of every recording on each look.
            for (name, url) in file.attachments.sorted(by: { $0.key < $1.key }) {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                hasher.update(data: Data(name.utf8))
                hasher.update(data: Data("\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? -1)".utf8))
                hasher.update(data: Data([0]))
            }
            if let deck = file.deck {
                hasher.update(data: Data(deck.path.utf8))
                hasher.update(data: deck.data)
            }
            hasher.update(data: Data([1]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A file iCloud hasn't brought down yet — writing, picture or deck —
    /// is a hidden placeholder the reading skips; ask for each, so the next
    /// look finds them. Whether any was still on its way.
    @discardableResult
    static func requestDownloads(
        in folder: URL,
        downloadItem: (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
    ) -> Bool {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(at: folder, includingPropertiesForKeys: nil) else { return false }
        var pending = false
        for case let url as URL in enumerator {
            guard let name = ICloudModuleStorage.filenameForPlaceholder(url.lastPathComponent) else { continue }
            let real = url.deletingLastPathComponent().appendingPathComponent(name)
            try? downloadItem(real)
            pending = true
        }
        return pending
    }
}

/// Files chosen in the document picker, kept open while an import of them
/// is planned and applied, and given back when it's done with.
final class SecurityScopedAccess: @unchecked Sendable {
    private let urls: [URL]

    init(_ urls: [URL]) {
        self.urls = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    deinit {
        urls.forEach { $0.stopAccessingSecurityScopedResource() }
    }
}

extension DevotionalEntry {
    /// With no listed media, the library exports exactly these four fields
    /// for each portable body link, in reference order. Never replace metadata.
    /// A non-empty list missing a body reference stays different to err toward a conflict.
    var rebuiltMediaJSON: String? {
        if let mediaJson {
            guard let list = try? JSONSerialization.jsonObject(with: Data(mediaJson.utf8)) as? [Any],
                  list.isEmpty else { return nil }
        }
        let body = LampPortableDevotionalMedia.plainMarkdown(from: contentJson) ?? contentJson
        guard let links = try? LampPortableDevotionalMedia.references(in: body, devotionalID: id),
              !links.isEmpty else { return nil }
        return StoredJSON.string(links.map {
            ["id": $0.id, "type": $0.kind.rawValue, "filename": $0.filename, "mimeType": $0.mimeType]
        })
    }

    /// The writing as a row of the writings file, losing nothing the phone
    /// keeps.
    func writingFileRow(moduleID: String) -> LampPersonalWritingFile.Row {
        LampPersonalWritingFile.Row(
            id: id, moduleID: moduleID, title: title,
            subtitle: subtitle, author: author, date: date,
            tags: tags, category: category,
            seriesID: seriesId, seriesName: seriesName, seriesOrder: seriesOrder,
            keyScripturesJSON: keyScripturesJson, summaryJSON: summaryJson,
            contentJSON: contentJson, footnotesJSON: footnotesJson,
            relatedIDs: relatedIds, created: created, lastModified: lastModified,
            recordChangeTag: recordChangeTag,
            subscriptionID: subscriptionId, isReadOnly: isReadOnly,
            mediaJSON: mediaJson
        )
    }

    /// A row of the writings file as the phone stores it, as sync stores the
    /// rows of a file it takes in.
    init(row: LampPersonalWritingFile.Row, forList: Bool = false) {
        self.id = row.id
        self.moduleId = row.moduleID
        self.title = row.title
        self.subtitle = row.subtitle
        self.author = row.author
        self.date = row.date
        self.tags = row.tags
        self.category = row.category
        self.seriesId = row.seriesID
        self.seriesName = row.seriesName
        self.seriesOrder = row.seriesOrder
        self.keyScripturesJson = row.keyScripturesJSON
        self.summaryJson = row.summaryJSON
        self.contentJson = row.contentJSON
        self.footnotesJson = row.footnotesJSON
        self.mediaJson = row.mediaJSON
        self.relatedIds = row.relatedIDs
        self.created = row.created
        self.lastModified = row.lastModified
        // As core writes it into the file, which is what sync stores.
        self.searchText = forList ? nil : LampPersonalFile.searchText([
            row.title,
            row.subtitle,
            LampPersonalFile.searchableText(in: row.summaryJSON),
            LampPersonalFile.searchableText(in: row.contentJSON),
            LampPersonalFile.searchableText(in: row.footnotesJSON),
        ])
        self.recordChangeTag = row.recordChangeTag
        self.subscriptionId = row.subscriptionID
        self.isReadOnly = row.isReadOnly
    }
}

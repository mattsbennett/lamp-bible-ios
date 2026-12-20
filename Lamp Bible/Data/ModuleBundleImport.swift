import Foundation
import LampModuleKit

/// The queue keeps the unpacked files through any replacement questions.
final class ModuleBundleImport: Sendable {
    let members: [URL]
    let note: String?
    private let folder: URL

    @concurrent static func unpack(
        _ url: URL, in directory: URL = FileManager.default.temporaryDirectory
    ) async throws -> ModuleBundleImport {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let contents = try LampModuleBundle.Contents(fileAt: url)
        let folder = directory.appendingPathComponent("lamp-bundle-\(UUID().uuidString)", isDirectory: true)
        return try ModuleBundleImport(contents, into: folder)
    }

    private init(_ contents: LampModuleBundle.Contents, into folder: URL) throws {
        self.folder = folder
        members = try contents.unpack(into: folder)
        switch contents.unknownEntries {
        case 0: note = nil
        case 1: note = "1 item needs a newer Lamp"
        case let count: note = "\(count) items need a newer Lamp"
        }
    }

    deinit {
        let folder = folder
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

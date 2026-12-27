//
//  DevotionalMediaStorage.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-19.
//

import Foundation
import UIKit
import AVFoundation
import Accelerate
import LampModuleKit

/// Manages storage and retrieval of media files for devotionals
class DevotionalMediaStorage {
    static let shared = DevotionalMediaStorage(scope: .devotional)
    /// A note's pictures, the same way in a folder of their own, filed as
    /// `NoteMedia.folder` says.
    static let notes = DevotionalMediaStorage(scope: .note)

    private let fileManager = FileManager.default
    private let scope: LampMediaScope

    private let documents: URL

    convenience init(writingDocuments: URL) {
        self.init(scope: .devotional, documents: writingDocuments)
    }

    private init(scope: LampMediaScope, documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]) {
        self.documents = documents
        self.scope = scope
    }

    // MARK: - Bundle format 4

    /// Moves writings' media from format 3's folder, `Documents/DevotionalMedia`,
    /// to format 4's, `Documents/WritingMedia`, which the sync pass mirrors
    /// path for path. The writing collection's folder, `devotionals`, takes
    /// its new name, `writing`, only once the collection has
    /// (`ModuleDatabase.writingCollectionHasItsNewName`): until then, and for
    /// an installed module still called `devotionals`, it keeps its name. It
    /// is asked only where such a folder is there.
    ///
    /// Safe to run again until sync is claimed: it does nothing once there is
    /// nothing left to move, and finishes a move cut short. Where a file is at
    /// both paths, the same bytes are one file, and of two that differ the one
    /// saved later is kept. A folder and a file of one name both stay as they
    /// are. It goes on past what fails, and then throws the first failure.
    static func moveFormatThreeWritingMedia(
        renamingTheCollectionsFolder: @autoclosure () throws -> Bool,
        documents: URL? = nil,
        fileManager: FileManager = .default
    ) throws {
        let docs = documents ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let old = docs.appendingPathComponent(LampSyncFolderLayout.FormatThree.writingMediaDirectory, isDirectory: true)
        let new = docs.appendingPathComponent(LampSyncFolderLayout.devotionalMediaDirectory, isDirectory: true)
        // Moved on a launch when the collection could not yet take its new
        // name, under its old one: renamed now it has.
        let keptName = new.appendingPathComponent(LampSyncFolderLayout.FormatThree.writingCollectionID, isDirectory: true)
        try each([keptName, old]) { folder in
            guard try PathKind(at: folder) == .folder else { return }
            if folder == keptName {
                guard try renamingTheCollectionsFolder() else { return }
                return try merge(
                    keptName, into: new.appendingPathComponent(LampSyncLocalDeletion.writingCollectionID),
                    fileManager: fileManager
                )
            }
            try each(fileManager.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)) { module in
                var name = module.lastPathComponent
                if name == LampSyncFolderLayout.FormatThree.writingCollectionID, try renamingTheCollectionsFolder() {
                    name = LampSyncLocalDeletion.writingCollectionID
                }
                try merge(module, into: new.appendingPathComponent(name), fileManager: fileManager)
            }
            removeIfEmpty(old, fileManager: fileManager)
        }
    }

    private static func each(_ urls: [URL], _ body: (URL) throws -> Void) throws {
        var failure: Error?
        for url in urls {
            do { try body(url) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private static func merge(_ source: URL, into destination: URL, fileManager: FileManager) throws {
        switch (try PathKind(at: source), try PathKind(at: destination)) {
        case (_, .nothing):
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try fileManager.moveItem(at: source, to: destination)
        case (.folder, .folder):
            try each(fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) { child in
                try merge(child, into: destination.appendingPathComponent(child.lastPathComponent), fileManager: fileManager)
            }
            removeIfEmpty(source, fileManager: fileManager)
        case (.file, .file):
            // A file at both: the same bytes are one file. Otherwise one was
            // saved again under the same name, and the later is kept.
            if !fileManager.contentsEqual(atPath: source.path, andPath: destination.path) {
                func saved(_ url: URL) throws -> Date {
                    try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
                }
                if try saved(source) > saved(destination) {
                    try fileManager.removeItem(at: destination)
                    return try fileManager.moveItem(at: source, to: destination)
                }
            }
            try fileManager.removeItem(at: source)
        default: break
        }
    }

    /// Only a folder that could be read is known to be empty.
    private static func removeIfEmpty(_ folder: URL, fileManager: FileManager) {
        guard let left = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return }
        if left.allSatisfy({ $0 == ".DS_Store" }) { try? fileManager.removeItem(at: folder) }
    }

    // MARK: - Directory Management

    /// Get the base media directory in Documents: the folder the scope syncs
    /// under, which the library pass mirrors path for path.
    private var mediaBaseDirectory: URL {
        documents.appendingPathComponent(scope.remoteDirectory)
    }

    /// Get the media directory for a specific module
    func mediaDirectory(moduleId: String) -> URL {
        mediaBaseDirectory.appendingPathComponent(moduleId)
    }

    /// Get the media directory for a specific devotional
    func mediaDirectory(devotionalId: String, moduleId: String) -> URL {
        mediaDirectory(moduleId: moduleId).appendingPathComponent(devotionalId)
    }

    /// Ensure the media directory exists for a devotional
    func ensureMediaDirectory(devotionalId: String, moduleId: String) throws {
        let dir = mediaDirectory(devotionalId: devotionalId, moduleId: moduleId)
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - File Path Helpers

    /// Get the local file URL for a media reference
    func getMediaURL(for mediaRef: DevotionalMediaReference, devotionalId: String, moduleId: String) -> URL? {
        let dir = mediaDirectory(devotionalId: devotionalId, moduleId: moduleId)
        let fileURL = dir.appendingPathComponent(mediaRef.filename)
        return fileManager.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    /// Get the expected file URL for a media reference (may not exist yet)
    func expectedMediaURL(for mediaRef: DevotionalMediaReference, devotionalId: String, moduleId: String) -> URL {
        mediaDirectory(devotionalId: devotionalId, moduleId: moduleId).appendingPathComponent(mediaRef.filename)
    }

    // MARK: - Image Operations

    /// Save an image and create a media reference
    func saveImage(
        _ image: UIImage,
        id: String = UUID().uuidString,
        devotionalId: String,
        moduleId: String,
        quality: CGFloat = 0.8
    ) throws -> DevotionalMediaReference {
        try saveImage(image, id: id, into: mediaDirectory(devotionalId: devotionalId, moduleId: moduleId), quality: quality)
    }

    /// Save an image into a folder of its owner's, and create a media reference
    func saveImage(
        _ image: UIImage,
        id: String = UUID().uuidString,
        into folder: URL,
        quality: CGFloat = 0.8
    ) throws -> DevotionalMediaReference {
        if !fileManager.fileExists(atPath: folder.path) {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        // Determine format and data
        let filename: String
        let data: Data
        let mimeType: String

        if let pngData = image.pngData(), image.hasTransparency {
            filename = "\(id).png"
            data = pngData
            mimeType = "image/png"
        } else if let jpegData = image.jpegData(compressionQuality: quality) {
            filename = "\(id).jpg"
            data = jpegData
            mimeType = "image/jpeg"
        } else {
            throw MediaStorageError.encodingFailed
        }

        // Write to file
        let fileURL = folder.appendingPathComponent(filename)
        try data.write(to: fileURL)

        return DevotionalMediaReference(
            id: id,
            type: .image,
            filename: filename,
            mimeType: mimeType,
            size: data.count,
            width: Int(image.size.width * image.scale),
            height: Int(image.size.height * image.scale)
        )
    }

    /// Load an image from a media reference
    func loadImage(for mediaRef: DevotionalMediaReference, devotionalId: String, moduleId: String) -> UIImage? {
        guard let url = getMediaURL(for: mediaRef, devotionalId: devotionalId, moduleId: moduleId) else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }

    // MARK: - Audio Operations

    /// Save an audio file and create a media reference
    func saveAudio(
        from sourceURL: URL,
        id: String = UUID().uuidString,
        devotionalId: String,
        moduleId: String
    ) throws -> SavedAudio {
        try saveAudio(from: sourceURL, id: id, into: mediaDirectory(devotionalId: devotionalId, moduleId: moduleId))
    }

    func saveAudio(from sourceURL: URL, id: String, into folder: URL) throws -> SavedAudio {
        if !fileManager.fileExists(atPath: folder.path) {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        // Determine filename and mime type
        let sourceExtension = sourceURL.pathExtension.lowercased()
        let filename: String
        let mimeType: String

        switch sourceExtension {
        case "m4a":
            filename = "\(id).m4a"
            mimeType = "audio/mp4"
        case "mp3":
            filename = "\(id).mp3"
            mimeType = "audio/mpeg"
        case "wav":
            filename = "\(id).wav"
            mimeType = "audio/wav"
        case "aac":
            filename = "\(id).aac"
            mimeType = "audio/aac"
        default:
            filename = "\(id).m4a"
            mimeType = "audio/mp4"
        }

        // Copy to destination
        let destURL = folder.appendingPathComponent(filename)
        if fileManager.fileExists(atPath: destURL.path) {
            try fileManager.removeItem(at: destURL)
        }
        try fileManager.copyItem(at: sourceURL, to: destURL)
        // A copy keeps its file's own date, which can be from before a wipe
        // (`ModuleDatabase.mayCopyOldPicture`).
        try fileManager.setAttributes([.creationDate: Date()], ofItemAtPath: destURL.path)

        // Get file size
        let attributes = try fileManager.attributesOfItem(atPath: destURL.path)
        let size = attributes[.size] as? Int

        return SavedAudio(url: destURL, id: id, mimeType: mimeType, size: size)
    }

    /// File placement is synchronous. Only inspecting the recording needs AVFoundation.
    struct SavedAudio {
        let url: URL
        let id: String
        let mimeType: String
        let size: Int?

        func withMetadata(generateWaveform: Bool = true) async throws -> DevotionalMediaReference {
            let (duration, waveform) = try await DevotionalMediaStorage.extractAudioMetadata(
                from: url, generateWaveform: generateWaveform
            )
            return DevotionalMediaReference(
                id: id, type: .audio, filename: url.lastPathComponent, mimeType: mimeType,
                size: size, duration: duration, waveform: waveform
            )
        }
    }

    /// Extract duration and optionally generate waveform from audio file
    private static func extractAudioMetadata(from url: URL, generateWaveform: Bool) async throws -> (duration: Double, waveform: [Float]?) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(duration)

        var waveform: [Float]? = nil
        if generateWaveform {
            waveform = try await generateWaveformData(from: url)
        }

        return (durationSeconds, waveform)
    }

    /// Generate waveform data from audio file
    private static func generateWaveformData(from audioURL: URL, samples: Int = 100) async throws -> [Float] {
        let file = try AVAudioFile(forReading: audioURL)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw MediaStorageError.waveformGenerationFailed
        }

        try file.read(into: buffer)

        guard let floatData = buffer.floatChannelData?[0] else {
            throw MediaStorageError.waveformGenerationFailed
        }

        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else {
            return Array(repeating: 0, count: samples)
        }

        let samplesPerBucket = max(1, frameLength / samples)
        var waveform: [Float] = []

        for i in 0..<samples {
            let start = i * samplesPerBucket
            let end = min(start + samplesPerBucket, frameLength)
            guard start < frameLength else { break }

            // Calculate RMS for this bucket
            var sum: Float = 0
            let slice = UnsafeBufferPointer(start: floatData + start, count: end - start)
            vDSP_svesq(slice.baseAddress!, 1, &sum, vDSP_Length(slice.count))
            let rms = sqrt(sum / Float(slice.count))

            // Normalize to 0-1 range (assuming max RMS of ~0.5)
            waveform.append(min(1, rms * 2))
        }

        // Pad if needed
        while waveform.count < samples {
            waveform.append(0)
        }

        return waveform
    }

    // MARK: - Delete Operations

    /// Delete a media file
    func deleteMedia(_ mediaRef: DevotionalMediaReference, devotionalId: String, moduleId: String) throws {
        let url = expectedMediaURL(for: mediaRef, devotionalId: devotionalId, moduleId: moduleId)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    /// Delete all media for a devotional
    func deleteAllMedia(devotionalId: String, moduleId: String) throws {
        let dir = mediaDirectory(devotionalId: devotionalId, moduleId: moduleId)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
    }

    /// Delete all media for a module
    func deleteAllMedia(moduleId: String) throws {
        let dir = mediaDirectory(moduleId: moduleId)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
    }

    // MARK: - Cloud Sync Helpers

    /// Get the iCloud media directory for a module
    func iCloudMediaDirectory(moduleId: String) -> URL? {
        guard let container = fileManager.url(forUbiquityContainerIdentifier: "iCloud.com.neus.lamp-bible") else {
            return nil
        }
        return container.appendingPathComponent("Documents/Devotionals/\(moduleId)/media")
    }

    /// Upload a media file to iCloud
    func uploadMediaToCloud(_ mediaRef: DevotionalMediaReference, devotionalId: String, moduleId: String) async throws {
        guard await SyncCoordinator.shared.settings.backend.usesICloudDocuments else {
            throw MediaStorageError.cloudNotAvailable
        }
        guard let cloudDir = iCloudMediaDirectory(moduleId: moduleId) else {
            throw MediaStorageError.cloudNotAvailable
        }

        guard let localURL = getMediaURL(for: mediaRef, devotionalId: devotionalId, moduleId: moduleId) else {
            throw MediaStorageError.fileNotFound
        }

        // Ensure cloud directory exists
        if !fileManager.fileExists(atPath: cloudDir.path) {
            try fileManager.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        }

        let cloudURL = cloudDir.appendingPathComponent(mediaRef.filename)

        // Copy to cloud (setUbiquitous for new files)
        if fileManager.fileExists(atPath: cloudURL.path) {
            try fileManager.removeItem(at: cloudURL)
        }

        // Use temp file for setUbiquitous
        let tempURL = fileManager.temporaryDirectory.appendingPathComponent(mediaRef.filename)
        try fileManager.copyItem(at: localURL, to: tempURL)
        try fileManager.setUbiquitous(true, itemAt: tempURL, destinationURL: cloudURL)
    }

    /// Download a media file from iCloud to local cache
    func downloadMediaFromCloud(_ mediaRef: DevotionalMediaReference, devotionalId: String, moduleId: String) async throws {
        guard await SyncCoordinator.shared.settings.backend.usesICloudDocuments else {
            throw MediaStorageError.cloudNotAvailable
        }
        guard let cloudDir = iCloudMediaDirectory(moduleId: moduleId) else {
            throw MediaStorageError.cloudNotAvailable
        }

        let cloudURL = cloudDir.appendingPathComponent(mediaRef.filename)
        guard fileManager.fileExists(atPath: cloudURL.path) else {
            throw MediaStorageError.fileNotFound
        }

        try ensureMediaDirectory(devotionalId: devotionalId, moduleId: moduleId)
        let localURL = expectedMediaURL(for: mediaRef, devotionalId: devotionalId, moduleId: moduleId)

        if fileManager.fileExists(atPath: localURL.path) {
            try fileManager.removeItem(at: localURL)
        }
        try fileManager.copyItem(at: cloudURL, to: localURL)
    }

    // MARK: - Utilities

    /// Calculate total size of all media for a devotional
    func calculateTotalSize(devotionalId: String, moduleId: String) -> Int {
        let dir = mediaDirectory(devotionalId: devotionalId, moduleId: moduleId)
        guard fileManager.fileExists(atPath: dir.path) else { return 0 }

        var totalSize = 0
        if let enumerator = fileManager.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    totalSize += size
                }
            }
        }
        return totalSize
    }
}

// MARK: - Errors

enum MediaStorageError: LocalizedError {
    case encodingFailed
    case waveformGenerationFailed
    case fileNotFound
    case cloudNotAvailable

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode image"
        case .waveformGenerationFailed:
            return "Failed to generate audio waveform"
        case .fileNotFound:
            return "Media file not found"
        case .cloudNotAvailable:
            return "iCloud is not available"
        }
    }
}

// MARK: - UIImage Extension

private extension UIImage {
    var hasTransparency: Bool {
        guard let cgImage = self.cgImage else { return false }
        let alphaInfo = cgImage.alphaInfo
        return alphaInfo == .first || alphaInfo == .last ||
               alphaInfo == .premultipliedFirst || alphaInfo == .premultipliedLast
    }
}

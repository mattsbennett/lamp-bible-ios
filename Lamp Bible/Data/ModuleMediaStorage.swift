//
//  ModuleMediaStorage.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-19.
//

import Foundation
import UIKit
import AVFoundation
import Accelerate
import LampModuleKit

/// Module pictures live in the phone caches until sync claims the library.
class ModuleMediaStorage {
    static let shared = ModuleMediaStorage()

    private let fileManager = FileManager.default

    private let documentsURL: URL?

    private let database: ModuleDatabase?
    private let forInstallation: Bool
    private func roots(writing: Bool = false) -> PhoneRoots {
        if let documentsURL { return PhoneRoots(documents: documentsURL, library: nil) }
        let store = database ?? .shared
        return writing || forInstallation ? store.roots : store.readRoots
    }

    init(database: ModuleDatabase, forInstallation: Bool = false) {
        self.database = database
        self.forInstallation = forInstallation
        documentsURL = nil
    }

    init(documentsURL: URL? = nil) {
        database = nil
        forInstallation = false
        self.documentsURL = documentsURL
    }

    // MARK: - Directory Management

    /// The generic operations share the book import destination. Commentaries
    /// and dictionaries have their own folders, even for the same ID.
    func mediaDirectory(for moduleId: String) -> URL {
        roots(writing: true).pictures(moduleId, kind: .book, among: []).install
    }

    private func writableDirectory(for moduleId: String) throws -> URL {
        let folders = roots(writing: true).pictures(moduleId, kind: .book, among: [])
        // With no valid ID, install is the parent shared by every module.
        guard !folders.read.isEmpty else { throw ModuleMediaError.invalidModuleID }
        return folders.install
    }

    /// Ensure media directory exists for a module
    func ensureMediaDirectory(for moduleId: String) throws {
        let dir = try writableDirectory(for: moduleId)
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
    }

    // MARK: - File Access

    /// Get the local file URL for a media reference
    /// Returns nil if the file doesn't exist locally
    func getMediaURL(for mediaRef: MediaReference, moduleId: String) -> URL? {
        let snapshot = roots()
        let folders = snapshot.pictures(moduleId, kind: .book, among: [])
        if snapshot.library != nil {
            guard let url = LampBookMediaFiles.url(for: mediaRef.filename, in: folders), url.isFileURL else { return nil }
            return url
        }
        guard BookMediaPath.isSafeMediaPath(mediaRef.filename) else { return nil }
        let fileURL = folders.install.appendingPathComponent(mediaRef.filename)
        if fileManager.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        return nil
    }

    /// Get the expected local file URL for a media reference (may not exist yet)
    func expectedMediaURL(for mediaRef: MediaReference, moduleId: String) -> URL {
        let filename = BookMediaPath.isSafeMediaPath(mediaRef.filename)
            ? mediaRef.filename
            : "__invalid_media_reference__"
        return mediaDirectory(for: moduleId).appendingPathComponent(filename)
    }

    // MARK: - Books

    /// Books use the shared cache before the sync claim. Afterwards core
    /// supplies the library's read order and book-only install directory.
    func bookFolders(for moduleId: String) -> LampBookMediaFiles.Folders {
        roots().pictures(moduleId, kind: .book, among: [])
    }

    // MARK: - Commentaries

    /// A commentary always has its own kind's folder. Core excludes
    /// invalid IDs and folders shared by differently spelled IDs.
    func commentaryFolders(for moduleId: String, among otherCommentaries: [String]) -> LampBookMediaFiles.Folders {
        roots().pictures(moduleId, kind: .commentary, among: otherCommentaries)
    }

    /// Where a picture a commentary names is here, or nil: not here yet, or
    /// a name no commentary gives — nested in a folder, a web address, or
    /// anything but one plain name — or one reached through a link.
    func commentaryMediaURL(filename: String, moduleId: String, among otherCommentaries: [String]) -> URL? {
        LampBookMediaFiles.url(for: filename, in: commentaryFolders(for: moduleId, among: otherCommentaries))
    }

    /// Dictionary pictures have their own folder, even for a shared module ID.
    func dictionaryFolders(for moduleId: String, among dictionaries: [String]) -> LampBookMediaFiles.Folders {
        roots().pictures(moduleId, kind: .dictionary, among: dictionaries)
    }

    /// Where a picture a book names is: here, or the web address it names.
    func bookMediaURL(for mediaRef: MediaReference, moduleId: String) -> URL? {
        LampBookMediaFiles.url(for: mediaRef.filename, in: bookFolders(for: moduleId))
    }

    /// Where a picture a book names is put when it arrives, so the reader
    /// finds it there; nil for a name sync can't carry, or that climbs out
    /// of the book's folder.
    func bookMediaInstallURL(for mediaRef: MediaReference, moduleId: String) -> URL? {
        let folders = roots(writing: true).pictures(moduleId, kind: .book, among: [])
        return LampBookMediaFiles.installURL(forFilename: mediaRef.filename, in: folders)
    }

    /// A book's picture where `bookMediaURL` found it, read here or fetched
    /// from the web, off the main thread.
    @concurrent nonisolated static func bookImage(at url: URL) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if url.isFileURL { return UIImage(contentsOfFile: url.path) }
        guard let (data, _) = try? await URLSession.shared.data(from: url), !Task.isCancelled else { return nil }
        return UIImage(data: data)
    }

    // MARK: - Image Operations

    /// Save an image and return a MediaReference
    func saveImage(
        _ image: UIImage,
        id: String = UUID().uuidString,
        moduleId: String,
        quality: CGFloat = 0.8
    ) throws -> MediaReference {
        try ensureMediaDirectory(for: moduleId)

        let filename = "\(id).jpg"
        let fileURL = mediaDirectory(for: moduleId).appendingPathComponent(filename)

        guard let data = image.jpegData(compressionQuality: quality) else {
            throw ModuleMediaError.imageConversionFailed
        }

        try data.write(to: fileURL)

        return MediaReference(
            id: id,
            type: .image,
            filename: filename,
            mimeType: "image/jpeg",
            size: data.count,
            width: Int(image.size.width * image.scale),
            height: Int(image.size.height * image.scale),
            created: Int(Date().timeIntervalSince1970)
        )
    }

    /// Load an image from a media reference
    func loadImage(for mediaRef: MediaReference, moduleId: String) -> UIImage? {
        guard let url = getMediaURL(for: mediaRef, moduleId: moduleId) else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }

    // MARK: - Audio Operations

    /// Save an audio file and return a MediaReference with waveform
    func saveAudio(
        from sourceURL: URL,
        id: String = UUID().uuidString,
        moduleId: String,
        generateWaveform: Bool = true
    ) async throws -> MediaReference {
        try ensureMediaDirectory(for: moduleId)

        let ext = sourceURL.pathExtension.lowercased()
        let mimeType = mimeTypeForExtension(ext)
        let filename = "\(id).\(ext)"
        let destURL = mediaDirectory(for: moduleId).appendingPathComponent(filename)

        // Copy the file
        if fileManager.fileExists(atPath: destURL.path) {
            try fileManager.removeItem(at: destURL)
        }
        try fileManager.copyItem(at: sourceURL, to: destURL)

        // Get file size
        let attributes = try fileManager.attributesOfItem(atPath: destURL.path)
        let size = attributes[.size] as? Int

        // Extract audio metadata
        let duration = try await getAudioDuration(from: destURL)

        // Generate waveform if requested
        var waveform: [Float]? = nil
        if generateWaveform {
            waveform = try? await generateWaveformSamples(from: destURL)
        }

        return MediaReference(
            id: id,
            type: .audio,
            filename: filename,
            mimeType: mimeType,
            size: size,
            duration: duration,
            waveform: waveform,
            created: Int(Date().timeIntervalSince1970)
        )
    }

    /// Get audio duration
    private func getAudioDuration(from url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        return CMTimeGetSeconds(duration)
    }

    /// Generate waveform samples from an audio file
    func generateWaveformSamples(from audioURL: URL, sampleCount: Int = 100) async throws -> [Float] {
        let file = try AVAudioFile(forReading: audioURL)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw ModuleMediaError.waveformGenerationFailed
        }

        try file.read(into: buffer)

        guard let floatData = buffer.floatChannelData?[0] else {
            throw ModuleMediaError.waveformGenerationFailed
        }

        let frameLength = Int(buffer.frameLength)
        let samplesPerBucket = frameLength / sampleCount

        guard samplesPerBucket > 0 else {
            return Array(repeating: 0.5, count: sampleCount)
        }

        var waveform: [Float] = []

        for i in 0..<sampleCount {
            let start = i * samplesPerBucket
            let end = min(start + samplesPerBucket, frameLength)
            let slice = Array(UnsafeBufferPointer(start: floatData + start, count: end - start))

            // RMS of this bucket
            var sum: Float = 0
            vDSP_svesq(slice, 1, &sum, vDSP_Length(slice.count))
            let rms = sqrt(sum / Float(slice.count))

            // Normalize to 0-1 range (assuming max RMS of ~0.5)
            waveform.append(min(1, rms * 2))
        }

        return waveform
    }

    // MARK: - Deletion

    /// Delete a media file
    func deleteMedia(_ mediaRef: MediaReference, moduleId: String) throws {
        let url: URL
        if roots(writing: true).library != nil {
            guard let destination = bookMediaInstallURL(for: mediaRef, moduleId: moduleId) else { return }
            url = destination
        } else {
            _ = try writableDirectory(for: moduleId)
            url = expectedMediaURL(for: mediaRef, moduleId: moduleId)
        }
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    /// Delete all media for a module
    func deleteAllMedia(for moduleId: String) throws {
        let dir = try writableDirectory(for: moduleId)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
    }

    // MARK: - Import from Bundle

    /// Import media files from a bundle (e.g., .lamp file) into local storage
    func importMediaFromBundle(
        bundleMediaDir: URL,
        mediaRefs: [MediaReference],
        moduleId: String
    ) throws {
        if roots(writing: true).library == nil { try ensureMediaDirectory(for: moduleId) }

        for mediaRef in mediaRefs {
            guard let destURL = bookMediaInstallURL(for: mediaRef, moduleId: moduleId) else { continue }
            // Beside the book, found as core finds a book's pictures: the
            // name decoded, then as its metadata writes it, and never
            // through a link, which would be copied as the link.
            let beside = LampBookMediaFiles.Folders(
                read: [bundleMediaDir], install: bundleMediaDir, anchor: bundleMediaDir
            )
            if let sourceURL = LampBookMediaFiles.url(for: mediaRef.filename, in: beside), sourceURL.isFileURL {
                try fileManager.createDirectory(
                    at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                if fileManager.fileExists(atPath: destURL.path) {
                    try fileManager.removeItem(at: destURL)
                }
                try fileManager.copyItem(at: sourceURL, to: destURL)
            }
        }
    }

    /// Export media files to a directory for bundling
    func exportMediaToDirectory(
        mediaRefs: [MediaReference],
        moduleId: String,
        targetDir: URL
    ) throws {
        for mediaRef in mediaRefs {
            guard let sourceURL = getMediaURL(for: mediaRef, moduleId: moduleId) else {
                continue
            }

            let destURL = targetDir.appendingPathComponent(mediaRef.filename)
            try fileManager.createDirectory(
                at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: destURL.path) {
                try fileManager.removeItem(at: destURL)
            }
            try fileManager.copyItem(at: sourceURL, to: destURL)
        }
    }

    // MARK: - Helpers

    private func mimeTypeForExtension(_ ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "aac": return "audio/aac"
        case "ogg": return "audio/ogg"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - Errors

enum ModuleMediaError: Error, LocalizedError {
    case invalidModuleID
    case imageConversionFailed
    case waveformGenerationFailed
    case fileNotFound
    case importFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidModuleID:
            return "This module has no media folder"
        case .imageConversionFailed:
            return "Failed to convert image to JPEG format"
        case .waveformGenerationFailed:
            return "Failed to generate audio waveform"
        case .fileNotFound:
            return "Media file not found"
        case .importFailed(let reason):
            return "Media import failed: \(reason)"
        }
    }
}

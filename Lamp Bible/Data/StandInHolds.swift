//
//  StandInHolds.swift
//  Lamp Bible
//

import Foundation
import LampCore
import LampModuleKit
import os

/// Core can put a server's file over a stand-in, or take it for a deletion
/// there, for more reasons than can be told beforehand. So a checked copy of
/// each is held while core runs, and afterwards the file is compared with it.
/// One that went or changed has its copy moved to Set Aside and listed.
///
/// Only a pass makes one, so a file that changed with no hold here was changed
/// by the person. Call all of it under the pass gate.
struct StandInHolds {
    let database: ModuleDatabase
    let defaults: UserDefaults

    private struct Held: Codable {
        /// As the list has it, with the digest the copy was checked against.
        let entry: LibraryExceptions.StandIn
        let name: String
        let digest: String
    }

    struct Holding: Sendable {
        /// Those with a copy, so that core may do as it finds.
        var held = Set<LampExactID>()
        /// Those with none, which core must leave.
        var waiting: [(path: String, name: String)] = []

        var paths: Set<LampExactID> { held.union(waiting.map { LampExactID($0.path) }) }
    }

    #if DEBUG
    enum Step: CaseIterable { case copied, held, compared, setAside, listed, removed }
    /// For a test to refuse a copy.
    @TaskLocal static var copying: (@Sendable (URL) throws -> Void)?
    /// For a test to stop where it says.
    @TaskLocal static var reached: (@Sendable (Step) throws -> Void)?
    private func reach(_ step: Step) throws { try Self.reached?(step) }
    #endif

    private static let logger = Logger(subsystem: "com.neus.Lamp-Bible", category: "StandInHolds")

    /// Outside the library, where core would list it, and on its volume.
    var folder: URL { LibraryConversion.support(for: database).appendingPathComponent("Stand-in holds") }

    private func place(of path: String) -> URL { folder.appendingPathComponent(LibrarySyncPass.digest(Data(path.utf8))) }

    private func fileDigest(_ file: URL) throws -> String { try LampSyncContentRevision.digest(forFileAt: file) }

    /// Holds a copy of each stand-in not settled at `source`. Call `settleUp`
    /// first, as one still held gets no other.
    @concurrent func hold(unsettledAt source: String) async throws -> Holding {
        let entries = try LibraryExceptions.load(defaults).standIns(unsettledAt: source)
        var holding = Holding()
        guard !entries.isEmpty else { return holding }
        let library = database.phone.library
        var names: [LampExactID: String] = [:]
        do {
            for file in try await library.installedModuleFiles() {
                names[LampExactID(file.module.id)] = file.module.name.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } catch {
            // Only for Settings, which can say the ID.
            try Self.checkCancellation(error)
        }
        var ended: [LibraryExceptions.StandIn] = [], read: [LampExactID: String] = [:]
        for entry in entries {
            try Task.checkCancellation()
            let name = names[LampExactID(entry.id)].flatMap { $0.isEmpty ? nil : $0 } ?? entry.id
            do {
                let place = place(of: entry.path)
                // One `settleUp` couldn't end has a copy that may not be read.
                guard try PathKind(at: place) == .nothing else { throw CocoaError(.fileWriteFileExists) }
                let archive = LibraryConversion.archive(of: entry.id, in: library.rootURL)
                guard try PathKind(at: archive) == .file, let digest = try hold(entry, named: name, archive: archive, at: place) else {
                    ended.append(entry)
                    continue
                }
                if entry.digest == nil { read[LampExactID(entry.path)] = digest }
                holding.held.insert(LampExactID(entry.path))
            } catch {
                try Self.checkCancellation(error)
                Self.logger.error("Stand-in not held: \(PhoneLibrary.errorCase(error), privacy: .public)")
                holding.waiting.append((entry.path, name))
            }
        }
        if !ended.isEmpty || !read.isEmpty {
            var state = try LibraryExceptions.load(defaults)
            state.dropStandIns(where: ended.contains)
            state.nameDigests(read)
            try state.save(defaults)
            defaults.synchronize()
        }
        return holding
    }

    /// The digest of the copy, or nil if the file isn't the one that was
    /// listed. The copy is what is digested, so that they are one and the same.
    private func hold(_ entry: LibraryExceptions.StandIn, named name: String, archive: URL, at place: URL) throws -> String? {
        let fm = FileManager.default
        let scratch = folder.appendingPathComponent("." + UUID().uuidString)
        // What it doesn't take away, the next `settleUp` does.
        defer { try? fm.removeItem(at: scratch) }
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        #if DEBUG
        try Self.copying?(archive)
        #endif
        let copy = scratch.appendingPathComponent(Self.fileName)
        try fm.copyItem(at: archive, to: copy)
        let digest = try fileDigest(copy)
        guard entry.digest == nil || entry.digest == digest else { return nil }
        var entry = entry
        entry.digest = digest
        try JSONEncoder().encode(Held(entry: entry, name: name, digest: digest))
            .write(to: scratch.appendingPathComponent(Self.noteName))
        #if DEBUG
        try reach(.copied)
        #endif
        // By its name it is whole and checked.
        try fm.moveItem(at: scratch, to: place)
        #if DEBUG
        try reach(.held)
        #endif
        return digest
    }

    private static let fileName = "file.lamp", noteName = "stand-in.json"

    /// Ends each hold there is, whichever pass made it. False if any couldn't
    /// be, and is left for another try. It throws only if it is cancelled.
    @concurrent func settleUp() async throws -> Bool {
        let fm = FileManager.default
        var isDone = true
        do {
            guard try PathKind(at: folder) == .folder else { return true }
            for name in try fm.contentsOfDirectory(atPath: folder.path) {
                try Task.checkCancellation()
                let place = folder.appendingPathComponent(name)
                do {
                    // One never finished, or already done with.
                    if name.hasPrefix(".") { try fm.removeItem(at: place) } else { try end(place) }
                } catch {
                    try Self.checkCancellation(error)
                    Self.logger.error("Stand-in hold kept: \(PhoneLibrary.errorCase(error), privacy: .public)")
                    isDone = false
                }
            }
        } catch {
            try Self.checkCancellation(error)
            Self.logger.error("Stand-in holds not read: \(PhoneLibrary.errorCase(error), privacy: .public)")
            return false
        }
        return isDone
    }

    /// The only place a hold is taken away, once the installed file has been
    /// compared with it. Each step can be repeated after a kill.
    private func end(_ place: URL) throws {
        let fm = FileManager.default
        let held = try JSONDecoder().decode(Held.self, from: Data(contentsOf: place.appendingPathComponent(Self.noteName)))
        let entry = held.entry
        let archive = LibraryConversion.archive(of: entry.id, in: database.phone.library.rootURL)
        let isThere = try PathKind(at: archive) == .file && fileDigest(archive) == held.digest
        #if DEBUG
        try reach(.compared)
        #endif
        if !isThere {
            let copy = try LibraryConversion.setAside(place.appendingPathComponent(Self.fileName), path: entry.path,
                                                      digest: held.digest, database: database, fileDigest: fileDigest)
            #if DEBUG
            try reach(.setAside)
            #endif
            var state = try LibraryExceptions.load(defaults)
            state.listReplaced(held.name, kind: entry.kind, copy: copy.lastPathComponent)
            // A claim made since can have listed another file at this path.
            state.dropStandIns {
                $0.kind == entry.kind && LampExactID.same($0.id, entry.id) && LampExactID.same($0.path, entry.path)
                    && ($0.digest == nil || $0.digest == held.digest)
            }
            try state.save(defaults)
            // On disk before what it is read from goes.
            defaults.synchronize()
            #if DEBUG
            try reach(.listed)
            #endif
        }
        // It goes in one step, so that part of one is never taken for a whole.
        let gone = folder.appendingPathComponent("." + UUID().uuidString)
        try fm.moveItem(at: place, to: gone)
        try? fm.removeItem(at: gone)
        #if DEBUG
        try reach(.removed)
        #endif
    }

    private static func checkCancellation(_ error: any Error) throws {
        try Task.checkCancellation()
        if error is CancellationError { throw error }
    }
}

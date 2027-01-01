import Foundation
import LampModuleKit
import SQLite3

/// What a preview says of a `.lamp` or `.lampbundle` file. The file may come
/// from anyone: it is only read, a file it can't make out is named by its
/// filename, and nothing here decides whether it imports.
struct LampFileSummary: Equatable, Sendable {
    var title: String
    var kind: String

    /// From the name alone.
    init(named url: URL) {
        title = url.deletingPathExtension().lastPathComponent
        kind = url.pathExtension.lowercased() == LampModuleBundle.filenameExtension ? "Lamp module bundle" : "Lamp file"
    }

    /// Unpacks to a file in `temporary`, never to memory. iOS shows nothing
    /// until this returns, so a module that unpacks to more than
    /// `mostUnpacked` keeps its filename. Importing allows far more.
    init(
        reading url: URL, mostUnpacked: Int64 = 256 << 20,
        in temporary: URL = FileManager.default.temporaryDirectory
    ) {
        self.init(named: url)
        Self.removeAbandoned(in: temporary)
        let scope = LampSecurityScope(url)
        defer { scope.end() }
        if url.pathExtension.lowercased() == LampModuleBundle.filenameExtension {
            if let count = try? LampModuleBundle.Contents(fileAt: url).members.count {
                kind = count == 1 ? "1 module" : "\(count) modules"
            }
            return
        }
        // A shared writing is JSON, or a zip when it carries pictures or
        // recordings. Its file is named after it.
        let start = (try? FileHandle(forReadingFrom: url).read(upToCount: 4)) ?? Data()
        if start.first == UInt8(ascii: "{") || start == Data([0x50, 0x4B, 0x03, 0x04]) {
            kind = "Writing"
            return
        }
        let unpacked = temporary.appendingPathComponent("\(Self.prefix)\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: unpacked) }
        guard (try? LampZlib.decompress(fileAt: url, to: unpacked, maximumBytes: mostUnpacked)) != nil else { return }
        read(unpacked)
    }

    private static let prefix = "lamp-preview-"

    /// iOS can end the extension before it removes the file it unpacked. One
    /// this old belongs to no preview still being read.
    private static func removeAbandoned(in folder: URL) {
        let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
        )
        for file in files ?? [] where file.lastPathComponent.hasPrefix(prefix) {
            guard let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  changed < Date(timeIntervalSinceNow: -600) else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The table that tells each kind, and where its name is. A series is
    /// asked before its volumes. One with no name of its own keeps the
    /// filename, never the name of its first volume or set.
    private static let kinds: [(table: String, kind: String, name: (table: String, column: String))] = [
        ("translation_meta", "Bible translation", ("translation_meta", "name")),
        ("translations", "Bible translation", ("translations", "name")),
        ("module_metadata", "Dictionary", ("module_metadata", "name")),
        ("series_meta", "Commentary", ("series_meta", "name")),
        ("commentary_books", "Commentary", ("commentary_books", "title")),
        ("book_modules", "Book", ("book_modules", "title")),
        ("plans", "Reading plan", ("plans", "name")),
        ("quiz_modules", "Quiz", ("quiz_modules", "name")),
        ("devotional_entries", "Writing", ("module_meta", "name")),
        ("note_entries", "Notes", ("module_meta", "name")),
        ("highlight_meta", "Highlights", ("highlight_meta", "name")),
        ("highlight_sets", "Highlights", ("module_meta", "name")),
    ]

    private mutating func read(_ file: URL) {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return }
        // No value or row longer than this is read.
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1 << 20)
        guard let found = Self.kinds.first(where: { Self.hasTable($0.table, in: db) }) else { return }
        kind = found.kind
        guard Self.hasTable(found.name.table, in: db),
              let name = Self.text("SELECT \(found.name.column) FROM \(found.name.table) LIMIT 1", in: db)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
        title = String(String.UnicodeScalarView(name.unicodeScalars.prefix(200)))
    }

    /// An ordinary table. A view or a virtual table could run anything in
    /// place of the read.
    private static func hasTable(_ name: String, in db: OpaquePointer?) -> Bool {
        text("SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND name = '\(name)'", in: db) != nil
    }

    private static func text(_ sql: String, in db: OpaquePointer?) -> String? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }
}

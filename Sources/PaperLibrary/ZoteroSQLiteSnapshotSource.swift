import Foundation
import SQLite3

/// Fast, zero-lock external Zotero connector that reads an isolated temporary copy of `~/Zotero/zotero.sqlite`
/// (+ `-wal`/`-shm`), extracting bibliographic metadata, PDF attachment paths, Zotero notes, and PDF annotations.
/// Works identically whether Zotero.app is running, App-Napped, or closed, and never locks or modifies Zotero's DB.
public final class ZoteroSQLiteSnapshotSource: PaperLibrarySource, @unchecked Sendable {
    public let sourceKind: PaperSourceKind = .zotero
    public let zoteroDataDirectory: URL

    public init(zoteroDataDirectory: URL? = nil) {
        self.zoteroDataDirectory =
            zoteroDataDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Zotero", isDirectory: true)
    }

    private var sqliteURL: URL {
        zoteroDataDirectory.appendingPathComponent("zotero.sqlite", isDirectory: false)
    }

    public func isAvailable() async -> Bool {
        FileManager.default.isReadableFile(atPath: sqliteURL.path)
    }

    public func sync(into store: PaperLibraryStore, force: Bool = false) async throws -> LibrarySyncSummary {
        guard FileManager.default.isReadableFile(atPath: sqliteURL.path) else {
            throw PaperLibraryError.zoteroUnavailable("zotero.sqlite not found at \(sqliteURL.path)")
        }

        let fingerprint = computeSourceFingerprint()
        let previousVersion = try store.lastSyncedVersion(for: .zotero)
        let currentStats = try store.stats()
        if !force,
            let previousVersion,
            fingerprint > 0,
            previousVersion == fingerprint,
            currentStats.paperCount > 0
        {
            return LibrarySyncSummary(
                sourceKind: .zotero,
                syncedPapers: 0,
                libraryVersion: fingerprint,
                skippedUnchanged: true
            )
        }

        let papers = try readPapersFromSnapshot()
        try store.upsertPapers(papers)
        try store.updateSyncState(sourceKind: .zotero, version: fingerprint)

        return LibrarySyncSummary(
            sourceKind: .zotero,
            syncedPapers: papers.count,
            libraryVersion: fingerprint,
            skippedUnchanged: false
        )
    }

    /// Combines `zotero.sqlite` and `zotero.sqlite-wal` mtime + size into a stable positive version integer.
    private func computeSourceFingerprint() -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let fm = FileManager.default
        for name in ["zotero.sqlite", "zotero.sqlite-wal"] {
            let path = zoteroDataDirectory.appendingPathComponent(name).path
            if let attrs = try? fm.attributesOfItem(atPath: path) {
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let mtime = UInt64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                for v in [size, mtime] {
                    hash ^= v
                    hash &*= 1_099_511_628_211
                }
            }
        }
        return Int(hash & 0x7FFF_FFFF)
    }

    private func readPapersFromSnapshot() throws -> [LibraryPaper] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("paper_term_zotero_snap_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let copiedDB = tempDir.appendingPathComponent("zotero.sqlite")
        try fm.copyItem(at: sqliteURL, to: copiedDB)
        for suffix in ["-wal", "-shm"] {
            let src = zoteroDataDirectory.appendingPathComponent("zotero.sqlite\(suffix)")
            if fm.fileExists(atPath: src.path) {
                let dst = tempDir.appendingPathComponent("zotero.sqlite\(suffix)")
                try? fm.copyItem(at: src, to: dst)
            }
        }

        var db: OpaquePointer?
        // Open the isolated temporary snapshot read-write with `query_only=ON` rather than `SQLITE_OPEN_READONLY`:
        // on macOS SQLite 3.54+, `SQLITE_OPEN_READONLY` can fail with SQLITE_CANTOPEN (14) on WAL DBs when `-shm` is absent.
        let rc = sqlite3_open_v2(copiedDB.path, &db, SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let db { sqlite3_close(db) }
            throw PaperLibraryError.zoteroUnavailable(msg)
        }
        defer { sqlite3_close_v2(db) }
        _ = sqlite3_exec(db, "PRAGMA query_only=ON;", nil, nil, nil)

        return try extractPapers(from: db)
    }

    private func extractPapers(from db: OpaquePointer) throws -> [LibraryPaper] {
        // 1. Load all non-deleted PDF attachments
        struct AttachmentRow {
            let attachmentItemID: Int64
            let attachmentKey: String
            let parentItemID: Int64?
            let rawPath: String
        }

        var attachments: [AttachmentRow] = []
        let attSQL = """
            SELECT ia.itemID, i.key, ia.parentItemID, ia.path
            FROM itemAttachments ia
            JOIN items i ON i.itemID = ia.itemID
            LEFT JOIN deletedItems di ON di.itemID = i.itemID
            LEFT JOIN deletedItems pdi ON pdi.itemID = ia.parentItemID
            WHERE di.itemID IS NULL
              AND pdi.itemID IS NULL
              AND (lower(COALESCE(ia.contentType, '')) = 'application/pdf'
                   OR lower(COALESCE(ia.path, '')) LIKE '%.pdf');
            """
        let attStmt = try prepare(db, attSQL)
        defer { sqlite3_finalize(attStmt) }
        while sqlite3_step(attStmt) == SQLITE_ROW {
            let itemID = sqlite3_column_int64(attStmt, 0)
            guard let key = colText(attStmt, 1), let rawPath = colText(attStmt, 3), !rawPath.isEmpty else { continue }
            let parentID: Int64? =
                sqlite3_column_type(attStmt, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(attStmt, 2)
            attachments.append(
                AttachmentRow(attachmentItemID: itemID, attachmentKey: key, parentItemID: parentID, rawPath: rawPath))
        }

        guard !attachments.isEmpty else { return [] }

        // 2. Load parent item keys & dateModified
        var itemMeta: [Int64: (key: String, dateModified: Date)] = [:]
        let itemStmt = try prepare(db, "SELECT itemID, key, dateModified FROM items;")
        defer { sqlite3_finalize(itemStmt) }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        while sqlite3_step(itemStmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(itemStmt, 0)
            guard let key = colText(itemStmt, 1) else { continue }
            let dateStr = colText(itemStmt, 2) ?? ""
            let date = df.date(from: dateStr) ?? Date()
            itemMeta[id] = (key, date)
        }

        // 3. Load field values (title, date, venue, DOI, abstractNote)
        var fieldsByItem: [Int64: [String: String]] = [:]
        let dataSQL = """
            SELECT id.itemID, f.fieldName, idv.value
            FROM itemData id
            JOIN fields f ON f.fieldID = id.fieldID
            JOIN itemDataValues idv ON idv.valueID = id.valueID
            WHERE f.fieldName IN ('title','date','publicationTitle','conferenceName','proceedingsTitle','bookTitle','repository','DOI','abstractNote');
            """
        let dataStmt = try prepare(db, dataSQL)
        defer { sqlite3_finalize(dataStmt) }
        while sqlite3_step(dataStmt) == SQLITE_ROW {
            let itemID = sqlite3_column_int64(dataStmt, 0)
            if let field = colText(dataStmt, 1), let value = colText(dataStmt, 2), !value.isEmpty {
                fieldsByItem[itemID, default: [:]][field] = value
            }
        }

        // 4. Load creators ordered by orderIndex
        var authorsByItem: [Int64: [String]] = [:]
        let creatorSQL = """
            SELECT ic.itemID, c.firstName, c.lastName
            FROM itemCreators ic
            JOIN creators c ON c.creatorID = ic.creatorID
            ORDER BY ic.itemID ASC, ic.orderIndex ASC;
            """
        let creatorStmt = try prepare(db, creatorSQL)
        defer { sqlite3_finalize(creatorStmt) }
        while sqlite3_step(creatorStmt) == SQLITE_ROW {
            let itemID = sqlite3_column_int64(creatorStmt, 0)
            let first = colText(creatorStmt, 1)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let last = colText(creatorStmt, 2)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
            if !name.isEmpty {
                authorsByItem[itemID, default: []].append(name)
            }
        }

        // 5. Load tags
        var tagsByItem: [Int64: [String]] = [:]
        let tagSQL = """
            SELECT it.itemID, t.name
            FROM itemTags it
            JOIN tags t ON t.tagID = it.tagID;
            """
        let tagStmt = try prepare(db, tagSQL)
        defer { sqlite3_finalize(tagStmt) }
        while sqlite3_step(tagStmt) == SQLITE_ROW {
            let itemID = sqlite3_column_int64(tagStmt, 0)
            if let name = colText(tagStmt, 1), !name.isEmpty {
                tagsByItem[itemID, default: []].append(name)
            }
        }

        // 6. Load Zotero notes attached to parent items
        var notesByParent: [Int64: [String]] = [:]
        let noteSQL = """
            SELECT n.parentItemID, n.note
            FROM itemNotes n
            LEFT JOIN deletedItems di ON di.itemID = n.itemID
            WHERE di.itemID IS NULL AND n.parentItemID IS NOT NULL AND n.note IS NOT NULL;
            """
        let noteStmt = try prepare(db, noteSQL)
        defer { sqlite3_finalize(noteStmt) }
        while sqlite3_step(noteStmt) == SQLITE_ROW {
            let parentID = sqlite3_column_int64(noteStmt, 0)
            if let html = colText(noteStmt, 1) {
                let plain = Self.stripHTML(html)
                if !plain.isEmpty {
                    notesByParent[parentID, default: []].append(plain)
                }
            }
        }

        // 7. Load Zotero 7 PDF annotations/highlights (parentItemID is the attachment itemID)
        var annotationsByAttachment: [Int64: [String]] = [:]
        let annSQL = """
            SELECT a.parentItemID, a.pageLabel, a.text, a.comment
            FROM itemAnnotations a
            LEFT JOIN deletedItems di ON di.itemID = a.itemID
            WHERE di.itemID IS NULL
            ORDER BY a.parentItemID ASC, a.sortIndex ASC;
            """
        if let annStmt = try? prepare(db, annSQL) {
            defer { sqlite3_finalize(annStmt) }
            while sqlite3_step(annStmt) == SQLITE_ROW {
                let attID = sqlite3_column_int64(annStmt, 0)
                let pageLabel = colText(annStmt, 1)
                let quote = colText(annStmt, 2)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let comment = colText(annStmt, 3)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var parts: [String] = []
                if let pageLabel, !pageLabel.isEmpty { parts.append("[p.\(pageLabel)]") }
                if !quote.isEmpty { parts.append("\"\(quote)\"") }
                if !comment.isEmpty { parts.append("Note: \(comment)") }
                if !parts.isEmpty {
                    annotationsByAttachment[attID, default: []].append(parts.joined(separator: " "))
                }
            }
        }

        // 8. Assemble one LibraryPaper per parent item (or standalone PDF attachment)
        var seenPaperIDs = Set<String>()
        var papers: [LibraryPaper] = []
        papers.reserveCapacity(attachments.count)

        for att in attachments {
            guard let pdfPath = resolveAttachmentPath(rawPath: att.rawPath, attachmentKey: att.attachmentKey) else {
                continue
            }
            let targetID = att.parentItemID ?? att.attachmentItemID
            let parentKey = att.parentItemID.flatMap { itemMeta[$0]?.key }
            let paperID = "zotero:\(parentKey ?? att.attachmentKey)"
            guard seenPaperIDs.insert(paperID).inserted else { continue }

            let fields = fieldsByItem[targetID] ?? fieldsByItem[att.attachmentItemID] ?? [:]
            let fallbackFilename = URL(fileURLWithPath: pdfPath).deletingPathExtension().lastPathComponent
            let title = fields["title"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (title?.isEmpty == false) ? title! : fallbackFilename
            let year = fields["date"].flatMap(Self.extractYear(from:))
            let venue = ["publicationTitle", "conferenceName", "proceedingsTitle", "bookTitle", "repository"]
                .compactMap { fields[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }

            var noteSections: [String] = []
            if let parentID = att.parentItemID, let itemNotes = notesByParent[parentID], !itemNotes.isEmpty {
                noteSections.append(contentsOf: itemNotes)
            }
            if let anns = annotationsByAttachment[att.attachmentItemID], !anns.isEmpty {
                noteSections.append("Zotero Highlights:\n" + anns.prefix(40).joined(separator: "\n"))
            }
            let combinedNotes = noteSections.isEmpty ? nil : noteSections.joined(separator: "\n\n---\n\n")
            let updatedAt = itemMeta[targetID]?.dateModified ?? itemMeta[att.attachmentItemID]?.dateModified ?? Date()

            papers.append(
                LibraryPaper(
                    id: paperID,
                    sourceKind: .zotero,
                    sourceItemKey: parentKey,
                    sourceAttachmentKey: att.attachmentKey,
                    pdfPath: pdfPath,
                    resolvedPDFPath: LibraryPaper.canonicalPath(pdfPath),
                    title: resolvedTitle,
                    authors: authorsByItem[targetID] ?? [],
                    year: year,
                    venue: venue,
                    doi: fields["DOI"],
                    abstractText: fields["abstractNote"],
                    tags: tagsByItem[targetID] ?? [],
                    notes: combinedNotes,
                    updatedAt: updatedAt
                )
            )
        }

        return papers
    }

    private func resolveAttachmentPath(rawPath: String, attachmentKey: String) -> String? {
        if rawPath.hasPrefix("storage:") {
            let relative = String(rawPath.dropFirst("storage:".count))
            return
                zoteroDataDirectory
                .appendingPathComponent("storage", isDirectory: true)
                .appendingPathComponent(attachmentKey, isDirectory: true)
                .appendingPathComponent(relative, isDirectory: false)
                .path
        }
        if rawPath.hasPrefix("/") {
            return rawPath
        }
        if rawPath.hasPrefix("file://"), let url = URL(string: rawPath) {
            return url.path
        }
        return nil
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw PaperLibraryError.sqlExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
            let ptr = sqlite3_column_text(stmt, idx)
        else { return nil }
        return String(cString: ptr)
    }

    private static func extractYear(from rawDate: String) -> String? {
        guard let range = rawDate.range(of: #"(19|20)\d{2}"#, options: .regularExpression) else { return nil }
        return String(rawDate[range])
    }

    private static func stripHTML(_ html: String) -> String {
        html
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"</p>|</div>|</li>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Discovered Zotero data directory candidate containing a readable `zotero.sqlite`.
public struct DetectedZoteroDirectory: Sendable, Equatable {
    public let directoryURL: URL
    public let sqliteURL: URL
    public let source: DiscoverySource

    public enum DiscoverySource: String, Sendable, Equatable {
        case configuredCustom
        case defaultHomeDirectory
        case zoteroProfilePrefs
    }

    public init(directoryURL: URL, sqliteURL: URL, source: DiscoverySource) {
        self.directoryURL = directoryURL
        self.sqliteURL = sqliteURL
        self.source = source
    }
}

/// Non-mutating auto-detector for local Zotero installations, covering both default `~/Zotero`
/// and custom cloud/external folders configured in `Zotero/Profiles/*/prefs.js`.
public enum ZoteroDataDirectoryDetector {
    public static func detect(
        configuredCustomPath: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> DetectedZoteroDirectory? {
        let fm = FileManager.default

        if let custom = configuredCustomPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            !custom.isEmpty
        {
            let expanded = (custom as NSString).expandingTildeInPath
            let dir = URL(fileURLWithPath: expanded, isDirectory: true)
            let sqlite = dir.appendingPathComponent("zotero.sqlite", isDirectory: false)
            if fm.isReadableFile(atPath: sqlite.path) {
                return DetectedZoteroDirectory(
                    directoryURL: dir,
                    sqliteURL: sqlite,
                    source: .configuredCustom
                )
            }
        }

        let defaultDir = homeDirectory.appendingPathComponent("Zotero", isDirectory: true)
        let defaultSQLite = defaultDir.appendingPathComponent("zotero.sqlite", isDirectory: false)
        if fm.isReadableFile(atPath: defaultSQLite.path) {
            return DetectedZoteroDirectory(
                directoryURL: defaultDir,
                sqliteURL: defaultSQLite,
                source: .defaultHomeDirectory
            )
        }

        let profilesRoot =
            homeDirectory
            .appendingPathComponent("Library/Application Support/Zotero/Profiles", isDirectory: true)
        if let profileDir = findDataDirectoryFromProfiles(at: profilesRoot, homeDirectory: homeDirectory) {
            let sqlite = profileDir.appendingPathComponent("zotero.sqlite", isDirectory: false)
            if fm.isReadableFile(atPath: sqlite.path) {
                return DetectedZoteroDirectory(
                    directoryURL: profileDir,
                    sqliteURL: sqlite,
                    source: .zoteroProfilePrefs
                )
            }
        }

        return nil
    }

    /// Scans `Profiles/*/prefs.js` for `user_pref("extensions.zotero.dataDir", "...");`.
    internal static func findDataDirectoryFromProfiles(at profilesRoot: URL, homeDirectory: URL) -> URL? {
        let fm = FileManager.default
        guard
            let entries = try? fm.contentsOfDirectory(
                at: profilesRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return nil
        }

        // Prefer the most recently modified Zotero profile first.
        let sorted = entries.sorted { lhs, rhs in
            let lDate =
                (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let rDate =
                (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            return lDate > rDate
        }

        for profileDir in sorted {
            let prefsURL = profileDir.appendingPathComponent("prefs.js", isDirectory: false)
            guard let content = try? String(contentsOf: prefsURL, encoding: .utf8),
                let rawPath = parseCustomDataDir(fromPrefsJS: content)
            else {
                continue
            }
            let resolvedPath: String
            if rawPath.hasPrefix("~") {
                let suffix = String(rawPath.dropFirst())
                resolvedPath = homeDirectory.path + suffix
            } else {
                resolvedPath = rawPath
            }
            let candidate = URL(fileURLWithPath: resolvedPath, isDirectory: true)
            let sqlite = candidate.appendingPathComponent("zotero.sqlite", isDirectory: false)
            if fm.isReadableFile(atPath: sqlite.path) {
                return candidate
            }
        }
        return nil
    }

    /// Parses `user_pref("extensions.zotero.dataDir", "<path>");` (respecting `useDataDir` when explicitly disabled).
    public static func parseCustomDataDir(fromPrefsJS content: String) -> String? {
        let useDirPattern = #"user_pref\(\s*"extensions\.zotero\.useDataDir"\s*,\s*(true|false)\s*\)\s*;"#
        if let useMatch = content.range(of: useDirPattern, options: .regularExpression) {
            if content[useMatch].contains("false") {
                return nil
            }
        }

        let pattern = #"user_pref\(\s*"extensions\.zotero\.dataDir"\s*,\s*"((?:\\.|[^"\\])*)"\s*\)\s*;"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let nsRange = NSRange(content.startIndex..<content.endIndex, in: content)
        let matches = regex.matches(in: content, range: nsRange)
        // Last declaration wins in Firefox/Zotero prefs.js.
        guard let last = matches.last,
            last.numberOfRanges >= 2,
            let pathRange = Range(last.range(at: 1), in: content)
        else {
            return nil
        }
        let escaped = String(content[pathRange])
        // Decode JSON string escapes (`\\`, `\"`, `\uXXXX`) safely.
        if let jsonData = "\"\(escaped)\"".data(using: .utf8),
            let decoded = try? JSONDecoder().decode(String.self, from: jsonData)
        {
            let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let fallback = escaped.replacingOccurrences(of: "\\\\", with: "\\")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }
}

/// Composite Zotero connector optimized for shippable macOS apps:
/// 1) Fast, zero-lock read-only snapshot of `~/Zotero/zotero.sqlite` (works even when Zotero is closed/App-Napped).
/// 2) Falls back to sequential Zotero Local HTTP API (`localhost:23119`) if `zotero.sqlite` is in a custom location.
public final class ZoteroCompositeSource: PaperLibrarySource, Sendable {
    public let sourceKind: PaperSourceKind = .zotero
    public let sqliteSource: ZoteroSQLiteSnapshotSource
    public let apiSource: ZoteroLocalAPISource

    public init(
        sqliteSource: ZoteroSQLiteSnapshotSource = ZoteroSQLiteSnapshotSource(),
        apiSource: ZoteroLocalAPISource = ZoteroLocalAPISource()
    ) {
        self.sqliteSource = sqliteSource
        self.apiSource = apiSource
    }

    public func isAvailable() async -> Bool {
        if await sqliteSource.isAvailable() { return true }
        return await apiSource.isAvailable()
    }

    public func sync(into store: PaperLibraryStore, force: Bool = false) async throws -> LibrarySyncSummary {
        if await sqliteSource.isAvailable() {
            return try await sqliteSource.sync(into: store, force: force)
        }
        return try await apiSource.sync(into: store, force: force)
    }
}

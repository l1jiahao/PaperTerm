import Darwin
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local SQLite3 (WAL + FTS5 Schema v2) index store owned by `paper_term`.
/// Decouples fast multilingual/symbol search and page-level reading from external library backends.
public final class PaperLibraryStore: @unchecked Sendable {
    public static let currentSchemaVersion: Int = 2

    public let databaseURL: URL

    private let lock = NSLock()
    private var db: OpaquePointer?

    private static let intraWordHyphenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9]-[A-Za-z0-9]"#
    )

    public init(databaseURL: URL? = nil) throws {
        let resolvedURL = databaseURL ?? Self.defaultDatabaseURL()
        self.databaseURL = resolvedURL

        let parentDir = resolvedURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(resolvedURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let reason = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw PaperLibraryError.databaseOpenFailed(reason)
        }
        self.db = handle

        try initializeSchema()
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
        lock.unlock()
    }

    public static func defaultAppSupportDirectory() -> URL {
        let appSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport.appendingPathComponent("PaperTerm", isDirectory: true)
    }

    public static func defaultDatabaseURL(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = env["PAPER_TERM_LIBRARY_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !override.isEmpty
        {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: false)
        }
        return defaultAppSupportDirectory().appendingPathComponent("library.sqlite", isDirectory: false)
    }

    public static func defaultAgentWorkspaceURL() -> URL {
        defaultAppSupportDirectory().appendingPathComponent("workspace", isDirectory: true)
    }

    // MARK: - Schema & PRAGMAs

    private func initializeSchema() throws {
        try lock.withLock {
            try execLocked("PRAGMA journal_mode=WAL;")
            try execLocked("PRAGMA synchronous=NORMAL;")
            try execLocked("PRAGMA busy_timeout=5000;")
            try execLocked("PRAGMA foreign_keys=ON;")
            try execLocked("PRAGMA cache_size=-32000;")
            try execLocked("PRAGMA mmap_size=134217728;")
            try execLocked("PRAGMA temp_store=MEMORY;")
            try execLocked("PRAGMA wal_autocheckpoint=2000;")

            try execLocked(
                """
                CREATE TABLE IF NOT EXISTS papers (
                    id TEXT PRIMARY KEY,
                    source_kind TEXT NOT NULL,
                    source_item_key TEXT,
                    source_attachment_key TEXT,
                    pdf_path TEXT NOT NULL,
                    resolved_pdf_path TEXT NOT NULL,
                    title TEXT NOT NULL,
                    authors_json TEXT NOT NULL,
                    authors_text TEXT NOT NULL,
                    year TEXT,
                    venue TEXT,
                    doi TEXT,
                    abstract_text TEXT,
                    tags_json TEXT NOT NULL,
                    tags_text TEXT NOT NULL,
                    notes TEXT,
                    page_count INTEGER NOT NULL DEFAULT 0,
                    indexed_page_count INTEGER NOT NULL DEFAULT 0,
                    source_version INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_papers_resolved_path ON papers(resolved_pdf_path);
                CREATE INDEX IF NOT EXISTS idx_papers_pdf_path ON papers(pdf_path);
                CREATE INDEX IF NOT EXISTS idx_papers_attachment_key ON papers(source_attachment_key);
                CREATE INDEX IF NOT EXISTS idx_papers_item_key ON papers(source_item_key);
                CREATE INDEX IF NOT EXISTS idx_papers_updated ON papers(updated_at DESC);

                CREATE TABLE IF NOT EXISTS paper_pages (
                    paper_id TEXT NOT NULL,
                    page_number INTEGER NOT NULL,
                    text TEXT NOT NULL,
                    PRIMARY KEY (paper_id, page_number),
                    FOREIGN KEY (paper_id) REFERENCES papers(id) ON DELETE CASCADE
                );

                CREATE VIRTUAL TABLE IF NOT EXISTS papers_fts USING fts5(
                    paper_id UNINDEXED,
                    title,
                    authors,
                    abstract_text,
                    tags,
                    notes,
                    tokenize = 'unicode61'
                );

                CREATE TABLE IF NOT EXISTS paper_outline (
                    paper_id TEXT NOT NULL,
                    order_index INTEGER NOT NULL,
                    level INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    start_page INTEGER NOT NULL,
                    end_page INTEGER NOT NULL,
                    PRIMARY KEY (paper_id, order_index),
                    FOREIGN KEY (paper_id) REFERENCES papers(id) ON DELETE CASCADE
                );

                CREATE INDEX IF NOT EXISTS idx_paper_outline_paper ON paper_outline(paper_id, order_index);

                CREATE TABLE IF NOT EXISTS paper_memory (
                    paper_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    entry_key TEXT NOT NULL,
                    content TEXT NOT NULL,
                    page_number INTEGER,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (paper_id, kind, entry_key),
                    FOREIGN KEY (paper_id) REFERENCES papers(id) ON DELETE CASCADE
                );

                CREATE INDEX IF NOT EXISTS idx_paper_memory_paper ON paper_memory(paper_id, updated_at DESC);

                CREATE TABLE IF NOT EXISTS sync_state (
                    source_kind TEXT PRIMARY KEY,
                    last_version INTEGER NOT NULL DEFAULT 0,
                    last_synced_at REAL NOT NULL DEFAULT 0
                );
                """)

            let currentVersion = try readUserVersionLocked()
            if currentVersion < Self.currentSchemaVersion {
                try migrateToSchemaV2Locked()
            } else {
                try createV2FTSTablesLocked(ifNotExists: true)
            }
        }
    }

    public func schemaVersion() throws -> Int {
        try lock.withLock {
            try readUserVersionLocked()
        }
    }

    /// Runs `PRAGMA optimize;` (recommended after bulk page indexing finishes) to refresh query planner stats.
    public func optimize() throws {
        try lock.withLock {
            try execLocked("PRAGMA optimize;")
        }
    }

    private func readUserVersionLocked() throws -> Int {
        let stmt = try prepareLocked("PRAGMA user_version;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    private func createV2FTSTablesLocked(ifNotExists: Bool) throws {
        let clause = ifNotExists ? "IF NOT EXISTS " : ""
        try execLocked(
            """
            CREATE VIRTUAL TABLE \(clause)paper_pages_fts USING fts5(
                paper_id UNINDEXED,
                page_number UNINDEXED,
                text,
                content='',
                content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2'
            );

            CREATE VIRTUAL TABLE \(clause)paper_pages_trigram USING fts5(
                paper_id UNINDEXED,
                page_number UNINDEXED,
                text,
                content='paper_pages',
                content_rowid='rowid',
                tokenize='trigram'
            );
            """)
    }

    /// Idempotent migration from v0/v1 contentful FTS5 to v2 contentless CJK-spaced `paper_pages_fts`
    /// + external-content `paper_pages_trigram` (halves DB footprint and enables BM25 for 1–2 char CJK).
    private func migrateToSchemaV2Locked() throws {
        try inTransactionLocked {
            try execLocked("DROP TABLE IF EXISTS paper_pages_fts;")
            try execLocked("DROP TABLE IF EXISTS paper_pages_trigram;")
            try createV2FTSTablesLocked(ifNotExists: false)

            let selectStmt = try prepareLocked(
                "SELECT rowid, paper_id, page_number, text FROM paper_pages ORDER BY rowid ASC;"
            )
            let insertFTS = try prepareLocked(
                "INSERT INTO paper_pages_fts (rowid, paper_id, page_number, text) VALUES (?, ?, ?, ?);"
            )
            let insertTrigram = try prepareLocked(
                "INSERT INTO paper_pages_trigram (rowid, paper_id, page_number, text) VALUES (?, ?, ?, ?);"
            )
            defer {
                sqlite3_finalize(selectStmt)
                sqlite3_finalize(insertFTS)
                sqlite3_finalize(insertTrigram)
            }

            while sqlite3_step(selectStmt) == SQLITE_ROW {
                let rowid = sqlite3_column_int64(selectStmt, 0)
                let paperID = Self.columnText(selectStmt, 1) ?? ""
                let pageNum = sqlite3_column_int(selectStmt, 2)
                let text = Self.columnText(selectStmt, 3) ?? ""

                sqlite3_reset(insertFTS)
                sqlite3_clear_bindings(insertFTS)
                sqlite3_bind_int64(insertFTS, 1, rowid)
                bindText(insertFTS, 2, paperID)
                sqlite3_bind_int(insertFTS, 3, pageNum)
                bindText(insertFTS, 4, Self.cjkSpaceNormalize(text))
                try stepDoneLocked(insertFTS)

                sqlite3_reset(insertTrigram)
                sqlite3_clear_bindings(insertTrigram)
                sqlite3_bind_int64(insertTrigram, 1, rowid)
                bindText(insertTrigram, 2, paperID)
                sqlite3_bind_int(insertTrigram, 3, pageNum)
                bindText(insertTrigram, 4, text)
                try stepDoneLocked(insertTrigram)
            }

            try execLocked(
                """
                UPDATE papers
                SET indexed_page_count = (SELECT COUNT(*) FROM paper_pages WHERE paper_id = papers.id);
                """
            )
            try execLocked("PRAGMA user_version = \(Self.currentSchemaVersion);")
        }
    }

    internal enum V2QuerySQL {
        static let candidateTrigram = """
            SELECT p.page_number
            FROM paper_pages_trigram
            CROSS JOIN paper_pages p ON p.rowid = paper_pages_trigram.rowid
            WHERE p.paper_id = ?
              AND paper_pages_trigram MATCH ?;
            """

        static let candidateFTS = """
            SELECT p.page_number
            FROM paper_pages_fts
            CROSS JOIN paper_pages p ON p.rowid = paper_pages_fts.rowid
            WHERE p.paper_id = ?
              AND paper_pages_fts MATCH ?;
            """

        static let perPaperFTS = """
            SELECT p.page_number, p.text, bm25(paper_pages_fts) AS score
            FROM paper_pages_fts
            CROSS JOIN paper_pages p ON p.rowid = paper_pages_fts.rowid
            WHERE p.paper_id = ?
              AND p.page_number BETWEEN ? AND ?
              AND paper_pages_fts MATCH ?
            ORDER BY score ASC, p.page_number ASC
            LIMIT ?;
            """

        static func perPaperTrigram(shortLikeCount: Int) -> String {
            var sql = """
                SELECT p.page_number, p.text, bm25(paper_pages_trigram) AS score
                FROM paper_pages_trigram
                CROSS JOIN paper_pages p ON p.rowid = paper_pages_trigram.rowid
                WHERE p.paper_id = ?
                  AND p.page_number BETWEEN ? AND ?
                  AND paper_pages_trigram MATCH ?
                """
            for _ in 0..<shortLikeCount {
                sql += #" AND p.text LIKE ? ESCAPE '\'"#
            }
            sql += " ORDER BY score ASC, p.page_number ASC LIMIT ?;"
            return sql
        }

        static var crossLibraryFTS: String {
            """
            SELECT \(PaperLibraryStore.prefixedPaperColumns("p")),
                   pp.page_number,
                   pp.text,
                   bm25(paper_pages_fts) AS score
            FROM paper_pages_fts
            CROSS JOIN paper_pages pp ON pp.rowid = paper_pages_fts.rowid
            JOIN papers p ON p.id = pp.paper_id
            WHERE paper_pages_fts MATCH ?
            ORDER BY score ASC
            LIMIT ?;
            """
        }

        static func crossLibraryTrigram(shortLikeCount: Int) -> String {
            var sql = """
                SELECT \(PaperLibraryStore.prefixedPaperColumns("p")),
                       pp.page_number,
                       pp.text,
                       bm25(paper_pages_trigram) AS score
                FROM paper_pages_trigram
                CROSS JOIN paper_pages pp ON pp.rowid = paper_pages_trigram.rowid
                JOIN papers p ON p.id = pp.paper_id
                WHERE paper_pages_trigram MATCH ?
                """
            for _ in 0..<shortLikeCount {
                sql += #" AND pp.text LIKE ? ESCAPE '\'"#
            }
            sql += " ORDER BY score ASC LIMIT ?;"
            return sql
        }
    }

    internal enum QueryPlanBinding {
        case text(String)
        case int(Int32)
    }

    internal func explainQueryPlan(_ sql: String, bindings: [QueryPlanBinding] = []) throws -> [String] {
        try lock.withLock {
            let stmt = try prepareLocked("EXPLAIN QUERY PLAN \(sql)")
            defer { sqlite3_finalize(stmt) }
            for (idx, binding) in bindings.enumerated() {
                let param = Int32(idx + 1)
                switch binding {
                case .text(let value):
                    bindText(stmt, param, value)
                case .int(let value):
                    sqlite3_bind_int(stmt, param, value)
                }
            }
            var details: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let detail = Self.columnText(stmt, 3) {
                    details.append(detail)
                }
            }
            return details
        }
    }

    // MARK: - CJK Normalization

    /// Collapses CJK-to-CJK single line breaks (preserving paragraph breaks) and inserts spaces around
    /// every CJK Unified Ideograph (`U+3400..U+4DBF`, `U+4E00..U+9FFF`, `U+F900..U+FAFF`).
    /// Keeps Latin words and digits intact so `Transformer块` and `Transformer 块` index identically.
    public static func cjkSpaceNormalize(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count + scalars.count / 2)

        var i = 0
        let count = scalars.count
        while i < count {
            let s = scalars[i]
            if s == "\r" || s == "\n" {
                let step = (s == "\r" && i + 1 < count && scalars[i + 1] == "\n") ? 2 : 1
                let nextIdx = i + step
                let prevIsNewline = (i > 0) && (scalars[i - 1] == "\n" || scalars[i - 1] == "\r")
                let nextIsNewline = (nextIdx < count) && (scalars[nextIdx] == "\n" || scalars[nextIdx] == "\r")
                if !prevIsNewline && !nextIsNewline,
                    let prevOut = lastNonSpaceScalar(in: out),
                    isCJKUnifiedIdeograph(prevOut),
                    nextIdx < count,
                    isCJKUnifiedIdeograph(scalars[nextIdx])
                {
                    // Single line wrap between two CJK characters: collapse newline; spacing below separates ideographs.
                    i = nextIdx
                    continue
                }
                out.append("\n")
                i = nextIdx
                continue
            }

            if isCJKUnifiedIdeograph(s) {
                if let prev = out.last, !prev.properties.isWhitespace {
                    out.append(" ")
                }
                out.append(s)
                if i + 1 < count {
                    let next = scalars[i + 1]
                    if !next.properties.isWhitespace {
                        out.append(" ")
                    }
                }
            } else if s == " " {
                if out.last != " " {
                    out.append(" ")
                }
            } else {
                out.append(s)
            }
            i += 1
        }
        return String(out)
    }

    private static func lastNonSpaceScalar(in view: String.UnicodeScalarView) -> Unicode.Scalar? {
        var idx = view.endIndex
        while idx > view.startIndex {
            idx = view.index(before: idx)
            let s = view[idx]
            if s != " " && s != "\t" {
                return s
            }
        }
        return nil
    }

    @inline(__always)
    private static func isCJKUnifiedIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    // MARK: - Writes

    public func upsertPapers(_ papers: [LibraryPaper]) throws {
        guard !papers.isEmpty else { return }
        try lock.withLock {
            try inTransactionLocked {
                let upsertSQL = """
                    INSERT INTO papers (
                        id, source_kind, source_item_key, source_attachment_key,
                        pdf_path, resolved_pdf_path, title, authors_json, authors_text,
                        year, venue, doi, abstract_text, tags_json, tags_text, notes,
                        page_count, indexed_page_count, source_version, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        source_kind = excluded.source_kind,
                        source_item_key = COALESCE(excluded.source_item_key, papers.source_item_key),
                        source_attachment_key = COALESCE(excluded.source_attachment_key, papers.source_attachment_key),
                        pdf_path = excluded.pdf_path,
                        resolved_pdf_path = excluded.resolved_pdf_path,
                        title = excluded.title,
                        authors_json = excluded.authors_json,
                        authors_text = excluded.authors_text,
                        year = excluded.year,
                        venue = excluded.venue,
                        doi = excluded.doi,
                        abstract_text = excluded.abstract_text,
                        tags_json = excluded.tags_json,
                        tags_text = excluded.tags_text,
                        notes = excluded.notes,
                        page_count = CASE WHEN excluded.page_count > 0 THEN excluded.page_count ELSE papers.page_count END,
                        indexed_page_count = CASE WHEN excluded.indexed_page_count > papers.indexed_page_count THEN excluded.indexed_page_count ELSE papers.indexed_page_count END,
                        source_version = excluded.source_version,
                        updated_at = excluded.updated_at;
                    """
                let existingFTSSQL = """
                    SELECT title, authors_text, COALESCE(abstract_text, ''), tags_text, COALESCE(notes, '')
                    FROM papers WHERE id = ? LIMIT 1;
                    """
                let deleteFTSSQL = "DELETE FROM papers_fts WHERE paper_id = ?;"
                let insertFTSSQL = """
                    INSERT INTO papers_fts (paper_id, title, authors, abstract_text, tags, notes)
                    VALUES (?, ?, ?, ?, ?, ?);
                    """

                let findLocalDupSQL = """
                    SELECT id, page_count, indexed_page_count FROM papers
                    WHERE id != ? AND source_kind = 'localFile' AND resolved_pdf_path = ?
                    LIMIT 1;
                    """
                let migratePagesSQL = "UPDATE OR IGNORE paper_pages SET paper_id = ? WHERE paper_id = ?;"
                let selectLeftoverPagesSQL =
                    "SELECT rowid, page_number, text FROM paper_pages WHERE paper_id = ?;"
                let deletePageFTSSQL =
                    "INSERT INTO paper_pages_fts(paper_pages_fts, rowid, paper_id, page_number, text) VALUES('delete', ?, ?, ?, ?);"
                let deletePageTrigramSQL =
                    "INSERT INTO paper_pages_trigram(paper_pages_trigram, rowid, paper_id, page_number, text) VALUES('delete', ?, ?, ?, ?);"
                let syncMigratedCountSQL =
                    "UPDATE papers SET indexed_page_count = (SELECT COUNT(*) FROM paper_pages WHERE paper_id = ?) WHERE id = ?;"
                let migrateOutlineSQL = "UPDATE OR IGNORE paper_outline SET paper_id = ? WHERE paper_id = ?;"
                let migrateMemorySQL = "UPDATE OR IGNORE paper_memory SET paper_id = ? WHERE paper_id = ?;"
                let deleteDupPaperSQL = "DELETE FROM papers WHERE id = ?;"
                let deleteDupFTSSQL = "DELETE FROM papers_fts WHERE paper_id = ?;"

                let existingFTSStmt = try prepareLocked(existingFTSSQL)
                let upsertStmt = try prepareLocked(upsertSQL)
                let deleteFTSStmt = try prepareLocked(deleteFTSSQL)
                let insertFTSStmt = try prepareLocked(insertFTSSQL)
                let findLocalDupStmt = try prepareLocked(findLocalDupSQL)
                let migratePagesStmt = try prepareLocked(migratePagesSQL)
                let selectLeftoverPagesStmt = try prepareLocked(selectLeftoverPagesSQL)
                let deletePageFTSStmt = try prepareLocked(deletePageFTSSQL)
                let deletePageTrigramStmt = try prepareLocked(deletePageTrigramSQL)
                let syncMigratedCountStmt = try prepareLocked(syncMigratedCountSQL)
                let migrateOutlineStmt = try prepareLocked(migrateOutlineSQL)
                let migrateMemoryStmt = try prepareLocked(migrateMemorySQL)
                let deleteDupPaperStmt = try prepareLocked(deleteDupPaperSQL)
                let deleteDupFTSStmt = try prepareLocked(deleteDupFTSSQL)
                defer {
                    sqlite3_finalize(existingFTSStmt)
                    sqlite3_finalize(upsertStmt)
                    sqlite3_finalize(deleteFTSStmt)
                    sqlite3_finalize(insertFTSStmt)
                    sqlite3_finalize(findLocalDupStmt)
                    sqlite3_finalize(migratePagesStmt)
                    sqlite3_finalize(selectLeftoverPagesStmt)
                    sqlite3_finalize(deletePageFTSStmt)
                    sqlite3_finalize(deletePageTrigramStmt)
                    sqlite3_finalize(syncMigratedCountStmt)
                    sqlite3_finalize(migrateOutlineStmt)
                    sqlite3_finalize(migrateMemoryStmt)
                    sqlite3_finalize(deleteDupPaperStmt)
                    sqlite3_finalize(deleteDupFTSStmt)
                }

                let encoder = JSONEncoder()
                for paper in papers {
                    var inheritedPageCount = paper.pageCount
                    var inheritedIndexedCount = paper.indexedPageCount
                    var duplicateLocalID: String?

                    let authorsJSON = (try? String(decoding: encoder.encode(paper.authors), as: UTF8.self)) ?? "[]"
                    let authorsText = paper.authors.joined(separator: ", ")
                    let tagsJSON = (try? String(decoding: encoder.encode(paper.tags), as: UTF8.self)) ?? "[]"
                    let tagsText = paper.tags.joined(separator: ", ")
                    let normalizedAbstract = paper.abstractText ?? ""
                    let normalizedNotes = paper.notes ?? ""

                    sqlite3_reset(existingFTSStmt)
                    sqlite3_clear_bindings(existingFTSStmt)
                    bindText(existingFTSStmt, 1, paper.id)
                    let existedBefore: Bool
                    let ftsUnchanged: Bool
                    if sqlite3_step(existingFTSStmt) == SQLITE_ROW {
                        existedBefore = true
                        let oldTitle = Self.columnText(existingFTSStmt, 0) ?? ""
                        let oldAuthors = Self.columnText(existingFTSStmt, 1) ?? ""
                        let oldAbstract = Self.columnText(existingFTSStmt, 2) ?? ""
                        let oldTags = Self.columnText(existingFTSStmt, 3) ?? ""
                        let oldNotes = Self.columnText(existingFTSStmt, 4) ?? ""
                        ftsUnchanged =
                            oldTitle == paper.title
                            && oldAuthors == authorsText
                            && oldAbstract == normalizedAbstract
                            && oldTags == tagsText
                            && oldNotes == normalizedNotes
                    } else {
                        existedBefore = false
                        ftsUnchanged = false
                    }

                    if paper.sourceKind != .localFile {
                        sqlite3_reset(findLocalDupStmt)
                        sqlite3_clear_bindings(findLocalDupStmt)
                        bindText(findLocalDupStmt, 1, paper.id)
                        bindText(findLocalDupStmt, 2, paper.resolvedPDFPath)
                        if sqlite3_step(findLocalDupStmt) == SQLITE_ROW {
                            duplicateLocalID = Self.columnText(findLocalDupStmt, 0)
                            inheritedPageCount = max(inheritedPageCount, Int(sqlite3_column_int(findLocalDupStmt, 1)))
                            inheritedIndexedCount = max(
                                inheritedIndexedCount, Int(sqlite3_column_int(findLocalDupStmt, 2)))
                        }
                    }

                    sqlite3_reset(upsertStmt)
                    sqlite3_clear_bindings(upsertStmt)
                    bindText(upsertStmt, 1, paper.id)
                    bindText(upsertStmt, 2, paper.sourceKind.rawValue)
                    bindOptionalText(upsertStmt, 3, paper.sourceItemKey)
                    bindOptionalText(upsertStmt, 4, paper.sourceAttachmentKey)
                    bindText(upsertStmt, 5, paper.pdfPath)
                    bindText(upsertStmt, 6, paper.resolvedPDFPath)
                    bindText(upsertStmt, 7, paper.title)
                    bindText(upsertStmt, 8, authorsJSON)
                    bindText(upsertStmt, 9, authorsText)
                    bindOptionalText(upsertStmt, 10, paper.year)
                    bindOptionalText(upsertStmt, 11, paper.venue)
                    bindOptionalText(upsertStmt, 12, paper.doi)
                    bindOptionalText(upsertStmt, 13, paper.abstractText)
                    bindText(upsertStmt, 14, tagsJSON)
                    bindText(upsertStmt, 15, tagsText)
                    bindOptionalText(upsertStmt, 16, paper.notes)
                    sqlite3_bind_int(upsertStmt, 17, Int32(inheritedPageCount))
                    sqlite3_bind_int(upsertStmt, 18, Int32(inheritedIndexedCount))
                    sqlite3_bind_int(upsertStmt, 19, Int32(paper.sourceVersion))
                    sqlite3_bind_double(upsertStmt, 20, paper.updatedAt.timeIntervalSince1970)
                    try stepDoneLocked(upsertStmt)

                    if let oldLocalID = duplicateLocalID {
                        // Rowids stay identical in paper_pages, so v2 contentless/external FTS5 stays aligned automatically.
                        sqlite3_reset(migratePagesStmt)
                        sqlite3_clear_bindings(migratePagesStmt)
                        bindText(migratePagesStmt, 1, paper.id)
                        bindText(migratePagesStmt, 2, oldLocalID)
                        try stepDoneLocked(migratePagesStmt)

                        // Clean FTS5 entries for any colliding duplicate rows left under oldLocalID before CASCADE delete.
                        sqlite3_reset(selectLeftoverPagesStmt)
                        sqlite3_clear_bindings(selectLeftoverPagesStmt)
                        bindText(selectLeftoverPagesStmt, 1, oldLocalID)
                        while sqlite3_step(selectLeftoverPagesStmt) == SQLITE_ROW {
                            let rowid = sqlite3_column_int64(selectLeftoverPagesStmt, 0)
                            let pNum = sqlite3_column_int(selectLeftoverPagesStmt, 1)
                            let text = Self.columnText(selectLeftoverPagesStmt, 2) ?? ""

                            sqlite3_reset(deletePageFTSStmt)
                            sqlite3_clear_bindings(deletePageFTSStmt)
                            sqlite3_bind_int64(deletePageFTSStmt, 1, rowid)
                            bindText(deletePageFTSStmt, 2, oldLocalID)
                            sqlite3_bind_int(deletePageFTSStmt, 3, pNum)
                            bindText(deletePageFTSStmt, 4, Self.cjkSpaceNormalize(text))
                            try stepDoneLocked(deletePageFTSStmt)

                            sqlite3_reset(deletePageTrigramStmt)
                            sqlite3_clear_bindings(deletePageTrigramStmt)
                            sqlite3_bind_int64(deletePageTrigramStmt, 1, rowid)
                            bindText(deletePageTrigramStmt, 2, oldLocalID)
                            sqlite3_bind_int(deletePageTrigramStmt, 3, pNum)
                            bindText(deletePageTrigramStmt, 4, text)
                            try stepDoneLocked(deletePageTrigramStmt)
                        }

                        sqlite3_reset(migrateOutlineStmt)
                        sqlite3_clear_bindings(migrateOutlineStmt)
                        bindText(migrateOutlineStmt, 1, paper.id)
                        bindText(migrateOutlineStmt, 2, oldLocalID)
                        try stepDoneLocked(migrateOutlineStmt)

                        sqlite3_reset(migrateMemoryStmt)
                        sqlite3_clear_bindings(migrateMemoryStmt)
                        bindText(migrateMemoryStmt, 1, paper.id)
                        bindText(migrateMemoryStmt, 2, oldLocalID)
                        try stepDoneLocked(migrateMemoryStmt)

                        sqlite3_reset(deleteDupFTSStmt)
                        sqlite3_clear_bindings(deleteDupFTSStmt)
                        bindText(deleteDupFTSStmt, 1, oldLocalID)
                        try stepDoneLocked(deleteDupFTSStmt)

                        sqlite3_reset(deleteDupPaperStmt)
                        sqlite3_clear_bindings(deleteDupPaperStmt)
                        bindText(deleteDupPaperStmt, 1, oldLocalID)
                        try stepDoneLocked(deleteDupPaperStmt)

                        sqlite3_reset(syncMigratedCountStmt)
                        sqlite3_clear_bindings(syncMigratedCountStmt)
                        bindText(syncMigratedCountStmt, 1, paper.id)
                        bindText(syncMigratedCountStmt, 2, paper.id)
                        try stepDoneLocked(syncMigratedCountStmt)
                    }

                    if !ftsUnchanged {
                        if existedBefore {
                            sqlite3_reset(deleteFTSStmt)
                            sqlite3_clear_bindings(deleteFTSStmt)
                            bindText(deleteFTSStmt, 1, paper.id)
                            try stepDoneLocked(deleteFTSStmt)
                        }

                        sqlite3_reset(insertFTSStmt)
                        sqlite3_clear_bindings(insertFTSStmt)
                        bindText(insertFTSStmt, 1, paper.id)
                        bindText(insertFTSStmt, 2, paper.title)
                        bindText(insertFTSStmt, 3, authorsText)
                        bindText(insertFTSStmt, 4, normalizedAbstract)
                        bindText(insertFTSStmt, 5, tagsText)
                        bindText(insertFTSStmt, 6, normalizedNotes)
                        try stepDoneLocked(insertFTSStmt)
                    }
                }
            }
        }
    }

    /// Replaces the page-level full-text index for a paper (contentless CJK-spaced unicode61 + external trigram).
    public func replacePages(paperID: String, pages: [PaperPageChunk], totalPageCount: Int? = nil) throws {
        try lock.withLock {
            try inTransactionLocked {
                let selectOld = try prepareLocked(
                    "SELECT rowid, page_number, text FROM paper_pages WHERE paper_id = ?;"
                )
                let deleteFTS = try prepareLocked(
                    "INSERT INTO paper_pages_fts(paper_pages_fts, rowid, paper_id, page_number, text) VALUES('delete', ?, ?, ?, ?);"
                )
                let deleteTrigram = try prepareLocked(
                    "INSERT INTO paper_pages_trigram(paper_pages_trigram, rowid, paper_id, page_number, text) VALUES('delete', ?, ?, ?, ?);"
                )
                let deletePages = try prepareLocked("DELETE FROM paper_pages WHERE paper_id = ?;")
                let insertPage = try prepareLocked(
                    "INSERT INTO paper_pages (paper_id, page_number, text) VALUES (?, ?, ?);"
                )
                let insertFTS = try prepareLocked(
                    "INSERT INTO paper_pages_fts (rowid, paper_id, page_number, text) VALUES (?, ?, ?, ?);"
                )
                let insertTrigram = try prepareLocked(
                    "INSERT INTO paper_pages_trigram (rowid, paper_id, page_number, text) VALUES (?, ?, ?, ?);"
                )
                let updateCounts = try prepareLocked(
                    """
                    UPDATE papers
                    SET page_count = CASE WHEN ? > 0 THEN ? ELSE page_count END,
                        indexed_page_count = ?
                    WHERE id = ?;
                    """)
                defer {
                    sqlite3_finalize(selectOld)
                    sqlite3_finalize(deleteFTS)
                    sqlite3_finalize(deleteTrigram)
                    sqlite3_finalize(deletePages)
                    sqlite3_finalize(insertPage)
                    sqlite3_finalize(insertFTS)
                    sqlite3_finalize(insertTrigram)
                    sqlite3_finalize(updateCounts)
                }

                bindText(selectOld, 1, paperID)
                while sqlite3_step(selectOld) == SQLITE_ROW {
                    let rowid = sqlite3_column_int64(selectOld, 0)
                    let pNum = sqlite3_column_int(selectOld, 1)
                    let text = Self.columnText(selectOld, 2) ?? ""

                    sqlite3_reset(deleteFTS)
                    sqlite3_clear_bindings(deleteFTS)
                    sqlite3_bind_int64(deleteFTS, 1, rowid)
                    bindText(deleteFTS, 2, paperID)
                    sqlite3_bind_int(deleteFTS, 3, pNum)
                    bindText(deleteFTS, 4, Self.cjkSpaceNormalize(text))
                    try stepDoneLocked(deleteFTS)

                    sqlite3_reset(deleteTrigram)
                    sqlite3_clear_bindings(deleteTrigram)
                    sqlite3_bind_int64(deleteTrigram, 1, rowid)
                    bindText(deleteTrigram, 2, paperID)
                    sqlite3_bind_int(deleteTrigram, 3, pNum)
                    bindText(deleteTrigram, 4, text)
                    try stepDoneLocked(deleteTrigram)
                }

                bindText(deletePages, 1, paperID)
                try stepDoneLocked(deletePages)

                for page in pages {
                    let pNum = Int32(page.pageNumber)
                    sqlite3_reset(insertPage)
                    sqlite3_clear_bindings(insertPage)
                    bindText(insertPage, 1, paperID)
                    sqlite3_bind_int(insertPage, 2, pNum)
                    bindText(insertPage, 3, page.text)
                    try stepDoneLocked(insertPage)

                    guard let db else { throw PaperLibraryError.databaseOpenFailed("Database closed") }
                    let rowid = sqlite3_last_insert_rowid(db)

                    sqlite3_reset(insertFTS)
                    sqlite3_clear_bindings(insertFTS)
                    sqlite3_bind_int64(insertFTS, 1, rowid)
                    bindText(insertFTS, 2, paperID)
                    sqlite3_bind_int(insertFTS, 3, pNum)
                    bindText(insertFTS, 4, Self.cjkSpaceNormalize(page.text))
                    try stepDoneLocked(insertFTS)

                    sqlite3_reset(insertTrigram)
                    sqlite3_clear_bindings(insertTrigram)
                    sqlite3_bind_int64(insertTrigram, 1, rowid)
                    bindText(insertTrigram, 2, paperID)
                    sqlite3_bind_int(insertTrigram, 3, pNum)
                    bindText(insertTrigram, 4, page.text)
                    try stepDoneLocked(insertTrigram)
                }

                let resolvedTotal = totalPageCount ?? pages.count
                sqlite3_bind_int(updateCounts, 1, Int32(resolvedTotal))
                sqlite3_bind_int(updateCounts, 2, Int32(resolvedTotal))
                sqlite3_bind_int(updateCounts, 3, Int32(pages.count))
                bindText(updateCounts, 4, paperID)
                try stepDoneLocked(updateCounts)
            }
        }
    }

    /// Incrementally upserts a batch of pages so priority pages around the reader's viewport are searchable in <15ms.
    /// Pass `insertOnly: true` for known-unindexed pages to use `INSERT OR IGNORE` + zero FTS5 `DELETE` scans
    /// and incremental `indexed_page_count` maintenance (no per-batch `SELECT COUNT(*)`).
    public func upsertPagesBatch(
        paperID: String,
        pages: [PaperPageChunk],
        totalPageCount: Int? = nil,
        insertOnly: Bool = false
    ) throws {
        guard !pages.isEmpty else { return }
        try lock.withLock {
            try inTransactionLocked {
                let insertFTS = try prepareLocked(
                    "INSERT INTO paper_pages_fts (rowid, paper_id, page_number, text) VALUES (?, ?, ?, ?);"
                )
                let insertTrigram = try prepareLocked(
                    "INSERT INTO paper_pages_trigram (rowid, paper_id, page_number, text) VALUES (?, ?, ?, ?);"
                )
                let updateCounts = try prepareLocked(
                    """
                    UPDATE papers
                    SET page_count = CASE WHEN ? > 0 THEN ? ELSE page_count END,
                        indexed_page_count = indexed_page_count + ?
                    WHERE id = ?;
                    """)
                defer {
                    sqlite3_finalize(insertFTS)
                    sqlite3_finalize(insertTrigram)
                    sqlite3_finalize(updateCounts)
                }

                var newlyInsertedCount = 0

                if insertOnly {
                    let insertIgnorePage = try prepareLocked(
                        "INSERT OR IGNORE INTO paper_pages (paper_id, page_number, text) VALUES (?, ?, ?);"
                    )
                    defer { sqlite3_finalize(insertIgnorePage) }

                    for page in pages {
                        let pNum = Int32(page.pageNumber)
                        sqlite3_reset(insertIgnorePage)
                        sqlite3_clear_bindings(insertIgnorePage)
                        bindText(insertIgnorePage, 1, paperID)
                        sqlite3_bind_int(insertIgnorePage, 2, pNum)
                        bindText(insertIgnorePage, 3, page.text)
                        try stepDoneLocked(insertIgnorePage)

                        guard let db, sqlite3_changes(db) > 0 else { continue }
                        let rowid = sqlite3_last_insert_rowid(db)
                        newlyInsertedCount += 1

                        sqlite3_reset(insertFTS)
                        sqlite3_clear_bindings(insertFTS)
                        sqlite3_bind_int64(insertFTS, 1, rowid)
                        bindText(insertFTS, 2, paperID)
                        sqlite3_bind_int(insertFTS, 3, pNum)
                        bindText(insertFTS, 4, Self.cjkSpaceNormalize(page.text))
                        try stepDoneLocked(insertFTS)

                        sqlite3_reset(insertTrigram)
                        sqlite3_clear_bindings(insertTrigram)
                        sqlite3_bind_int64(insertTrigram, 1, rowid)
                        bindText(insertTrigram, 2, paperID)
                        sqlite3_bind_int(insertTrigram, 3, pNum)
                        bindText(insertTrigram, 4, page.text)
                        try stepDoneLocked(insertTrigram)
                    }
                } else {
                    let selectExistingPage = try prepareLocked(
                        "SELECT rowid, text FROM paper_pages WHERE paper_id = ? AND page_number = ? LIMIT 1;"
                    )
                    let insertPage = try prepareLocked(
                        "INSERT INTO paper_pages (paper_id, page_number, text) VALUES (?, ?, ?);"
                    )
                    let updatePage = try prepareLocked(
                        "UPDATE paper_pages SET text = ? WHERE rowid = ?;"
                    )
                    let deleteFTS = try prepareLocked(
                        "INSERT INTO paper_pages_fts(paper_pages_fts, rowid, paper_id, page_number, text) VALUES('delete', ?, ?, ?, ?);"
                    )
                    let deleteTrigram = try prepareLocked(
                        "INSERT INTO paper_pages_trigram(paper_pages_trigram, rowid, paper_id, page_number, text) VALUES('delete', ?, ?, ?, ?);"
                    )
                    defer {
                        sqlite3_finalize(selectExistingPage)
                        sqlite3_finalize(insertPage)
                        sqlite3_finalize(updatePage)
                        sqlite3_finalize(deleteFTS)
                        sqlite3_finalize(deleteTrigram)
                    }

                    for page in pages {
                        let pNum = Int32(page.pageNumber)
                        sqlite3_reset(selectExistingPage)
                        sqlite3_clear_bindings(selectExistingPage)
                        bindText(selectExistingPage, 1, paperID)
                        sqlite3_bind_int(selectExistingPage, 2, pNum)

                        let targetRowid: Int64
                        if sqlite3_step(selectExistingPage) == SQLITE_ROW {
                            let oldRowid = sqlite3_column_int64(selectExistingPage, 0)
                            let oldText = Self.columnText(selectExistingPage, 1) ?? ""
                            if oldText == page.text {
                                continue
                            }

                            // Remove old FTS5 postings BEFORE updating paper_pages (required for external/contentless FTS5).
                            sqlite3_reset(deleteFTS)
                            sqlite3_clear_bindings(deleteFTS)
                            sqlite3_bind_int64(deleteFTS, 1, oldRowid)
                            bindText(deleteFTS, 2, paperID)
                            sqlite3_bind_int(deleteFTS, 3, pNum)
                            bindText(deleteFTS, 4, Self.cjkSpaceNormalize(oldText))
                            try stepDoneLocked(deleteFTS)

                            sqlite3_reset(deleteTrigram)
                            sqlite3_clear_bindings(deleteTrigram)
                            sqlite3_bind_int64(deleteTrigram, 1, oldRowid)
                            bindText(deleteTrigram, 2, paperID)
                            sqlite3_bind_int(deleteTrigram, 3, pNum)
                            bindText(deleteTrigram, 4, oldText)
                            try stepDoneLocked(deleteTrigram)

                            sqlite3_reset(updatePage)
                            sqlite3_clear_bindings(updatePage)
                            bindText(updatePage, 1, page.text)
                            sqlite3_bind_int64(updatePage, 2, oldRowid)
                            try stepDoneLocked(updatePage)
                            targetRowid = oldRowid
                        } else {
                            sqlite3_reset(insertPage)
                            sqlite3_clear_bindings(insertPage)
                            bindText(insertPage, 1, paperID)
                            sqlite3_bind_int(insertPage, 2, pNum)
                            bindText(insertPage, 3, page.text)
                            try stepDoneLocked(insertPage)

                            guard let db else { throw PaperLibraryError.databaseOpenFailed("Database closed") }
                            targetRowid = sqlite3_last_insert_rowid(db)
                            newlyInsertedCount += 1
                        }

                        sqlite3_reset(insertFTS)
                        sqlite3_clear_bindings(insertFTS)
                        sqlite3_bind_int64(insertFTS, 1, targetRowid)
                        bindText(insertFTS, 2, paperID)
                        sqlite3_bind_int(insertFTS, 3, pNum)
                        bindText(insertFTS, 4, Self.cjkSpaceNormalize(page.text))
                        try stepDoneLocked(insertFTS)

                        sqlite3_reset(insertTrigram)
                        sqlite3_clear_bindings(insertTrigram)
                        sqlite3_bind_int64(insertTrigram, 1, targetRowid)
                        bindText(insertTrigram, 2, paperID)
                        sqlite3_bind_int(insertTrigram, 3, pNum)
                        bindText(insertTrigram, 4, page.text)
                        try stepDoneLocked(insertTrigram)
                    }
                }

                let resolvedTotal = totalPageCount ?? 0
                if resolvedTotal > 0 || newlyInsertedCount > 0 {
                    sqlite3_bind_int(updateCounts, 1, Int32(resolvedTotal))
                    sqlite3_bind_int(updateCounts, 2, Int32(resolvedTotal))
                    sqlite3_bind_int(updateCounts, 3, Int32(newlyInsertedCount))
                    bindText(updateCounts, 4, paperID)
                    try stepDoneLocked(updateCounts)
                }
            }
        }
    }

    public func indexedPageNumbers(paperID: String) throws -> Set<Int> {
        try lock.withLock {
            let stmt = try prepareLocked("SELECT page_number FROM paper_pages WHERE paper_id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, paperID)
            var set = Set<Int>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                set.insert(Int(sqlite3_column_int(stmt, 0)))
            }
            return set
        }
    }

    public func indexedPageCount(paperID: String) throws -> Int {
        try lock.withLock {
            let stmt = try prepareLocked("SELECT COUNT(*) FROM paper_pages WHERE paper_id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, paperID)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int(stmt, 0))
            }
            return 0
        }
    }

    // MARK: - Hierarchical Outline (PageIndex Tree)

    public func replaceOutline(paperID: String, nodes: [PaperOutlineNode]) throws {
        try lock.withLock {
            try inTransactionLocked {
                let deleteStmt = try prepareLocked("DELETE FROM paper_outline WHERE paper_id = ?;")
                let insertStmt = try prepareLocked(
                    """
                    INSERT INTO paper_outline (paper_id, order_index, level, title, start_page, end_page)
                    VALUES (?, ?, ?, ?, ?, ?);
                    """)
                defer {
                    sqlite3_finalize(deleteStmt)
                    sqlite3_finalize(insertStmt)
                }

                bindText(deleteStmt, 1, paperID)
                try stepDoneLocked(deleteStmt)

                for (idx, node) in nodes.enumerated() {
                    sqlite3_reset(insertStmt)
                    sqlite3_clear_bindings(insertStmt)
                    bindText(insertStmt, 1, paperID)
                    sqlite3_bind_int(insertStmt, 2, Int32(idx))
                    sqlite3_bind_int(insertStmt, 3, Int32(node.level))
                    bindText(insertStmt, 4, node.title)
                    sqlite3_bind_int(insertStmt, 5, Int32(node.startPage))
                    sqlite3_bind_int(insertStmt, 6, Int32(node.endPage))
                    try stepDoneLocked(insertStmt)
                }
            }
        }
    }

    public func outlineNodes(paperID: String) throws -> [PaperOutlineNode] {
        try lock.withLock {
            let stmt = try prepareLocked(
                """
                SELECT order_index, level, title, start_page, end_page
                FROM paper_outline
                WHERE paper_id = ?
                ORDER BY order_index ASC;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, paperID)
            var nodes: [PaperOutlineNode] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                nodes.append(
                    PaperOutlineNode(
                        orderIndex: Int(sqlite3_column_int(stmt, 0)),
                        level: Int(sqlite3_column_int(stmt, 1)),
                        title: Self.columnText(stmt, 2) ?? "",
                        startPage: Int(sqlite3_column_int(stmt, 3)),
                        endPage: Int(sqlite3_column_int(stmt, 4))
                    )
                )
            }
            return nodes
        }
    }

    /// Resolves the nested chapter/section breadcrumb containing a 1-based page number.
    public func sectionContext(paperID: String, pageNumber: Int) throws -> PaperSectionContext? {
        let nodes = try outlineNodes(paperID: paperID)
        return Self.resolveSectionContext(from: nodes, pageNumber: pageNumber)
    }

    public static func resolveSectionContext(
        from nodes: [PaperOutlineNode],
        pageNumber: Int
    ) -> PaperSectionContext? {
        guard !nodes.isEmpty else { return nil }
        let matching = nodes.filter { $0.startPage <= pageNumber && pageNumber <= $0.endPage }
        guard !matching.isEmpty else { return nil }
        var byLevel: [Int: PaperOutlineNode] = [:]
        for node in matching {
            byLevel[node.level] = node
        }
        let sorted = byLevel.keys.sorted().compactMap { byLevel[$0] }
        guard let deepest = sorted.last else { return nil }
        return PaperSectionContext(
            path: sorted.map(\.title),
            startPage: deepest.startPage,
            endPage: deepest.endPage
        )
    }

    // MARK: - Per-Paper Reading Memory (Glossary / Summaries / Notes)

    public func upsertMemory(_ entry: PaperMemoryEntry) throws {
        try lock.withLock {
            let stmt = try prepareLocked(
                """
                INSERT INTO paper_memory (paper_id, kind, entry_key, content, page_number, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(paper_id, kind, entry_key) DO UPDATE SET
                    content = excluded.content,
                    page_number = excluded.page_number,
                    updated_at = excluded.updated_at;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.paperID)
            bindText(stmt, 2, entry.kind.rawValue)
            bindText(stmt, 3, entry.key)
            bindText(stmt, 4, entry.content)
            if let pageNumber = entry.pageNumber {
                sqlite3_bind_int(stmt, 5, Int32(pageNumber))
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            sqlite3_bind_double(stmt, 6, entry.updatedAt.timeIntervalSince1970)
            try stepDoneLocked(stmt)
        }
    }

    public func readMemory(paperID: String, kind: PaperMemoryKind? = nil) throws -> [PaperMemoryEntry] {
        try lock.withLock {
            let sql: String
            if kind != nil {
                sql = """
                    SELECT paper_id, kind, entry_key, content, page_number, updated_at
                    FROM paper_memory
                    WHERE paper_id = ? AND kind = ?
                    ORDER BY updated_at DESC;
                    """
            } else {
                sql = """
                    SELECT paper_id, kind, entry_key, content, page_number, updated_at
                    FROM paper_memory
                    WHERE paper_id = ?
                    ORDER BY kind ASC, updated_at DESC;
                    """
            }
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, paperID)
            if let kind {
                bindText(stmt, 2, kind.rawValue)
            }
            var entries: [PaperMemoryEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let pID = Self.columnText(stmt, 0) ?? paperID
                let rawKind = Self.columnText(stmt, 1) ?? "note"
                let key = Self.columnText(stmt, 2) ?? ""
                let content = Self.columnText(stmt, 3) ?? ""
                let pageNum: Int? =
                    sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 4))
                let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                entries.append(
                    PaperMemoryEntry(
                        paperID: pID,
                        kind: PaperMemoryKind(rawValue: rawKind) ?? .note,
                        key: key,
                        content: content,
                        pageNumber: pageNum,
                        updatedAt: updatedAt
                    )
                )
            }
            return entries
        }
    }

    public func deleteMemory(paperID: String, kind: PaperMemoryKind, key: String) throws {
        try lock.withLock {
            let stmt = try prepareLocked(
                "DELETE FROM paper_memory WHERE paper_id = ? AND kind = ? AND entry_key = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, paperID)
            bindText(stmt, 2, kind.rawValue)
            bindText(stmt, 3, key)
            try stepDoneLocked(stmt)
        }
    }

    public func updateSyncState(sourceKind: PaperSourceKind, version: Int, syncedAt: Date = Date()) throws {
        try lock.withLock {
            let stmt = try prepareLocked(
                """
                INSERT INTO sync_state (source_kind, last_version, last_synced_at)
                VALUES (?, ?, ?)
                ON CONFLICT(source_kind) DO UPDATE SET
                    last_version = excluded.last_version,
                    last_synced_at = excluded.last_synced_at;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sourceKind.rawValue)
            sqlite3_bind_int(stmt, 2, Int32(version))
            sqlite3_bind_double(stmt, 3, syncedAt.timeIntervalSince1970)
            try stepDoneLocked(stmt)
        }
    }

    public func lastSyncedVersion(for sourceKind: PaperSourceKind) throws -> Int? {
        try lock.withLock {
            let stmt = try prepareLocked("SELECT last_version FROM sync_state WHERE source_kind = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sourceKind.rawValue)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int(stmt, 0))
            }
            return nil
        }
    }

    // MARK: - Queries

    /// Resolves a local PDF file URL against synced external library records, handling symlinked Zotero storage directories.
    public func findPaper(forPDFURL url: URL) throws -> LibraryPaper? {
        let rawPath = url.path
        let canonical = LibraryPaper.canonicalPath(rawPath)
        let attachmentKey =
            LibraryPaper.extractZoteroAttachmentKey(from: rawPath)
            ?? LibraryPaper.extractZoteroAttachmentKey(from: canonical)

        return try lock.withLock {
            let sql = """
                SELECT \(Self.paperColumns) FROM papers
                WHERE resolved_pdf_path = ? OR pdf_path = ? OR (? IS NOT NULL AND source_attachment_key = ?)
                LIMIT 1;
                """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, canonical)
            bindText(stmt, 2, rawPath)
            bindOptionalText(stmt, 3, attachmentKey)
            bindOptionalText(stmt, 4, attachmentKey)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return Self.decodePaper(from: stmt)
            }
            return nil
        }
    }

    public func findPaper(byID id: String) throws -> LibraryPaper? {
        try lock.withLock {
            let stmt = try prepareLocked("SELECT \(Self.paperColumns) FROM papers WHERE id = ? LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            return sqlite3_step(stmt) == SQLITE_ROW ? Self.decodePaper(from: stmt) : nil
        }
    }

    public func findPaper(bySourceKey key: String) throws -> LibraryPaper? {
        try lock.withLock {
            let stmt = try prepareLocked(
                """
                SELECT \(Self.paperColumns) FROM papers
                WHERE source_item_key = ? OR source_attachment_key = ?
                LIMIT 1;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            bindText(stmt, 2, key)
            return sqlite3_step(stmt) == SQLITE_ROW ? Self.decodePaper(from: stmt) : nil
        }
    }

    public func recentPapers(limit: Int = 100) throws -> [LibraryPaper] {
        try lock.withLock {
            let stmt = try prepareLocked("SELECT \(Self.paperColumns) FROM papers ORDER BY updated_at DESC LIMIT ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            var results: [LibraryPaper] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(Self.decodePaper(from: stmt))
            }
            return results
        }
    }

    public func readPages(paperID: String, startPage: Int, endPage: Int) throws -> [PaperPageChunk] {
        let lo = max(1, min(startPage, endPage))
        let hi = max(lo, max(startPage, endPage))
        return try lock.withLock {
            let stmt = try prepareLocked(
                """
                SELECT page_number, text FROM paper_pages
                WHERE paper_id = ? AND page_number BETWEEN ? AND ?
                ORDER BY page_number ASC;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, paperID)
            sqlite3_bind_int(stmt, 2, Int32(lo))
            sqlite3_bind_int(stmt, 3, Int32(hi))
            var chunks: [PaperPageChunk] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let pageNum = Int(sqlite3_column_int(stmt, 0))
                let text = Self.columnText(stmt, 1) ?? ""
                chunks.append(PaperPageChunk(pageNumber: pageNum, text: text))
            }
            return chunks
        }
    }

    // MARK: - Hybrid CJK / Symbol / English Search (Schema v2)

    /// Searches pages inside a paper with optional chapter/page-range scoping, CJK-spaced BM25 FTS5,
    /// symbol/hyphen trigram search, scored LIKE fallback, OR backfill, and rich 180–240 char snippets.
    public func searchPages(
        paperID: String,
        query: String,
        startPage: Int? = nil,
        endPage: Int? = nil,
        limit: Int = 12
    ) throws -> [PageSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let maxResults = max(1, limit)
        let lo = max(1, startPage ?? 1)
        let hi = max(lo, endPage ?? Int(Int32.max))

        let rawTokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        let highlightTerms = Self.buildHighlightTerms(rawTokens)
        let hasCJK = Self.containsCJK(trimmed)
        let hasLatinWord = rawTokens.contains { tok in
            tok.unicodeScalars.contains { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        }
        let hasSymbol = Self.containsSpecialSymbolOrHyphen(trimmed)
        let isCitationQuery = Self.isCitationOrAuthorQuery(trimmed)
        let backfillThreshold = min(maxResults, 3)
        // Backfill relaxed OR when strict AND returned 0 hits, OR when a bilingual (Latin+CJK) or >=3-token query
        // returned fewer than backfillThreshold hits (avoids polluting precise 2-term AND queries like "梯度下降 熵").
        let allowPartialBackfill = (hasCJK && hasLatinWord) || rawTokens.count >= 3

        return try lock.withLock {
            var hits: [PageSearchResult] = []
            var seenPages = Set<Int>()

            func appendUnique(_ candidates: [PageSearchResult], rankOffset: Double = 0) {
                for cand in candidates {
                    guard hits.count < maxResults else { break }
                    if seenPages.insert(cand.pageNumber).inserted {
                        hits.append(
                            PageSearchResult(
                                pageNumber: cand.pageNumber,
                                snippet: cand.snippet,
                                rank: cand.rank + rankOffset
                            )
                        )
                    }
                }
            }

            if hasSymbol {
                // 1. Symbol / hyphen queries (O(n log n), C++, CD-1, Q-Learning, B+树, Red-Black Tree 红黑树):
                // Query external-content trigram first so symbols/hyphens are preserved verbatim.
                let isParenthesizedExpr = trimmed.contains("(") || trimmed.contains(")")
                if trimmed.count >= 3 && (rawTokens.count == 1 || isParenthesizedExpr) {
                    // For mixed symbol+CJK single tokens like "B+树", match both "B+树" and XeLaTeX-spaced "B+ 树" in one query.
                    let scriptParts = Self.splitScriptAndSymbolTokens([trimmed])
                    let exactExpr: String
                    if rawTokens.count == 1 && scriptParts.count >= 2 {
                        let spacedVariant = scriptParts.joined(separator: " ")
                        if spacedVariant != trimmed && spacedVariant.count >= 3 {
                            exactExpr = "\(Self.quoteFTSToken(trimmed)) OR \(Self.quoteFTSToken(spacedVariant))"
                        } else {
                            exactExpr = Self.quoteFTSToken(trimmed)
                        }
                    } else {
                        exactExpr = Self.quoteFTSToken(trimmed)
                    }
                    let exactTri = try queryTrigramPagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        matchExpr: exactExpr,
                        shortLikeTokens: [],
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(exactTri)
                }

                let trigramTokens = rawTokens.filter { $0.count >= 3 }
                let shortTokens = rawTokens.filter { $0.count < 3 }
                let shouldRunMultiTokenTri =
                    !trigramTokens.isEmpty && rawTokens.count > 1 && !(isParenthesizedExpr && !hits.isEmpty)
                if hits.count < maxResults && shouldRunMultiTokenTri {
                    let andExpr = trigramTokens.map(Self.quoteFTSToken).joined(separator: " AND ")
                    let multiTri = try queryTrigramPagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        matchExpr: andExpr,
                        shortLikeTokens: shortTokens,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(multiTri)
                }

                // Backfill mixed symbol+CJK queries (e.g. "B+树" when PDF has "B+ 树", or "Red-Black Tree 红黑树")
                if hits.count < backfillThreshold && hasCJK {
                    let scriptTokens = Self.splitScriptAndSymbolTokens(rawTokens)
                    if scriptTokens.count >= 2 && scriptTokens != rawTokens {
                        let scoredSplit = try scoredLikePagesLocked(
                            paperID: paperID,
                            lo: lo,
                            hi: hi,
                            tokens: scriptTokens,
                            requireAll: true,
                            highlightTerms: highlightTerms,
                            isCitationQuery: isCitationQuery,
                            limit: maxResults
                        )
                        appendUnique(scoredSplit, rankOffset: hits.isEmpty ? 0 : 100.0)
                    }
                    // Also allow CJK-only FTS backfill on genuinely bilingual queries (strictly ranked below full AND hits)
                    let hasPureNonCJKToken = rawTokens.contains { !Self.containsCJK($0) }
                    let cjkOnlyPhrases = rawTokens.filter(Self.containsCJK).compactMap(Self.buildCJKPhraseToken)
                    if (hits.isEmpty || (allowPartialBackfill && hasPureNonCJKToken && hits.count < backfillThreshold))
                        && !cjkOnlyPhrases.isEmpty
                    {
                        let cjkOr = try queryCJKFTSPagesLocked(
                            paperID: paperID,
                            lo: lo,
                            hi: hi,
                            matchExpr: cjkOnlyPhrases.joined(separator: " OR "),
                            highlightTerms: highlightTerms,
                            isCitationQuery: isCitationQuery,
                            limit: maxResults
                        )
                        appendUnique(cjkOr, rankOffset: 1000.0)
                    }
                }

                // Relaxed OR trigram backfill if multi-token AND returned empty (or < backfillThreshold for bilingual/3+ token non-formula queries)
                if (hits.isEmpty || (allowPartialBackfill && !isParenthesizedExpr && hits.count < backfillThreshold))
                    && trigramTokens.count > 1
                {
                    let orExpr = trigramTokens.map(Self.quoteFTSToken).joined(separator: " OR ")
                    let orTri = try queryTrigramPagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        matchExpr: orExpr,
                        shortLikeTokens: [],
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(orTri, rankOffset: 1000.0)
                }

                // Scored LIKE fallback (for short symbols like "B+" or "->")
                if hits.isEmpty {
                    let scoredLike = try scoredLikePagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        tokens: rawTokens,
                        requireAll: true,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(scoredLike)
                }

                // Final FTS alphanumeric fallback for formula expressions with non-adjacent parens (e.g. "softmax(Q K^T)")
                if hits.isEmpty, let ftsExpr = Self.buildCJKOrLatinFTSQuery(trimmed, isCJK: hasCJK, operatorJoin: "AND")
                {
                    let ftsHits = try queryCJKFTSPagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        matchExpr: ftsExpr,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(ftsHits, rankOffset: 2000.0)
                }
            } else if hasCJK {
                // 2. CJK and mixed Latin+CJK queries (1–2 char terms like "栈"/"卷积"/"页表" AND "Transformer块"):
                // Query contentless CJK-char-spaced `paper_pages_fts` with exact phrase MATCH + true BM25!
                let phrases = rawTokens.compactMap(Self.buildCJKPhraseToken)
                if !phrases.isEmpty {
                    let andExpr = phrases.joined(separator: " AND ")
                    let andHits = try queryCJKFTSPagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        matchExpr: andExpr,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(andHits)

                    if (hits.isEmpty || (allowPartialBackfill && hits.count < backfillThreshold)) && phrases.count > 1 {
                        let orExpr = phrases.joined(separator: " OR ")
                        let orHits = try queryCJKFTSPagesLocked(
                            paperID: paperID,
                            lo: lo,
                            hi: hi,
                            matchExpr: orExpr,
                            highlightTerms: highlightTerms,
                            isCitationQuery: isCitationQuery,
                            limit: maxResults
                        )
                        appendUnique(orHits, rankOffset: 1000.0)
                    }
                }

                if hits.isEmpty {
                    let likeHits = try scoredLikePagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        tokens: rawTokens,
                        requireAll: true,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(likeHits)
                }
            } else {
                // 3. Pure Latin/English alphanumeric queries
                if let andExpr = Self.buildFTSQuery(trimmed) {
                    let andHits = try queryCJKFTSPagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        matchExpr: andExpr,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(andHits)

                    if (hits.isEmpty || (allowPartialBackfill && hits.count < backfillThreshold))
                        && rawTokens.count > 1,
                        let orExpr = Self.buildFTSOrQuery(trimmed)
                    {
                        let orHits = try queryCJKFTSPagesLocked(
                            paperID: paperID,
                            lo: lo,
                            hi: hi,
                            matchExpr: orExpr,
                            highlightTerms: highlightTerms,
                            isCitationQuery: isCitationQuery,
                            limit: maxResults
                        )
                        appendUnique(orHits, rankOffset: 1000.0)
                    }
                }

                if hits.isEmpty {
                    let likeHits = try scoredLikePagesLocked(
                        paperID: paperID,
                        lo: lo,
                        hi: hi,
                        tokens: rawTokens,
                        requireAll: true,
                        highlightTerms: highlightTerms,
                        isCitationQuery: isCitationQuery,
                        limit: maxResults
                    )
                    appendUnique(likeHits)
                }
            }

            return hits
        }
    }

    /// Returns an uncapped, sorted list of 1-based candidate page numbers whose text may contain
    /// `query` as a literal/case-insensitive substring (for in-PDF `⌘F` search), or `nil` when
    /// the caller should fall back to a full MuPDF scan (e.g. 1–2 char non-ASCII non-CJK queries
    /// where SQLite's ASCII-only `LIKE` case-folding is insufficient).
    public func candidatePagesForSubstring(paperID: String, query: String) throws -> [Int]? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let hasCJK = Self.containsCJK(trimmed)
        let hasUnifiedHan = trimmed.unicodeScalars.contains(where: Self.isCJKUnifiedIdeograph)

        return try lock.withLock {
            var pages = Set<Int>()

            if trimmed.count >= 3 {
                // 1. Uncapped exact-substring trigram lookup (FTS5-driven via CROSS JOIN).
                // For mixed symbol/Latin + CJK single tokens (e.g. "B+树"), also include space-separated "B+ 树".
                let scriptParts = Self.splitScriptAndSymbolTokens([trimmed])
                let triMatchExpr: String
                if !trimmed.contains(where: \.isWhitespace), scriptParts.count >= 2 {
                    let spaced = scriptParts.joined(separator: " ")
                    if spaced != trimmed && spaced.count >= 3 {
                        triMatchExpr = "\(Self.quoteFTSToken(trimmed)) OR \(Self.quoteFTSToken(spaced))"
                    } else {
                        triMatchExpr = Self.quoteFTSToken(trimmed)
                    }
                } else {
                    triMatchExpr = Self.quoteFTSToken(trimmed)
                }

                let triStmt = try prepareLocked(Self.V2QuerySQL.candidateTrigram)
                defer { sqlite3_finalize(triStmt) }
                bindText(triStmt, 1, paperID)
                bindText(triStmt, 2, triMatchExpr)
                while sqlite3_step(triStmt) == SQLITE_ROW {
                    pages.insert(Int(sqlite3_column_int(triStmt, 0)))
                }

                // 2. Union with CJK-spaced FTS5 when CJK is present so line-wrapped CJK ("反\n向传播")
                // and XeLaTeX-spaced mixed terms ("Transformer 块") are never missed.
                if hasCJK {
                    let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
                    let phrases = tokens.compactMap(Self.buildCJKPhraseToken)
                    if !phrases.isEmpty {
                        let ftsStmt = try prepareLocked(Self.V2QuerySQL.candidateFTS)
                        defer { sqlite3_finalize(ftsStmt) }
                        bindText(ftsStmt, 1, paperID)
                        bindText(ftsStmt, 2, phrases.joined(separator: " AND "))
                        while sqlite3_step(ftsStmt) == SQLITE_ROW {
                            pages.insert(Int(sqlite3_column_int(ftsStmt, 0)))
                        }
                    }
                }
                return pages.sorted()
            }

            // Short queries (< 3 chars):
            if hasCJK {
                if hasUnifiedHan, let phrase = Self.buildCJKPhraseToken(trimmed) {
                    let ftsStmt = try prepareLocked(Self.V2QuerySQL.candidateFTS)
                    defer { sqlite3_finalize(ftsStmt) }
                    bindText(ftsStmt, 1, paperID)
                    bindText(ftsStmt, 2, phrase)
                    while sqlite3_step(ftsStmt) == SQLITE_ROW {
                        pages.insert(Int(sqlite3_column_int(ftsStmt, 0)))
                    }
                    return pages.sorted()
                }

                let likeStmt = try prepareLocked(
                    """
                    SELECT page_number
                    FROM paper_pages
                    WHERE paper_id = ?
                      AND text LIKE ? ESCAPE '\\'
                    ORDER BY page_number ASC;
                    """)
                defer { sqlite3_finalize(likeStmt) }
                bindText(likeStmt, 1, paperID)
                bindText(likeStmt, 2, "%\(Self.escapeLikePattern(trimmed))%")
                while sqlite3_step(likeStmt) == SQLITE_ROW {
                    pages.insert(Int(sqlite3_column_int(likeStmt, 0)))
                }
                return pages.sorted()
            }

            if trimmed.unicodeScalars.allSatisfy(\.isASCII) {
                let likeStmt = try prepareLocked(
                    """
                    SELECT page_number
                    FROM paper_pages
                    WHERE paper_id = ?
                      AND text LIKE ? ESCAPE '\\'
                    ORDER BY page_number ASC;
                    """)
                defer { sqlite3_finalize(likeStmt) }
                bindText(likeStmt, 1, paperID)
                bindText(likeStmt, 2, "%\(Self.escapeLikePattern(trimmed))%")
                while sqlite3_step(likeStmt) == SQLITE_ROW {
                    pages.insert(Int(sqlite3_column_int(likeStmt, 0)))
                }
                return pages.sorted()
            }

            // 1–2 char non-ASCII, non-CJK (e.g. Greek "α" or accented "é"): fall back to full MuPDF scan.
            return nil
        }
    }

    private func queryCJKFTSPagesLocked(
        paperID: String,
        lo: Int,
        hi: Int,
        matchExpr: String,
        highlightTerms: [String],
        isCitationQuery: Bool,
        limit: Int
    ) throws -> [PageSearchResult] {
        let clampedLimit = max(1, limit)
        let fetchLimit = max(clampedLimit, min(max(clampedLimit * 3, 24), 64))
        let stmt = try prepareLocked(Self.V2QuerySQL.perPaperFTS)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, paperID)
        sqlite3_bind_int(stmt, 2, Int32(lo))
        sqlite3_bind_int(stmt, 3, Int32(hi))
        bindText(stmt, 4, matchExpr)
        sqlite3_bind_int(stmt, 5, Int32(fetchLimit))

        var candidates: [(pageNumber: Int, text: String, score: Double)] = []
        let preparedTerms = Self.prepareSearchTerms(highlightTerms)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pNum = Int(sqlite3_column_int(stmt, 0))
            let text = Self.columnText(stmt, 1) ?? ""
            let bm25Score = sqlite3_column_double(stmt, 2)
            let reranked = Self.applyTextbookTFRerank(
                bm25Score: bm25Score,
                text: text,
                preparedTerms: preparedTerms,
                isCitationQuery: isCitationQuery
            )
            candidates.append((pNum, text, reranked))
        }
        candidates.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.pageNumber < $1.pageNumber
        }
        return candidates.prefix(max(1, limit)).map { item in
            PageSearchResult(
                pageNumber: item.pageNumber,
                snippet: Self.extractRichSnippet(in: item.text, terms: highlightTerms),
                rank: item.score
            )
        }
    }

    private func queryTrigramPagesLocked(
        paperID: String,
        lo: Int,
        hi: Int,
        matchExpr: String,
        shortLikeTokens: [String],
        highlightTerms: [String],
        isCitationQuery: Bool,
        limit: Int
    ) throws -> [PageSearchResult] {
        let sql = Self.V2QuerySQL.perPaperTrigram(shortLikeCount: shortLikeTokens.count)

        let clampedLimit = max(1, limit)
        let fetchLimit = max(clampedLimit, min(max(clampedLimit * 3, 24), 64))
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        var bindIdx: Int32 = 1
        bindText(stmt, bindIdx, paperID)
        bindIdx += 1
        sqlite3_bind_int(stmt, bindIdx, Int32(lo))
        bindIdx += 1
        sqlite3_bind_int(stmt, bindIdx, Int32(hi))
        bindIdx += 1
        bindText(stmt, bindIdx, matchExpr)
        bindIdx += 1
        for tok in shortLikeTokens {
            bindText(stmt, bindIdx, "%\(Self.escapeLikePattern(tok))%")
            bindIdx += 1
        }
        sqlite3_bind_int(stmt, bindIdx, Int32(fetchLimit))

        var candidates: [(pageNumber: Int, text: String, score: Double)] = []
        let preparedTerms = Self.prepareSearchTerms(highlightTerms)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pNum = Int(sqlite3_column_int(stmt, 0))
            let text = Self.columnText(stmt, 1) ?? ""
            let bm25Score = sqlite3_column_double(stmt, 2)
            let reranked = Self.applyTextbookTFRerank(
                bm25Score: bm25Score,
                text: text,
                preparedTerms: preparedTerms,
                isCitationQuery: isCitationQuery
            )
            candidates.append((pNum, text, reranked))
        }
        candidates.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.pageNumber < $1.pageNumber
        }
        return candidates.prefix(max(1, limit)).map { item in
            PageSearchResult(
                pageNumber: item.pageNumber,
                snippet: Self.extractRichSnippet(in: item.text, terms: highlightTerms),
                rank: item.score
            )
        }
    }

    /// Scored `LIKE ... ESCAPE '\'` fallback ranked by log term frequency + top-200-char heading boost + token coverage.
    /// Never returns unranked `ORDER BY page_number ASC` hits that starve mid/late chapters.
    private func scoredLikePagesLocked(
        paperID: String,
        lo: Int,
        hi: Int,
        tokens: [String],
        requireAll: Bool,
        highlightTerms: [String],
        isCitationQuery: Bool,
        limit: Int
    ) throws -> [PageSearchResult] {
        let nonEmpty = tokens.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        let joinOp = requireAll ? " AND " : " OR "
        let whereClauses = nonEmpty.map { _ in #"text LIKE ? ESCAPE '\'"# }.joined(separator: joinOp)
        let stmt = try prepareLocked(
            """
            SELECT page_number, text
            FROM paper_pages
            WHERE paper_id = ?
              AND page_number BETWEEN ? AND ?
              AND (\(whereClauses));
            """)
        defer { sqlite3_finalize(stmt) }
        var bindIdx: Int32 = 1
        bindText(stmt, bindIdx, paperID)
        bindIdx += 1
        sqlite3_bind_int(stmt, bindIdx, Int32(lo))
        bindIdx += 1
        sqlite3_bind_int(stmt, bindIdx, Int32(hi))
        bindIdx += 1
        for tok in nonEmpty {
            bindText(stmt, bindIdx, "%\(Self.escapeLikePattern(tok))%")
            bindIdx += 1
        }

        var scored: [(pageNumber: Int, text: String, rank: Double)] = []
        let preparedTokens = Self.prepareSearchTerms(nonEmpty)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pNum = Int(sqlite3_column_int(stmt, 0))
            let text = Self.columnText(stmt, 1) ?? ""
            let rank = Self.computeLikeRelevanceRank(
                text: text,
                preparedTokens: preparedTokens,
                isCitationQuery: isCitationQuery
            )
            scored.append((pNum, text, rank))
        }
        scored.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return $0.pageNumber < $1.pageNumber
        }
        return scored.prefix(max(1, limit)).map { item in
            PageSearchResult(
                pageNumber: item.pageNumber,
                snippet: Self.extractRichSnippet(in: item.text, terms: highlightTerms),
                rank: item.rank
            )
        }
    }

    private struct PreparedSearchTerm {
        let raw: String
        let lowerUTF8: [UInt8]
        let useUnicodeFallback: Bool
    }

    private static func prepareSearchTerms(_ terms: [String]) -> [PreparedSearchTerm] {
        terms.compactMap { term in
            guard !term.isEmpty else { return nil }
            let needsUnicode = needsUnicodeCaseFold(term)
            return PreparedSearchTerm(
                raw: term,
                lowerUTF8: needsUnicode ? [] : asciiLowercasedUTF8(term),
                useUnicodeFallback: needsUnicode
            )
        }
    }

    /// Returns `true` only for non-ASCII cased scripts (e.g. accented Latin, Greek, Cyrillic).
    /// Pure ASCII + CJK + digits + math symbols stay on the SIMD `memchr`/`memcmp` UTF-8 fast path.
    @inline(__always)
    private static func needsUnicodeCaseFold(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0080...0x02FF).contains(v) || (0x0370...0x052F).contains(v) {
                return true
            }
        }
        return false
    }

    private static func asciiLowercasedUTF8(_ string: String) -> [UInt8] {
        var bytes = Array(string.utf8)
        for i in bytes.indices {
            let b = bytes[i]
            if b >= 65 && b <= 90 {
                bytes[i] = b | 0x20
            }
        }
        return bytes
    }

    private static func findOccurrenceUTF8(
        needle: [UInt8],
        in haystack: [UInt8],
        from startOffset: Int
    ) -> Int? {
        let nLen = needle.count
        let hLen = haystack.count
        guard nLen > 0, startOffset >= 0, hLen >= startOffset + nLen else { return nil }
        let first = needle[0]
        let lastStart = hLen - nLen
        return haystack.withUnsafeBufferPointer { hBuf -> Int? in
            needle.withUnsafeBufferPointer { nBuf -> Int? in
                guard let hBase = hBuf.baseAddress, let nBase = nBuf.baseAddress else { return nil }
                var i = startOffset
                while i <= lastStart {
                    guard let hitPtr = memchr(hBase + i, Int32(first), lastStart - i + 1) else {
                        return nil
                    }
                    let pos = hBase.distance(to: UnsafePointer(hitPtr.assumingMemoryBound(to: UInt8.self)))
                    if nLen == 1 || memcmp(hBase + pos + 1, nBase + 1, nLen - 1) == 0 {
                        return pos
                    }
                    i = pos + 1
                }
                return nil
            }
        }
    }

    private static func countOccurrencesUTF8(
        needle: [UInt8],
        in haystack: [UInt8],
        maxCount: Int
    ) -> (count: Int, firstOffset: Int?) {
        let nLen = needle.count
        guard nLen > 0, haystack.count >= nLen else { return (0, nil) }
        var count = 0
        var firstOffset: Int?
        var offset = 0
        while count < maxCount, let pos = findOccurrenceUTF8(needle: needle, in: haystack, from: offset) {
            if firstOffset == nil { firstOffset = pos }
            count += 1
            offset = pos + nLen
        }
        return (count, firstOffset)
    }

    /// Returns the UTF-8 byte offset corresponding to `maxChars` Unicode scalar positions.
    private static func utf8ByteLimit(in bytes: [UInt8], maxChars: Int) -> Int {
        var chars = 0
        for i in bytes.indices {
            if (bytes[i] & 0xC0) != 0x80 {
                if chars >= maxChars { return i }
                chars += 1
            }
        }
        return bytes.count
    }

    private static func utf8ScalarCount(_ bytes: [UInt8]) -> Int {
        var count = 0
        for b in bytes where (b & 0xC0) != 0x80 {
            count += 1
        }
        return count
    }

    private enum StructuralPageKind {
        case normal
        case tableOfContents
        case backIndex
        case bibliography
    }

    // Pre-encoded UTF-8 byte needles for zero-allocation structural page detection (~2µs/page).
    private static let tocDot4Bytes = Array("....".utf8)
    private static let tocSpacedDotBytes = Array(". . .".utf8)
    private static let tocEllipsis2Bytes = Array("……".utf8)
    private static let zhToCBytes = Array("目录".utf8)
    private static let zhSpacedToCBytes = Array("目 录".utf8)
    private static let enContentsBytes = Array("contents".utf8)
    private static let enTableOfContentsBytes = Array("table of contents".utf8)
    private static let zhIndexBytes = Array("索引".utf8)
    private static let zhSpacedIndexBytes = Array("索 引".utf8)
    private static let zhTermIndexBytes = Array("术语索引".utf8)
    private static let enIndexBytes = Array("index".utf8)
    private static let enSubjectIndexBytes = Array("subject index".utf8)
    private static let zhBibBytes = Array("参考文献".utf8)
    private static let enRefBytes = Array("references".utf8)
    private static let enBibBytes = Array("bibliography".utf8)
    private static let enWorksCitedBytes = Array("works cited".utf8)

    private static let bibVenueNeedles: [[UInt8]] = [
        Array("proceedings of".utf8),
        Array("international conference".utf8),
        Array("arxiv preprint".utf8),
        Array("transactions on".utf8),
        Array("journal of".utf8),
        Array("advances in neural".utf8),
        Array("mit press".utf8),
        Array("springer".utf8),
    ]
    private static let paren19Bytes: [UInt8] = [0x28, 0x31, 0x39]  // "(19"
    private static let paren20Bytes: [UInt8] = [0x28, 0x32, 0x30]  // "(20"

    /// Detects whether a query explicitly asks for a citation, author, or publication year,
    /// in which case bibliography/references pages should NOT be demoted.
    private static func isCitationOrAuthorQuery(_ query: String) -> Bool {
        let lower = query.lowercased()
        let citationKeywords = [
            "et al", "arxiv", "doi", "references", "reference", "bibliography", "citation",
            "参考文献", "文献", "论文", "作者", "引用", "出处",
        ]
        if citationKeywords.contains(where: { lower.contains($0) }) {
            return true
        }
        // Check for a 4-digit publication year (19xx / 20xx) or bracket citation "[12]".
        let bytes = Array(lower.utf8)
        let n = bytes.count
        var i = 0
        while i < n {
            let b = bytes[i]
            // 4-digit year 1900..2099 bounded by non-digits
            if i + 3 < n && ((b == 0x31 && bytes[i + 1] == 0x39) || (b == 0x32 && bytes[i + 1] == 0x30))
                && isASCIIDigit(bytes[i + 2]) && isASCIIDigit(bytes[i + 3])
            {
                let beforeOK = (i == 0) || !isASCIIDigit(bytes[i - 1])
                let afterOK = (i + 4 >= n) || !isASCIIDigit(bytes[i + 4])
                if beforeOK && afterOK { return true }
            }
            // Bracket citation [1]..[9999]
            if b == 0x5B {  // '['
                var j = i + 1
                var digits = 0
                while j < n && isASCIIDigit(bytes[j]) && digits < 4 {
                    j += 1
                    digits += 1
                }
                if digits >= 1 && j < n && bytes[j] == 0x5D {  // ']'
                    return true
                }
            }
            i += 1
        }
        // Author initial query like "Watkins C J" or "A. Vaswani" (>=2 tokens with a single-letter initial).
        let tokens = query.split(whereSeparator: \.isWhitespace)
        if tokens.count >= 2 {
            var hasInitial = false
            var hasCapitalizedWord = false
            for tok in tokens {
                if tok.count == 1, let ch = tok.first, ch.isASCII && ch.isUppercase {
                    hasInitial = true
                } else if tok.count == 2, tok.hasSuffix("."), let ch = tok.first, ch.isASCII && ch.isUppercase {
                    hasInitial = true
                } else if tok.count >= 3, let ch = tok.first, ch.isASCII && ch.isUppercase,
                    tok.dropFirst().allSatisfy({ $0.isASCII && $0.isLowercase })
                {
                    hasCapitalizedWord = true
                }
            }
            if hasInitial && hasCapitalizedWord { return true }
        }
        return false
    }

    @inline(__always)
    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    private static func sliceHasPrefix(_ bytes: [UInt8], start: Int, end: Int, prefix: [UInt8]) -> Bool {
        let len = prefix.count
        guard end - start >= len else { return false }
        for k in 0..<len where bytes[start + k] != prefix[k] {
            return false
        }
        return true
    }

    @inline(__always)
    private static func sliceEquals(_ bytes: [UInt8], start: Int, end: Int, target: [UInt8]) -> Bool {
        end - start == target.count && sliceHasPrefix(bytes, start: start, end: end, prefix: target)
    }

    @inline(__always)
    private static func sliceContains(_ bytes: [UInt8], start: Int, end: Int, needle: [UInt8]) -> Bool {
        let nLen = needle.count
        guard nLen > 0, end - start >= nLen else { return false }
        let first = needle[0]
        let lastStart = end - nLen
        var i = start
        while i <= lastStart {
            if bytes[i] == first {
                var match = true
                var k = 1
                while k < nLen {
                    if bytes[i + k] != needle[k] {
                        match = false
                        break
                    }
                    k += 1
                }
                if match { return true }
            }
            i += 1
        }
        return false
    }

    /// Matches a standalone structural heading line (exact match, or keyword + optional leading/trailing
    /// page number / roman numeral / delimiter like "索引 580", "目录 IX", "580 索引", "参考文献 578"),
    /// while rejecting substantive CS chapter titles like "索引结构与B+树", "目录结构与inode", "References and Borrowing".
    private static func sliceIsStandaloneHeading(_ bytes: [UInt8], start: Int, end: Int, keyword: [UInt8]) -> Bool {
        var s = start
        var e = end
        guard e > s else { return false }

        // Strip optional leading page number or roman numeral token followed by space/dash.
        if let strippedStart = stripLeadingPageToken(bytes, start: s, end: e) {
            s = strippedStart
        }
        // Strip optional trailing page number or roman numeral token preceded by space/dash/colon.
        if let strippedEnd = stripTrailingPageToken(bytes, start: s, end: e) {
            e = strippedEnd
        }
        return sliceEquals(bytes, start: s, end: e, target: keyword)
    }

    private static func isPageToken(_ bytes: [UInt8], start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 1 && len <= 6 else { return false }
        var allDigits = true
        var allRoman = true
        for i in start..<end {
            let b = bytes[i]
            if !isASCIIDigit(b) { allDigits = false }
            // Lowercase roman numerals: i, v, x, l, c, d, m
            if b != 0x69 && b != 0x76 && b != 0x78 && b != 0x6C && b != 0x63 && b != 0x64 && b != 0x6D {
                allRoman = false
            }
        }
        return (allDigits && len <= 4) || allRoman
    }

    private static func stripLeadingPageToken(_ bytes: [UInt8], start: Int, end: Int) -> Int? {
        var tokEnd = start
        while tokEnd < end && bytes[tokEnd] != 0x20 && bytes[tokEnd] != 0x09 && bytes[tokEnd] != 0x2D {
            tokEnd += 1
        }
        guard tokEnd > start && tokEnd < end && isPageToken(bytes, start: start, end: tokEnd) else { return nil }
        var next = tokEnd
        while next < end && (bytes[next] == 0x20 || bytes[next] == 0x09 || bytes[next] == 0x2D) {
            next += 1
        }
        return next < end ? next : nil
    }

    private static func stripTrailingPageToken(_ bytes: [UInt8], start: Int, end: Int) -> Int? {
        var tokStart = end
        while tokStart > start && bytes[tokStart - 1] != 0x20 && bytes[tokStart - 1] != 0x09
            && bytes[tokStart - 1] != 0x2D && bytes[tokStart - 1] != 0x3A
        {
            tokStart -= 1
        }
        guard tokStart > start && tokStart < end && isPageToken(bytes, start: tokStart, end: end) else { return nil }
        var prev = tokStart
        while prev > start
            && (bytes[prev - 1] == 0x20 || bytes[prev - 1] == 0x09 || bytes[prev - 1] == 0x2D
                || bytes[prev - 1] == 0x3A)
        {
            prev -= 1
        }
        return prev > start ? prev : nil
    }

    /// Checks whether a UTF-8 line looks like a back-of-book index entry ("术语（Term）, 12, 45, 108" / "Topic, 42-45").
    /// Requires comma-delimited page numbers (or multi-page comma lists) so technical CS lines like
    /// "节点 1", "块 2", or "Step 1" are never misclassified as index entries.
    private static func isIndexEntryLine(_ bytes: [UInt8], start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 5 && len <= 160 else { return false }
        // Skip date lines like "2026 年11 月13 日 232"
        if len >= 4 && isASCIIDigit(bytes[start]) && isASCIIDigit(bytes[start + 1])
            && isASCIIDigit(bytes[start + 2]) && isASCIIDigit(bytes[start + 3])
        {
            return false
        }
        // Scan backward from end over 1..4 ASCII digits (trailing page number).
        var p = end
        var digits = 0
        while p > start && isASCIIDigit(bytes[p - 1]) && digits < 5 {
            p -= 1
            digits += 1
        }
        guard digits >= 1 && digits <= 4 && p > start else { return false }

        // Optionally allow a page range before the trailing number ("12-15" or "12–15").
        if p > start && bytes[p - 1] == 0x2D {  // ASCII '-'
            var r = p - 1
            var rDigits = 0
            while r > start && isASCIIDigit(bytes[r - 1]) && rDigits < 5 {
                r -= 1
                rDigits += 1
            }
            if rDigits >= 1 && rDigits <= 4 { p = r }
        } else if p >= start + 3 && bytes[p - 3] == 0xE2 && bytes[p - 2] == 0x80 && bytes[p - 1] == 0x93 {
            // En-dash '–' (U+2013) page range delimiter
            var r = p - 3
            var rDigits = 0
            while r > start && isASCIIDigit(bytes[r - 1]) && rDigits < 5 {
                r -= 1
                rDigits += 1
            }
            if rDigits >= 1 && rDigits <= 4 { p = r }
        }

        // Skip optional spaces before the page number.
        var sepEnd = p
        while sepEnd > start && (bytes[sepEnd - 1] == 0x20 || bytes[sepEnd - 1] == 0x09) {
            sepEnd -= 1
        }
        guard sepEnd > start else { return false }
        let sepByte = bytes[sepEnd - 1]
        // Comma ',' or Chinese fullwidth comma '，' (EF BC 8C) before trailing page number is a strong index signal.
        if sepByte == 0x2C { return sepEnd - start >= 2 }
        if sepEnd >= start + 3 && bytes[sepEnd - 3] == 0xEF && bytes[sepEnd - 2] == 0xBC && sepByte == 0x8C {
            return sepEnd - start >= 4
        }
        return false
    }

    /// Counts bibliographic year tokens (", 2016." / "(2016)." / ", 1992.") across the entire UTF-8 buffer
    /// using libc SIMD `memchr` on '.' (~0.2µs/page).
    private static func countBibYearTokensUTF8(_ bytes: [UInt8], maxCount: Int) -> Int {
        let len = bytes.count
        guard len >= 7 else { return 0 }
        return bytes.withUnsafeBufferPointer { buf -> Int in
            guard let base = buf.baseAddress else { return 0 }
            var count = 0
            var i = 5
            while i < len && count < maxCount {
                guard let hitPtr = memchr(base + i, 0x2E, len - i) else { break }  // '.'
                let dotPos = base.distance(to: UnsafePointer(hitPtr.assumingMemoryBound(to: UInt8.self)))
                // Match "(19xx)." / "(20xx)." / ", 19xx." / ", 20xx." / ", 20xxa."
                var yrEnd = dotPos
                if yrEnd >= 6 && (bytes[yrEnd - 1] == 0x29 || (bytes[yrEnd - 1] >= 0x61 && bytes[yrEnd - 1] <= 0x7A)) {
                    yrEnd -= 1
                }
                if yrEnd >= 5 {
                    let y0 = bytes[yrEnd - 4]
                    let y1 = bytes[yrEnd - 3]
                    if ((y0 == 0x31 && y1 == 0x39) || (y0 == 0x32 && y1 == 0x30))
                        && isASCIIDigit(bytes[yrEnd - 2]) && isASCIIDigit(bytes[yrEnd - 1])
                    {
                        var pre = yrEnd - 5
                        while pre > 0 && bytes[pre] == 0x20 { pre -= 1 }
                        if bytes[pre] == 0x2C || bytes[pre] == 0x28 {  // ',' or '('
                            count += 1
                        }
                    }
                }
                i = dotPos + 1
            }
            return count
        }
    }

    /// Single `memchr` scan for GB/T 7714 bibliographic type tags (`[j]`, `[c]`, `[m]`, `[r]`, `[d]`, `[c/ol]`).
    private static func countBracketBibTagsUTF8(_ bytes: [UInt8], maxCount: Int) -> Int {
        let len = bytes.count
        guard len >= 3 else { return 0 }
        return bytes.withUnsafeBufferPointer { buf -> Int in
            guard let base = buf.baseAddress else { return 0 }
            var count = 0
            var i = 0
            while i + 2 < len && count < maxCount {
                guard let hitPtr = memchr(base + i, 0x5B, len - 2 - i) else { break }  // '['
                let pos = base.distance(to: UnsafePointer(hitPtr.assumingMemoryBound(to: UInt8.self)))
                let tag = bytes[pos + 1]
                let close = bytes[pos + 2]
                if close == 0x5D
                    && (tag == 0x6A || tag == 0x63 || tag == 0x6D || tag == 0x72 || tag == 0x64)
                {
                    count += 1
                    i = pos + 3
                    continue
                }
                if tag == 0x63 && pos + 5 < len && bytes[pos + 2] == 0x2F && bytes[pos + 3] == 0x6F
                    && bytes[pos + 4] == 0x6C && bytes[pos + 5] == 0x5D
                {
                    count += 1
                    i = pos + 6
                    continue
                }
                i = pos + 1
            }
            return count
        }
    }

    /// Single-pass + SIMD `memchr` UTF-8 structural page classifier for ToC, Back-of-Book Index,
    /// and Bibliography/References pages (~0.5–1.5µs per page).
    private static func classifyStructuralPage(foldedUTF8 bytes: [UInt8]) -> StructuralPageKind {
        let totalBytes = bytes.count
        guard totalBytes > 0 else { return .normal }

        // Fast SIMD whole-buffer pre-gate for ToC dot leaders (0 per-line scanning on 99% of pages).
        let hasAnyDotLeader =
            findOccurrenceUTF8(needle: tocSpacedDotBytes, in: bytes, from: 0) != nil
            || findOccurrenceUTF8(needle: tocDot4Bytes, in: bytes, from: 0) != nil
            || findOccurrenceUTF8(needle: tocEllipsis2Bytes, in: bytes, from: 0) != nil

        var nonEmptyLines = 0
        var hasToCHeading = false
        var hasIndexHeading = false
        var hasBibHeading = false
        var dotLeaderLines = 0
        var indexEntryLines = 0
        var bracketCitationLines = 0

        var cursor = 0
        while cursor < totalBytes {
            var lineEnd = cursor
            while lineEnd < totalBytes && bytes[lineEnd] != 0x0A && bytes[lineEnd] != 0x0D {
                lineEnd += 1
            }

            var s = cursor
            while s < lineEnd && (bytes[s] == 0x20 || bytes[s] == 0x09) { s += 1 }
            var e = lineEnd
            while e > s && (bytes[e - 1] == 0x20 || bytes[e - 1] == 0x09) { e -= 1 }

            cursor = lineEnd + 1
            if s >= e { continue }
            nonEmptyLines += 1

            if nonEmptyLines <= 4 && (e - s) <= 32 {
                if sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: zhToCBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: zhSpacedToCBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enContentsBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enTableOfContentsBytes)
                {
                    hasToCHeading = true
                }
                if sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: zhIndexBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: zhSpacedIndexBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: zhTermIndexBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enIndexBytes)
                    || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enSubjectIndexBytes)
                {
                    hasIndexHeading = true
                }
            }

            if !hasBibHeading && (e - s) <= 28 {
                if sliceEquals(bytes, start: s, end: e, target: zhBibBytes)
                    || sliceEquals(bytes, start: s, end: e, target: enRefBytes)
                    || sliceEquals(bytes, start: s, end: e, target: enBibBytes)
                    || sliceEquals(bytes, start: s, end: e, target: enWorksCitedBytes)
                    || (nonEmptyLines <= 4
                        && (sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: zhBibBytes)
                            || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enRefBytes)
                            || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enBibBytes)
                            || sliceIsStandaloneHeading(bytes, start: s, end: e, keyword: enWorksCitedBytes)))
                {
                    hasBibHeading = true
                }
            }

            if hasAnyDotLeader {
                if sliceContains(bytes, start: s, end: e, needle: tocSpacedDotBytes)
                    || sliceContains(bytes, start: s, end: e, needle: tocDot4Bytes)
                    || sliceContains(bytes, start: s, end: e, needle: tocEllipsis2Bytes)
                {
                    dotLeaderLines += 1
                }
            }

            if isIndexEntryLine(bytes, start: s, end: e) {
                indexEntryLines += 1
            }

            // Bracketed citation entry at start of line: "[1] Author..."
            if bytes[s] == 0x5B {
                var j = s + 1
                var d = 0
                while j < e && isASCIIDigit(bytes[j]) && d < 4 {
                    j += 1
                    d += 1
                }
                if d >= 1 && j + 1 < e && bytes[j] == 0x5D {
                    bracketCitationLines += 1
                }
            }
        }

        if dotLeaderLines >= 3 || (hasToCHeading && (dotLeaderLines >= 1 || indexEntryLines >= 3)) {
            return .tableOfContents
        }
        if (hasIndexHeading && indexEntryLines >= 4)
            || (indexEntryLines >= 10 && indexEntryLines * 10 >= nonEmptyLines * 4)
        {
            return .backIndex
        }
        if bracketCitationLines >= 4 && bracketCitationLines * 10 >= nonEmptyLines * 2 {
            return .bibliography
        }
        if hasBibHeading && bracketCitationLines >= 2 {
            return .bibliography
        }

        // Whole-buffer SIMD `memchr` bibliographic signal count (gates English venue scans so normal body pages skip them).
        let neededBibHits = hasBibHeading ? 2 : max(5, (nonEmptyLines + 4) / 5)
        var bibHits = countBibYearTokensUTF8(bytes, maxCount: neededBibHits)
        if bibHits >= neededBibHits {
            return .bibliography
        }
        bibHits += countBracketBibTagsUTF8(bytes, maxCount: neededBibHits - bibHits)
        if bibHits >= neededBibHits {
            return .bibliography
        }
        if hasBibHeading || bibHits > 0
            || findOccurrenceUTF8(needle: paren20Bytes, in: bytes, from: 0) != nil
            || findOccurrenceUTF8(needle: paren19Bytes, in: bytes, from: 0) != nil
        {
            for needle in bibVenueNeedles {
                let (c, _) = countOccurrencesUTF8(needle: needle, in: bytes, maxCount: neededBibHits - bibHits)
                bibHits += c
                if bibHits >= neededBibHits {
                    return .bibliography
                }
            }
        }
        return .normal
    }

    private static func structuralPagePenalty(foldedUTF8: [UInt8], isCitationQuery: Bool) -> Double {
        switch classifyStructuralPage(foldedUTF8: foldedUTF8) {
        case .tableOfContents:
            return 3.5
        case .backIndex:
            return 3.5
        case .bibliography:
            return isCitationQuery ? 0.0 : 3.5
        case .normal:
            return 0.0
        }
    }

    internal static func structuralPagePenalty(for text: String, query: String) -> Double {
        structuralPagePenalty(
            foldedUTF8: asciiLowercasedUTF8(text),
            isCitationQuery: isCitationOrAuthorQuery(query)
        )
    }

    /// Combines FTS5 `bm25()` with dampened term-frequency, heading reinforcement, and structural demotion
    /// for front-of-book ToC, back-of-book Index, and Bibliography/References pages (unless citation-seeking).
    private static func applyTextbookTFRerank(
        bm25Score: Double,
        text: String,
        preparedTerms: [PreparedSearchTerm],
        isCitationQuery: Bool = false
    ) -> Double {
        let folded = asciiLowercasedUTF8(text)
        let headByteLimit = utf8ByteLimit(in: folded, maxChars: 180)
        var tfBoost = 0.0
        var headingBoost = 0.0

        for term in preparedTerms {
            if !term.useUnicodeFallback {
                let (count, firstPos) = countOccurrencesUTF8(
                    needle: term.lowerUTF8,
                    in: folded,
                    maxCount: 64
                )
                if count > 0 {
                    tfBoost += log(1.0 + Double(count))
                    if headingBoost == 0, let firstPos, firstPos < headByteLimit {
                        headingBoost = 0.35
                    }
                }
            } else {
                let count = countOccurrencesUnicode(of: term.raw, in: text, maxCount: 64)
                if count > 0 {
                    tfBoost += log(1.0 + Double(count))
                    if headingBoost == 0,
                        String(text.prefix(180)).range(of: term.raw, options: [.caseInsensitive]) != nil
                    {
                        headingBoost = 0.35
                    }
                }
            }
        }
        let structuralPenalty = structuralPagePenalty(foldedUTF8: folded, isCitationQuery: isCitationQuery)
        // Slightly dampen short-stub ToC/preface pages (<120 chars with only 1 mention) relative to substantive pages.
        let isShortStub = folded.count < 480 && utf8ScalarCount(folded) < 120
        let stubPenalty: Double = (structuralPenalty == 0.0 && isShortStub && tfBoost < 1.0) ? 0.5 : 0.0
        return bm25Score - (1.25 * tfBoost) - headingBoost + structuralPenalty + stubPenalty
    }

    /// Computes a BM25-like negative relevance score (lower/more negative is better) for `LIKE` candidates.
    private static func computeLikeRelevanceRank(
        text: String,
        preparedTokens: [PreparedSearchTerm],
        isCitationQuery: Bool = false
    ) -> Double {
        let folded = asciiLowercasedUTF8(text)
        let headByteLimit = utf8ByteLimit(in: folded, maxChars: 200)
        var score = 0.0
        var matchedTokens = 0
        var hasHeadingMatch = false

        for token in preparedTokens {
            if !token.useUnicodeFallback {
                let (count, firstPos) = countOccurrencesUTF8(
                    needle: token.lowerUTF8,
                    in: folded,
                    maxCount: 64
                )
                if count > 0 {
                    matchedTokens += 1
                    score += 1.0 + log(Double(count))
                    if !hasHeadingMatch, let firstPos, firstPos < headByteLimit {
                        hasHeadingMatch = true
                    }
                }
            } else {
                let count = countOccurrencesUnicode(of: token.raw, in: text, maxCount: 64)
                if count > 0 {
                    matchedTokens += 1
                    score += 1.0 + log(Double(count))
                    if !hasHeadingMatch,
                        String(text.prefix(200)).range(of: token.raw, options: [.caseInsensitive]) != nil
                    {
                        hasHeadingMatch = true
                    }
                }
            }
        }
        score += 3.0 * Double(matchedTokens)
        if hasHeadingMatch {
            score += 2.0
        }
        let structuralPenalty = structuralPagePenalty(foldedUTF8: folded, isCitationQuery: isCitationQuery)
        return -score + structuralPenalty
    }

    private static func countOccurrencesUnicode(of needle: String, in haystack: String, maxCount: Int) -> Int {
        guard !needle.isEmpty, !haystack.isEmpty else { return 0 }
        var count = 0
        var cursor = haystack.startIndex
        while count < maxCount, cursor < haystack.endIndex,
            let range = haystack.range(of: needle, options: [.caseInsensitive], range: cursor..<haystack.endIndex)
        {
            count += 1
            cursor = range.upperBound
        }
        return count
    }

    private static func escapeLikePattern(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: #"\"#, with: #"\\"#)
            .replacingOccurrences(of: "%", with: #"\%"#)
            .replacingOccurrences(of: "_", with: #"\_"#)
    }

    private static func quoteFTSToken(_ raw: String) -> String {
        "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func buildCJKPhraseToken(_ token: String) -> String? {
        let normalized = cjkSpaceNormalize(token)
        let parts =
            normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        let escaped = parts.map { $0.replacingOccurrences(of: "\"", with: "\"\"") }.joined(separator: " ")
        return "\"\(escaped)\""
    }

    private static func buildCJKOrLatinFTSQuery(_ raw: String, isCJK: Bool, operatorJoin: String) -> String? {
        if isCJK {
            let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
            let phrases = tokens.compactMap(buildCJKPhraseToken)
            guard !phrases.isEmpty else { return nil }
            return phrases.joined(separator: " \(operatorJoin) ")
        }
        return operatorJoin == "OR" ? buildFTSOrQuery(raw) : buildFTSQuery(raw)
    }

    private static func splitScriptAndSymbolTokens(_ rawTokens: [String]) -> [String] {
        var result: [String] = []
        for token in rawTokens {
            var current = ""
            var lastWasCJK: Bool?
            for ch in token {
                let isCJK = ch.unicodeScalars.contains(where: isCJKUnifiedIdeograph)
                if let prev = lastWasCJK, prev != isCJK, !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                current.append(ch)
                lastWasCJK = isCJK
            }
            if !current.isEmpty {
                result.append(current)
            }
        }
        return result.filter { !$0.isEmpty }
    }

    private static func buildHighlightTerms(_ rawTokens: [String]) -> [String] {
        var terms: [String] = []
        var seen = Set<String>()
        for candidate in rawTokens + splitScriptAndSymbolTokens(rawTokens) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                terms.append(trimmed)
            }
        }
        return terms
    }

    /// Detects CJK Unified Ideographs, Kana, or Hangul characters.
    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
    }

    /// Detects math/code symbols (`+ * / = < > ( ) # [ ] { } _ ~ ^ :: ->`), Greek symbols, or hyphenated tokens (`CD-1`, `Q-Learning`).
    public static func containsSpecialSymbolOrHyphen(_ text: String) -> Bool {
        let specialChars = CharacterSet(charactersIn: "+*/=<>()#[]{}_~^:")
        for scalar in text.unicodeScalars {
            if specialChars.contains(scalar) { return true }
            if (0x0370...0x03FF).contains(scalar.value) { return true }
        }
        if text.contains("->") { return true }
        if let regex = intraWordHyphenRegex,
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        {
            return true
        }
        return false
    }

    public static func containsCJKOrSymbol(_ text: String) -> Bool {
        containsCJK(text) || containsSpecialSymbolOrHyphen(text)
    }

    /// Extracts a 180–240 char sentence-aware highlighted snippet directly from raw page text,
    /// avoiding FTS5 trigram's 33-char Chinese snippet truncation and highlighting all matched terms.
    public static func extractRichSnippet(in text: String, terms: [String], targetLength: Int = 220) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let foldedTrimmed = asciiLowercasedUTF8(trimmed)
        let utf8View = trimmed.utf8
        var anchorRange: Range<String.Index>?

        for term in terms where !term.isEmpty {
            if !needsUnicodeCaseFold(term) {
                let needle = asciiLowercasedUTF8(term)
                if let bytePos = findOccurrenceUTF8(needle: needle, in: foldedTrimmed, from: 0) {
                    let lo = utf8View.index(utf8View.startIndex, offsetBy: bytePos)
                    let hi = utf8View.index(lo, offsetBy: needle.count)
                    anchorRange = lo..<hi
                    break
                }
            } else if let found = trimmed.range(of: term, options: [.caseInsensitive]) {
                anchorRange = found
                break
            }
        }

        // Only compile regex for mixed Latin+CJK spacing differences (e.g. "Transformer块" vs "Transformer 块")
        // when no direct UTF-8 literal term matched above.
        if anchorRange == nil {
            for term in terms where !term.isEmpty {
                let parts = splitScriptAndSymbolTokens([term])
                if parts.count >= 2 {
                    let pattern = parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: #"\s*"#)
                    if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                        let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                        let r = Range(m.range, in: trimmed)
                    {
                        anchorRange = r
                        break
                    }
                }
            }
        }

        guard let matchRange = anchorRange else {
            let flat = String(trimmed.prefix(targetLength)).replacingOccurrences(of: "\n", with: " ")
            return trimmed.count > targetLength ? "\(flat)…" : flat
        }

        let beforeBudget = max(60, (targetLength - 20) * 2 / 5)
        let afterBudget = max(100, targetLength - beforeBudget)

        var start =
            trimmed.index(matchRange.lowerBound, offsetBy: -beforeBudget, limitedBy: trimmed.startIndex)
            ?? trimmed.startIndex
        var end =
            trimmed.index(matchRange.upperBound, offsetBy: afterBudget, limitedBy: trimmed.endIndex) ?? trimmed.endIndex

        // Snap start/end gently to sentence or line boundaries within ±36 chars when available.
        if start > trimmed.startIndex {
            let limit = trimmed.index(start, offsetBy: -36, limitedBy: trimmed.startIndex) ?? trimmed.startIndex
            var cur = start
            while cur > limit {
                let prev = trimmed.index(before: cur)
                if isSnippetBoundary(trimmed[prev]) {
                    start = cur
                    break
                }
                cur = prev
            }
        }
        if end < trimmed.endIndex {
            let limit = trimmed.index(end, offsetBy: 36, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
            var cur = end
            while cur < limit {
                if isSnippetBoundary(trimmed[cur]) {
                    end = trimmed.index(after: cur)
                    break
                }
                cur = trimmed.index(after: cur)
            }
        }

        let prefix = start > trimmed.startIndex ? "…" : ""
        let suffix = end < trimmed.endIndex ? "…" : ""
        var raw = String(trimmed[start..<end])
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)

        // Highlight matched terms (longest first to avoid partial bracket nesting) using fast UTF-8 scan.
        let sortedTerms = terms.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        for term in sortedTerms {
            let matchRangeInRaw: Range<String.Index>?
            if !needsUnicodeCaseFold(term) {
                let needle = asciiLowercasedUTF8(term)
                let rawFolded = asciiLowercasedUTF8(raw)
                if let bytePos = findOccurrenceUTF8(needle: needle, in: rawFolded, from: 0) {
                    let lo = raw.utf8.index(raw.utf8.startIndex, offsetBy: bytePos)
                    let hi = raw.utf8.index(lo, offsetBy: needle.count)
                    matchRangeInRaw = lo..<hi
                } else {
                    matchRangeInRaw = nil
                }
            } else {
                matchRangeInRaw = raw.range(of: term, options: [.caseInsensitive])
            }
            if let r = matchRangeInRaw {
                let matched = String(raw[r])
                if !raw.contains("[\(matched)]") {
                    raw.replaceSubrange(r, with: "[\(matched)]")
                }
            }
        }

        return "\(prefix)\(raw)\(suffix)"
    }

    private static func isSnippetBoundary(_ ch: Character) -> Bool {
        switch ch {
        case "\n", "。", "！", "？", "；", ".", "!", "?":
            return true
        default:
            return false
        }
    }

    /// Full-text search across paper metadata, notes, and indexed page content using Schema v2 FTS5 BM25.
    public func searchPapers(query: String, limit: Int = 25) throws -> [LibrarySearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try recentPapers(limit: limit).map { paper in
                LibrarySearchResult(paper: paper, matchedPage: nil, snippet: paper.venue ?? paper.year ?? "", rank: 0)
            }
        }

        let rawTokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        let highlightTerms = Self.buildHighlightTerms(rawTokens)
        let hasCJK = Self.containsCJK(trimmed)
        let hasSymbol = Self.containsSpecialSymbolOrHyphen(trimmed)
        let isCitationQuery = Self.isCitationOrAuthorQuery(trimmed)

        return try lock.withLock {
            var bestByPaperID: [String: LibrarySearchResult] = [:]

            // 1. Metadata & notes FTS5 matches (when alphanumeric tokens exist)
            if let ftsQuery = Self.buildFTSQuery(trimmed) {
                let metaStmt = try prepareLocked(
                    """
                    SELECT \(Self.prefixedPaperColumns("p")),
                           snippet(papers_fts, -1, '[', ']', '…', 20),
                           bm25(papers_fts, 0.0, 5.0, 2.0, 1.5, 2.5, 2.0) AS score
                    FROM papers_fts
                    JOIN papers p ON p.id = papers_fts.paper_id
                    WHERE papers_fts MATCH ?
                    ORDER BY score ASC
                    LIMIT ?;
                    """)
                defer { sqlite3_finalize(metaStmt) }
                bindText(metaStmt, 1, ftsQuery)
                sqlite3_bind_int(metaStmt, 2, Int32(max(1, limit)))
                while sqlite3_step(metaStmt) == SQLITE_ROW {
                    let paper = Self.decodePaper(from: metaStmt)
                    let snippet = Self.columnText(metaStmt, 18) ?? ""
                    let score = sqlite3_column_double(metaStmt, 19)
                    bestByPaperID[paper.id] = LibrarySearchResult(
                        paper: paper,
                        matchedPage: nil,
                        snippet: snippet,
                        rank: score
                    )
                }
            }

            // 2. Page-level Schema v2 CJK-spaced unicode61 FTS5 matches (handles 1–2+ char CJK & English!)
            if !hasSymbol, let pageFTSExpr = Self.buildCJKOrLatinFTSQuery(trimmed, isCJK: hasCJK, operatorJoin: "AND") {
                let pageStmt = try prepareLocked(Self.V2QuerySQL.crossLibraryFTS)
                defer { sqlite3_finalize(pageStmt) }
                bindText(pageStmt, 1, pageFTSExpr)
                sqlite3_bind_int(pageStmt, 2, Int32(max(1, limit * 2)))
                let preparedTerms = Self.prepareSearchTerms(highlightTerms)
                while sqlite3_step(pageStmt) == SQLITE_ROW {
                    let paper = Self.decodePaper(from: pageStmt)
                    let pageNum = Int(sqlite3_column_int(pageStmt, 18))
                    let rawText = Self.columnText(pageStmt, 19) ?? ""
                    let snippet = Self.extractRichSnippet(in: rawText, terms: highlightTerms)
                    let rawScore = sqlite3_column_double(pageStmt, 20)
                    let score = Self.applyTextbookTFRerank(
                        bm25Score: rawScore,
                        text: rawText,
                        preparedTerms: preparedTerms,
                        isCitationQuery: isCitationQuery
                    )
                    if let existing = bestByPaperID[paper.id] {
                        if existing.matchedPage == nil || score < existing.rank {
                            bestByPaperID[paper.id] = LibrarySearchResult(
                                paper: paper,
                                matchedPage: pageNum,
                                snippet: snippet.isEmpty ? existing.snippet : snippet,
                                rank: min(existing.rank, score)
                            )
                        }
                    } else {
                        bestByPaperID[paper.id] = LibrarySearchResult(
                            paper: paper,
                            matchedPage: pageNum,
                            snippet: snippet,
                            rank: score
                        )
                    }
                }
            }

            // 2b. Trigram page-level match for symbol/hyphen queries or multi-token CJK fallback
            let trigramTokens = rawTokens.filter { $0.count >= 3 }
            if (hasSymbol || bestByPaperID.isEmpty), !trigramTokens.isEmpty {
                let triMatchExpr =
                    (hasSymbol && (rawTokens.count == 1 || trimmed.contains("(")))
                    ? Self.quoteFTSToken(trimmed)
                    : trigramTokens.map(Self.quoteFTSToken).joined(separator: " AND ")
                let shortTokens = rawTokens.filter { $0.count < 3 }
                let sql = Self.V2QuerySQL.crossLibraryTrigram(shortLikeCount: shortTokens.count)

                let triStmt = try prepareLocked(sql)
                defer { sqlite3_finalize(triStmt) }
                var idx: Int32 = 1
                bindText(triStmt, idx, triMatchExpr)
                idx += 1
                for tok in shortTokens {
                    bindText(triStmt, idx, "%\(Self.escapeLikePattern(tok))%")
                    idx += 1
                }
                sqlite3_bind_int(triStmt, idx, Int32(max(1, limit * 2)))
                let preparedTriTerms = Self.prepareSearchTerms(highlightTerms)
                while sqlite3_step(triStmt) == SQLITE_ROW {
                    let paper = Self.decodePaper(from: triStmt)
                    let pageNum = Int(sqlite3_column_int(triStmt, 18))
                    let rawText = Self.columnText(triStmt, 19) ?? ""
                    let snippet = Self.extractRichSnippet(in: rawText, terms: highlightTerms)
                    let rawScore = sqlite3_column_double(triStmt, 20)
                    let score = Self.applyTextbookTFRerank(
                        bm25Score: rawScore,
                        text: rawText,
                        preparedTerms: preparedTriTerms,
                        isCitationQuery: isCitationQuery
                    )
                    if let existing = bestByPaperID[paper.id] {
                        if existing.matchedPage == nil || score < existing.rank {
                            bestByPaperID[paper.id] = LibrarySearchResult(
                                paper: paper,
                                matchedPage: pageNum,
                                snippet: snippet.isEmpty ? existing.snippet : snippet,
                                rank: min(existing.rank, score)
                            )
                        }
                    } else {
                        bestByPaperID[paper.id] = LibrarySearchResult(
                            paper: paper,
                            matchedPage: pageNum,
                            snippet: snippet,
                            rank: score
                        )
                    }
                }
            }

            // 3. Fallback escaped LIKE across both papers metadata and paper_pages (for short symbols/CJK titles)
            if bestByPaperID.isEmpty {
                let likePattern = "%\(Self.escapeLikePattern(trimmed))%"
                let likeStmt = try prepareLocked(
                    """
                    SELECT \(Self.paperColumns) FROM papers
                    WHERE title LIKE ? ESCAPE '\\' OR authors_text LIKE ? ESCAPE '\\'
                       OR tags_text LIKE ? ESCAPE '\\' OR abstract_text LIKE ? ESCAPE '\\'
                       OR notes LIKE ? ESCAPE '\\'
                    ORDER BY updated_at DESC
                    LIMIT ?;
                    """)
                defer { sqlite3_finalize(likeStmt) }
                for col in 1...5 {
                    bindText(likeStmt, Int32(col), likePattern)
                }
                sqlite3_bind_int(likeStmt, 6, Int32(max(1, limit)))
                while sqlite3_step(likeStmt) == SQLITE_ROW {
                    let paper = Self.decodePaper(from: likeStmt)
                    bestByPaperID[paper.id] = LibrarySearchResult(
                        paper: paper,
                        matchedPage: nil,
                        snippet: paper.venue ?? paper.year ?? "",
                        rank: 0
                    )
                }

                if bestByPaperID.isEmpty && !rawTokens.isEmpty {
                    let clauses = rawTokens.map { _ in #"pp.text LIKE ? ESCAPE '\'"# }.joined(separator: " AND ")
                    let pageLikeStmt = try prepareLocked(
                        """
                        SELECT \(Self.prefixedPaperColumns("p")), pp.page_number, pp.text
                        FROM paper_pages pp
                        JOIN papers p ON p.id = pp.paper_id
                        WHERE \(clauses)
                        LIMIT ?;
                        """)
                    defer { sqlite3_finalize(pageLikeStmt) }
                    for (i, tok) in rawTokens.enumerated() {
                        bindText(pageLikeStmt, Int32(i + 1), "%\(Self.escapeLikePattern(tok))%")
                    }
                    sqlite3_bind_int(pageLikeStmt, Int32(rawTokens.count + 1), Int32(max(1, limit * 4)))
                    let preparedRaw = Self.prepareSearchTerms(rawTokens)
                    while sqlite3_step(pageLikeStmt) == SQLITE_ROW {
                        let paper = Self.decodePaper(from: pageLikeStmt)
                        let pageNum = Int(sqlite3_column_int(pageLikeStmt, 18))
                        let rawText = Self.columnText(pageLikeStmt, 19) ?? ""
                        let rank = Self.computeLikeRelevanceRank(
                            text: rawText,
                            preparedTokens: preparedRaw,
                            isCitationQuery: isCitationQuery
                        )
                        if let existing = bestByPaperID[paper.id], existing.rank <= rank { continue }
                        bestByPaperID[paper.id] = LibrarySearchResult(
                            paper: paper,
                            matchedPage: pageNum,
                            snippet: Self.extractRichSnippet(in: rawText, terms: highlightTerms),
                            rank: rank
                        )
                    }
                }
            }

            return bestByPaperID.values
                .sorted { $0.rank < $1.rank }
                .prefix(limit)
                .map { $0 }
        }
    }

    public func stats() throws -> LibraryStats {
        try lock.withLock {
            let countStmt = try prepareLocked(
                """
                SELECT COUNT(*),
                       SUM(CASE WHEN indexed_page_count > 0 THEN 1 ELSE 0 END),
                       COALESCE(SUM(indexed_page_count), 0)
                FROM papers;
                """)
            defer { sqlite3_finalize(countStmt) }
            var paperCount = 0
            var indexedPapers = 0
            var indexedPages = 0
            if sqlite3_step(countStmt) == SQLITE_ROW {
                paperCount = Int(sqlite3_column_int(countStmt, 0))
                indexedPapers = Int(sqlite3_column_int(countStmt, 1))
                indexedPages = Int(sqlite3_column_int(countStmt, 2))
            }

            let syncStmt = try prepareLocked(
                "SELECT last_version, last_synced_at FROM sync_state WHERE source_kind = 'zotero' LIMIT 1;"
            )
            defer { sqlite3_finalize(syncStmt) }
            var lastVersion: Int?
            var lastSyncAt: Date?
            if sqlite3_step(syncStmt) == SQLITE_ROW {
                lastVersion = Int(sqlite3_column_int(syncStmt, 0))
                let ts = sqlite3_column_double(syncStmt, 1)
                if ts > 0 { lastSyncAt = Date(timeIntervalSince1970: ts) }
            }

            return LibraryStats(
                paperCount: paperCount,
                indexedPaperCount: indexedPapers,
                indexedPageCount: indexedPages,
                lastZoteroVersion: lastVersion,
                lastZoteroSyncAt: lastSyncAt
            )
        }
    }

    // MARK: - SQLite Helpers

    private static let paperColumnNames = [
        "id", "source_kind", "source_item_key", "source_attachment_key",
        "pdf_path", "resolved_pdf_path", "title", "authors_json",
        "year", "venue", "doi", "abstract_text",
        "tags_json", "notes", "page_count", "indexed_page_count",
        "source_version", "updated_at",
    ]

    private static var paperColumns: String {
        paperColumnNames.joined(separator: ", ")
    }

    private static func prefixedPaperColumns(_ alias: String) -> String {
        paperColumnNames.map { "\(alias).\($0)" }.joined(separator: ", ")
    }

    private static func decodePaper(from stmt: OpaquePointer) -> LibraryPaper {
        let decoder = JSONDecoder()
        let id = columnText(stmt, 0) ?? ""
        let kind = PaperSourceKind(rawValue: columnText(stmt, 1) ?? "") ?? .localFile
        let itemKey = columnText(stmt, 2)
        let attachmentKey = columnText(stmt, 3)
        let pdfPath = columnText(stmt, 4) ?? ""
        let resolvedPath = columnText(stmt, 5) ?? pdfPath
        let title = columnText(stmt, 6) ?? ""
        let authorsJSON = columnText(stmt, 7) ?? "[]"
        let authors = (try? decoder.decode([String].self, from: Data(authorsJSON.utf8))) ?? []
        let year = columnText(stmt, 8)
        let venue = columnText(stmt, 9)
        let doi = columnText(stmt, 10)
        let abstractText = columnText(stmt, 11)
        let tagsJSON = columnText(stmt, 12) ?? "[]"
        let tags = (try? decoder.decode([String].self, from: Data(tagsJSON.utf8))) ?? []
        let notes = columnText(stmt, 13)
        let pageCount = Int(sqlite3_column_int(stmt, 14))
        let indexedPageCount = Int(sqlite3_column_int(stmt, 15))
        let sourceVersion = Int(sqlite3_column_int(stmt, 16))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))

        return LibraryPaper(
            id: id,
            sourceKind: kind,
            sourceItemKey: itemKey,
            sourceAttachmentKey: attachmentKey,
            pdfPath: pdfPath,
            resolvedPDFPath: resolvedPath,
            title: title,
            authors: authors,
            year: year,
            venue: venue,
            doi: doi,
            abstractText: abstractText,
            tags: tags,
            notes: notes,
            pageCount: pageCount,
            indexedPageCount: indexedPageCount,
            sourceVersion: sourceVersion,
            updatedAt: updatedAt
        )
    }

    /// Converts arbitrary user/agent search input into a safe FTS5 prefix AND query without throwing FTS syntax errors.
    public static func buildFTSQuery(_ raw: String) -> String? {
        let tokens =
            raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " AND ")
    }

    private static func buildFTSOrQuery(_ raw: String) -> String? {
        let tokens =
            raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    private func execLocked(_ sql: String) throws {
        guard let db else { throw PaperLibraryError.databaseOpenFailed("Database closed") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw PaperLibraryError.sqlExecutionFailed(message)
        }
    }

    private func prepareLocked(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw PaperLibraryError.databaseOpenFailed("Database closed") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw PaperLibraryError.sqlExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func stepDoneLocked(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_step failed (\(rc))"
            throw PaperLibraryError.sqlExecutionFailed(msg)
        }
    }

    private func inTransactionLocked(_ body: () throws -> Void) throws {
        try execLocked("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try body()
            try execLocked("COMMIT;")
        } catch {
            try? execLocked("ROLLBACK;")
            throw error
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
            let ptr = sqlite3_column_text(stmt, index)
        else {
            return nil
        }
        return String(cString: ptr)
    }
}

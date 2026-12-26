import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local SQLite3 (WAL + FTS5) index store owned by `paper_term`.
/// Decouples fast search and page-level reading from external library backends (Zotero, local folders, etc.).
public final class PaperLibraryStore: @unchecked Sendable {
    public let databaseURL: URL

    private let lock = NSLock()
    private var db: OpaquePointer?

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

    public static func defaultDatabaseURL() -> URL {
        defaultAppSupportDirectory().appendingPathComponent("library.sqlite", isDirectory: false)
    }

    public static func defaultAgentWorkspaceURL() -> URL {
        defaultAppSupportDirectory().appendingPathComponent("workspace", isDirectory: true)
    }

    // MARK: - Schema

    private func initializeSchema() throws {
        try lock.withLock {
            try execLocked("PRAGMA journal_mode=WAL;")
            try execLocked("PRAGMA synchronous=NORMAL;")
            try execLocked("PRAGMA busy_timeout=5000;")
            try execLocked("PRAGMA foreign_keys=ON;")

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

                CREATE VIRTUAL TABLE IF NOT EXISTS paper_pages_fts USING fts5(
                    paper_id UNINDEXED,
                    page_number UNINDEXED,
                    text,
                    tokenize = 'unicode61'
                );

                CREATE VIRTUAL TABLE IF NOT EXISTS paper_pages_trigram USING fts5(
                    paper_id UNINDEXED,
                    page_number UNINDEXED,
                    text,
                    tokenize = 'trigram'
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

            // One-time backfill for existing indexed pages into trigram table so CJK/substring queries work immediately.
            try backfillTrigramIfNeededLocked()
        }
    }

    private func backfillTrigramIfNeededLocked() throws {
        let countStmt = try prepareLocked(
            "SELECT (SELECT COUNT(*) FROM paper_pages), (SELECT COUNT(*) FROM paper_pages_trigram);"
        )
        defer { sqlite3_finalize(countStmt) }
        guard sqlite3_step(countStmt) == SQLITE_ROW else { return }
        let pageCount = Int(sqlite3_column_int(countStmt, 0))
        let trigramCount = Int(sqlite3_column_int(countStmt, 1))
        guard pageCount > 0 && trigramCount == 0 else { return }
        try execLocked(
            "INSERT INTO paper_pages_trigram (paper_id, page_number, text) SELECT paper_id, page_number, text FROM paper_pages;"
        )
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
                let migrateFTSSQL = "UPDATE paper_pages_fts SET paper_id = ? WHERE paper_id = ?;"
                let migrateTrigramSQL = "UPDATE paper_pages_trigram SET paper_id = ? WHERE paper_id = ?;"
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
                let migrateFTSStmt = try prepareLocked(migrateFTSSQL)
                let migrateTrigramStmt = try prepareLocked(migrateTrigramSQL)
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
                    sqlite3_finalize(migrateFTSStmt)
                    sqlite3_finalize(migrateTrigramStmt)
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

                    // Primary-key O(log N) check avoids O(N) full-table FTS5 DELETE scans on brand-new or unchanged rows.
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
                        sqlite3_reset(migratePagesStmt)
                        sqlite3_clear_bindings(migratePagesStmt)
                        bindText(migratePagesStmt, 1, paper.id)
                        bindText(migratePagesStmt, 2, oldLocalID)
                        try stepDoneLocked(migratePagesStmt)

                        sqlite3_reset(migrateFTSStmt)
                        sqlite3_clear_bindings(migrateFTSStmt)
                        bindText(migrateFTSStmt, 1, paper.id)
                        bindText(migrateFTSStmt, 2, oldLocalID)
                        try stepDoneLocked(migrateFTSStmt)

                        sqlite3_reset(migrateTrigramStmt)
                        sqlite3_clear_bindings(migrateTrigramStmt)
                        bindText(migrateTrigramStmt, 1, paper.id)
                        bindText(migrateTrigramStmt, 2, oldLocalID)
                        try stepDoneLocked(migrateTrigramStmt)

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

    /// Replaces the page-level full-text index for a paper (both unicode61 and trigram FTS5).
    public func replacePages(paperID: String, pages: [PaperPageChunk], totalPageCount: Int? = nil) throws {
        try lock.withLock {
            try inTransactionLocked {
                let deletePages = try prepareLocked("DELETE FROM paper_pages WHERE paper_id = ?;")
                let deleteFTS = try prepareLocked("DELETE FROM paper_pages_fts WHERE paper_id = ?;")
                let deleteTrigram = try prepareLocked("DELETE FROM paper_pages_trigram WHERE paper_id = ?;")
                let insertPage = try prepareLocked(
                    "INSERT INTO paper_pages (paper_id, page_number, text) VALUES (?, ?, ?);")
                let insertFTS = try prepareLocked(
                    "INSERT INTO paper_pages_fts (paper_id, page_number, text) VALUES (?, ?, ?);")
                let insertTrigram = try prepareLocked(
                    "INSERT INTO paper_pages_trigram (paper_id, page_number, text) VALUES (?, ?, ?);")
                let updateCounts = try prepareLocked(
                    """
                    UPDATE papers
                    SET page_count = CASE WHEN ? > 0 THEN ? ELSE page_count END,
                        indexed_page_count = ?
                    WHERE id = ?;
                    """)
                defer {
                    sqlite3_finalize(deletePages)
                    sqlite3_finalize(deleteFTS)
                    sqlite3_finalize(deleteTrigram)
                    sqlite3_finalize(insertPage)
                    sqlite3_finalize(insertFTS)
                    sqlite3_finalize(insertTrigram)
                    sqlite3_finalize(updateCounts)
                }

                bindText(deletePages, 1, paperID)
                try stepDoneLocked(deletePages)

                bindText(deleteFTS, 1, paperID)
                try stepDoneLocked(deleteFTS)

                bindText(deleteTrigram, 1, paperID)
                try stepDoneLocked(deleteTrigram)

                for page in pages {
                    sqlite3_reset(insertPage)
                    sqlite3_clear_bindings(insertPage)
                    bindText(insertPage, 1, paperID)
                    sqlite3_bind_int(insertPage, 2, Int32(page.pageNumber))
                    bindText(insertPage, 3, page.text)
                    try stepDoneLocked(insertPage)

                    sqlite3_reset(insertFTS)
                    sqlite3_clear_bindings(insertFTS)
                    bindText(insertFTS, 1, paperID)
                    sqlite3_bind_int(insertFTS, 2, Int32(page.pageNumber))
                    bindText(insertFTS, 3, page.text)
                    try stepDoneLocked(insertFTS)

                    sqlite3_reset(insertTrigram)
                    sqlite3_clear_bindings(insertTrigram)
                    bindText(insertTrigram, 1, paperID)
                    sqlite3_bind_int(insertTrigram, 2, Int32(page.pageNumber))
                    bindText(insertTrigram, 3, page.text)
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
    /// Pass `insertOnly: true` for known-unindexed pages to use `INSERT OR IGNORE` + zero FTS5 `DELETE` scans.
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
                    "INSERT INTO paper_pages_fts (paper_id, page_number, text) VALUES (?, ?, ?);")
                let insertTrigram = try prepareLocked(
                    "INSERT INTO paper_pages_trigram (paper_id, page_number, text) VALUES (?, ?, ?);")
                let updateCounts = try prepareLocked(
                    """
                    UPDATE papers
                    SET page_count = CASE WHEN ? > 0 THEN ? ELSE page_count END,
                        indexed_page_count = (SELECT COUNT(*) FROM paper_pages WHERE paper_id = ?)
                    WHERE id = ?;
                    """)
                defer {
                    sqlite3_finalize(insertFTS)
                    sqlite3_finalize(insertTrigram)
                    sqlite3_finalize(updateCounts)
                }

                if insertOnly {
                    let insertIgnorePage = try prepareLocked(
                        "INSERT OR IGNORE INTO paper_pages (paper_id, page_number, text) VALUES (?, ?, ?);")
                    defer { sqlite3_finalize(insertIgnorePage) }

                    for page in pages {
                        let pNum = Int32(page.pageNumber)
                        sqlite3_reset(insertIgnorePage)
                        sqlite3_clear_bindings(insertIgnorePage)
                        bindText(insertIgnorePage, 1, paperID)
                        sqlite3_bind_int(insertIgnorePage, 2, pNum)
                        bindText(insertIgnorePage, 3, page.text)
                        try stepDoneLocked(insertIgnorePage)

                        // Only insert FTS rows if this page row was actually newly inserted (prevents duplicate FTS entries on race).
                        guard let db, sqlite3_changes(db) > 0 else { continue }

                        sqlite3_reset(insertFTS)
                        sqlite3_clear_bindings(insertFTS)
                        bindText(insertFTS, 1, paperID)
                        sqlite3_bind_int(insertFTS, 2, pNum)
                        bindText(insertFTS, 3, page.text)
                        try stepDoneLocked(insertFTS)

                        sqlite3_reset(insertTrigram)
                        sqlite3_clear_bindings(insertTrigram)
                        bindText(insertTrigram, 1, paperID)
                        sqlite3_bind_int(insertTrigram, 2, pNum)
                        bindText(insertTrigram, 3, page.text)
                        try stepDoneLocked(insertTrigram)
                    }
                } else {
                    let selectExistingPage = try prepareLocked(
                        "SELECT text FROM paper_pages WHERE paper_id = ? AND page_number = ? LIMIT 1;")
                    let upsertPage = try prepareLocked(
                        """
                        INSERT INTO paper_pages (paper_id, page_number, text) VALUES (?, ?, ?)
                        ON CONFLICT(paper_id, page_number) DO UPDATE SET text = excluded.text;
                        """)
                    let deleteFTS = try prepareLocked(
                        "DELETE FROM paper_pages_fts WHERE paper_id = ? AND CAST(page_number AS INTEGER) = ?;")
                    let deleteTrigram = try prepareLocked(
                        "DELETE FROM paper_pages_trigram WHERE paper_id = ? AND CAST(page_number AS INTEGER) = ?;")
                    defer {
                        sqlite3_finalize(selectExistingPage)
                        sqlite3_finalize(upsertPage)
                        sqlite3_finalize(deleteFTS)
                        sqlite3_finalize(deleteTrigram)
                    }

                    for page in pages {
                        let pNum = Int32(page.pageNumber)
                        sqlite3_reset(selectExistingPage)
                        sqlite3_clear_bindings(selectExistingPage)
                        bindText(selectExistingPage, 1, paperID)
                        sqlite3_bind_int(selectExistingPage, 2, pNum)

                        let existed: Bool
                        if sqlite3_step(selectExistingPage) == SQLITE_ROW {
                            existed = true
                            if Self.columnText(selectExistingPage, 0) == page.text {
                                continue
                            }
                        } else {
                            existed = false
                        }

                        sqlite3_reset(upsertPage)
                        sqlite3_clear_bindings(upsertPage)
                        bindText(upsertPage, 1, paperID)
                        sqlite3_bind_int(upsertPage, 2, pNum)
                        bindText(upsertPage, 3, page.text)
                        try stepDoneLocked(upsertPage)

                        if existed {
                            sqlite3_reset(deleteFTS)
                            sqlite3_clear_bindings(deleteFTS)
                            bindText(deleteFTS, 1, paperID)
                            sqlite3_bind_int(deleteFTS, 2, pNum)
                            try stepDoneLocked(deleteFTS)

                            sqlite3_reset(deleteTrigram)
                            sqlite3_clear_bindings(deleteTrigram)
                            bindText(deleteTrigram, 1, paperID)
                            sqlite3_bind_int(deleteTrigram, 2, pNum)
                            try stepDoneLocked(deleteTrigram)
                        }

                        sqlite3_reset(insertFTS)
                        sqlite3_clear_bindings(insertFTS)
                        bindText(insertFTS, 1, paperID)
                        sqlite3_bind_int(insertFTS, 2, pNum)
                        bindText(insertFTS, 3, page.text)
                        try stepDoneLocked(insertFTS)

                        sqlite3_reset(insertTrigram)
                        sqlite3_clear_bindings(insertTrigram)
                        bindText(insertTrigram, 1, paperID)
                        sqlite3_bind_int(insertTrigram, 2, pNum)
                        bindText(insertTrigram, 3, page.text)
                        try stepDoneLocked(insertTrigram)
                    }
                }

                let resolvedTotal = totalPageCount ?? 0
                sqlite3_bind_int(updateCounts, 1, Int32(resolvedTotal))
                sqlite3_bind_int(updateCounts, 2, Int32(resolvedTotal))
                bindText(updateCounts, 3, paperID)
                bindText(updateCounts, 4, paperID)
                try stepDoneLocked(updateCounts)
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
        // Keep the deepest active node at each outline level (taking the latest matching entry per level).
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

    /// Searches pages inside a paper with optional chapter/page-range scoping and CJK/trigram support.
    public func searchPages(
        paperID: String,
        query: String,
        startPage: Int? = nil,
        endPage: Int? = nil,
        limit: Int = 12
    ) throws -> [PageSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lo = max(1, startPage ?? 1)
        let hi = max(lo, endPage ?? Int(Int32.max))

        return try lock.withLock {
            var hits: [PageSearchResult] = []
            let needsTrigram = Self.containsCJKOrSymbol(trimmed)

            // 1. Primary unicode61 BM25 search for Latin/word queries
            if !needsTrigram, let ftsQuery = Self.buildFTSQuery(trimmed) {
                let stmt = try prepareLocked(
                    """
                    SELECT CAST(page_number AS INTEGER) AS pnum,
                           snippet(paper_pages_fts, 2, '[', ']', '…', 24),
                           bm25(paper_pages_fts)
                    FROM paper_pages_fts
                    WHERE paper_id = ?
                      AND CAST(page_number AS INTEGER) BETWEEN ? AND ?
                      AND paper_pages_fts MATCH ?
                    ORDER BY bm25(paper_pages_fts) ASC
                    LIMIT ?;
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, paperID)
                sqlite3_bind_int(stmt, 2, Int32(lo))
                sqlite3_bind_int(stmt, 3, Int32(hi))
                bindText(stmt, 4, ftsQuery)
                sqlite3_bind_int(stmt, 5, Int32(max(1, limit)))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    hits.append(
                        PageSearchResult(
                            pageNumber: Int(sqlite3_column_int(stmt, 0)),
                            snippet: Self.columnText(stmt, 1) ?? "",
                            rank: sqlite3_column_double(stmt, 2)
                        )
                    )
                }
            }

            // 2. Multi-token CJK / trigram / symbol search (handles space-separated Chinese keywords like "固定学习率 震荡")
            if hits.isEmpty {
                let tokens =
                    trimmed
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
                    .filter { !$0.isEmpty }
                let trigramTokens = tokens.filter { $0.count >= 3 }
                let shortTokens = tokens.filter { $0.count < 3 }

                if !trigramTokens.isEmpty {
                    let matchExpr =
                        trigramTokens
                        .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
                        .joined(separator: " AND ")
                    var sql = """
                        SELECT CAST(page_number AS INTEGER) AS pnum,
                               snippet(paper_pages_trigram, 2, '[', ']', '…', 24),
                               bm25(paper_pages_trigram)
                        FROM paper_pages_trigram
                        WHERE paper_id = ?
                          AND CAST(page_number AS INTEGER) BETWEEN ? AND ?
                          AND paper_pages_trigram MATCH ?
                        """
                    for _ in shortTokens {
                        sql += " AND text LIKE ?"
                    }
                    sql += " ORDER BY bm25(paper_pages_trigram) ASC LIMIT ?;"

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
                    for tok in shortTokens {
                        bindText(stmt, bindIdx, "%\(tok)%")
                        bindIdx += 1
                    }
                    sqlite3_bind_int(stmt, bindIdx, Int32(max(1, limit)))
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        hits.append(
                            PageSearchResult(
                                pageNumber: Int(sqlite3_column_int(stmt, 0)),
                                snippet: Self.columnText(stmt, 1) ?? "",
                                rank: sqlite3_column_double(stmt, 2)
                            )
                        )
                    }
                }

                // 2b. Relaxed OR trigram fallback if multi-token AND returned nothing
                if hits.isEmpty && trigramTokens.count > 1 {
                    let orExpr =
                        trigramTokens
                        .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
                        .joined(separator: " OR ")
                    let stmt = try prepareLocked(
                        """
                        SELECT CAST(page_number AS INTEGER) AS pnum,
                               snippet(paper_pages_trigram, 2, '[', ']', '…', 24),
                               bm25(paper_pages_trigram)
                        FROM paper_pages_trigram
                        WHERE paper_id = ?
                          AND CAST(page_number AS INTEGER) BETWEEN ? AND ?
                          AND paper_pages_trigram MATCH ?
                        ORDER BY bm25(paper_pages_trigram) ASC
                        LIMIT ?;
                        """)
                    defer { sqlite3_finalize(stmt) }
                    bindText(stmt, 1, paperID)
                    sqlite3_bind_int(stmt, 2, Int32(lo))
                    sqlite3_bind_int(stmt, 3, Int32(hi))
                    bindText(stmt, 4, orExpr)
                    sqlite3_bind_int(stmt, 5, Int32(max(1, limit)))
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        hits.append(
                            PageSearchResult(
                                pageNumber: Int(sqlite3_column_int(stmt, 0)),
                                snippet: Self.columnText(stmt, 1) ?? "",
                                rank: sqlite3_column_double(stmt, 2)
                            )
                        )
                    }
                }

                // 3. Exact substring LIKE fallback (essential for 1–2 char CJK terms like "熵" or "梯度 震荡")
                if hits.isEmpty && !tokens.isEmpty {
                    let whereClauses = tokens.map { _ in "text LIKE ?" }.joined(separator: " AND ")
                    let stmt = try prepareLocked(
                        """
                        SELECT page_number, text
                        FROM paper_pages
                        WHERE paper_id = ?
                          AND page_number BETWEEN ? AND ?
                          AND \(whereClauses)
                        ORDER BY page_number ASC
                        LIMIT ?;
                        """)
                    defer { sqlite3_finalize(stmt) }
                    var bindIdx: Int32 = 1
                    bindText(stmt, bindIdx, paperID)
                    bindIdx += 1
                    sqlite3_bind_int(stmt, bindIdx, Int32(lo))
                    bindIdx += 1
                    sqlite3_bind_int(stmt, bindIdx, Int32(hi))
                    bindIdx += 1
                    for tok in tokens {
                        bindText(stmt, bindIdx, "%\(tok)%")
                        bindIdx += 1
                    }
                    sqlite3_bind_int(stmt, bindIdx, Int32(max(1, limit)))
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let pNum = Int(sqlite3_column_int(stmt, 0))
                        let text = Self.columnText(stmt, 1) ?? ""
                        let snippet = Self.extractInlineSnippet(in: text, matching: tokens[0])
                        hits.append(PageSearchResult(pageNumber: pNum, snippet: snippet, rank: 0))
                    }
                }
            }

            return hits
        }
    }

    private static func containsCJKOrSymbol(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
    }

    private static func extractInlineSnippet(in text: String, matching needle: String) -> String {
        guard let range = text.range(of: needle, options: [.caseInsensitive]) else {
            return String(text.prefix(120))
        }
        let start = text.index(range.lowerBound, offsetBy: -48, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 72, limitedBy: text.endIndex) ?? text.endIndex
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        let raw = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
        return "\(prefix)\(raw)\(suffix)"
    }

    /// Full-text search across paper metadata, notes, and indexed page content using SQLite FTS5 BM25.
    public func searchPapers(query: String, limit: Int = 25) throws -> [LibrarySearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try recentPapers(limit: limit).map { paper in
                LibrarySearchResult(paper: paper, matchedPage: nil, snippet: paper.venue ?? paper.year ?? "", rank: 0)
            }
        }
        guard let ftsQuery = Self.buildFTSQuery(trimmed) else { return [] }

        return try lock.withLock {
            var bestByPaperID: [String: LibrarySearchResult] = [:]

            // 1. Metadata & notes FTS5 matches (boosted title/authors/tags/notes)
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

            // 2. Page-level fulltext FTS5 matches
            let pageStmt = try prepareLocked(
                """
                SELECT \(Self.prefixedPaperColumns("p")),
                       CAST(paper_pages_fts.page_number AS INTEGER),
                       snippet(paper_pages_fts, 2, '[', ']', '…', 22),
                       bm25(paper_pages_fts) AS score
                FROM paper_pages_fts
                JOIN papers p ON p.id = paper_pages_fts.paper_id
                WHERE paper_pages_fts MATCH ?
                ORDER BY score ASC
                LIMIT ?;
                """)
            defer { sqlite3_finalize(pageStmt) }
            bindText(pageStmt, 1, ftsQuery)
            sqlite3_bind_int(pageStmt, 2, Int32(max(1, limit * 2)))
            while sqlite3_step(pageStmt) == SQLITE_ROW {
                let paper = Self.decodePaper(from: pageStmt)
                let pageNum = Int(sqlite3_column_int(pageStmt, 18))
                let snippet = Self.columnText(pageStmt, 19) ?? ""
                let score = sqlite3_column_double(pageStmt, 20)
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

            // 2b. Trigram page-level match for Chinese/CJK queries or symbol substrings
            if Self.containsCJKOrSymbol(trimmed) || bestByPaperID.isEmpty, trimmed.count >= 3 {
                let escaped = "\"" + trimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                let triStmt = try prepareLocked(
                    """
                    SELECT \(Self.prefixedPaperColumns("p")),
                           CAST(paper_pages_trigram.page_number AS INTEGER),
                           snippet(paper_pages_trigram, 2, '[', ']', '…', 22),
                           bm25(paper_pages_trigram) AS score
                    FROM paper_pages_trigram
                    JOIN papers p ON p.id = paper_pages_trigram.paper_id
                    WHERE paper_pages_trigram MATCH ?
                    ORDER BY score ASC
                    LIMIT ?;
                    """)
                defer { sqlite3_finalize(triStmt) }
                bindText(triStmt, 1, escaped)
                sqlite3_bind_int(triStmt, 2, Int32(max(1, limit * 2)))
                while sqlite3_step(triStmt) == SQLITE_ROW {
                    let paper = Self.decodePaper(from: triStmt)
                    let pageNum = Int(sqlite3_column_int(triStmt, 18))
                    let snippet = Self.columnText(triStmt, 19) ?? ""
                    let score = sqlite3_column_double(triStmt, 20)
                    if bestByPaperID[paper.id] == nil {
                        bestByPaperID[paper.id] = LibrarySearchResult(
                            paper: paper,
                            matchedPage: pageNum,
                            snippet: snippet,
                            rank: score
                        )
                    }
                }
            }

            // 3. Fallback substring LIKE match for CJK/punctuation queries that unicode61 tokenizes loosely
            if bestByPaperID.isEmpty {
                let likePattern = "%\(trimmed)%"
                let likeStmt = try prepareLocked(
                    """
                    SELECT \(Self.paperColumns) FROM papers
                    WHERE title LIKE ? OR authors_text LIKE ? OR tags_text LIKE ? OR abstract_text LIKE ? OR notes LIKE ?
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

    /// Converts arbitrary user/agent search input into a safe FTS5 prefix query without throwing FTS syntax errors.
    public static func buildFTSQuery(_ raw: String) -> String? {
        let tokens =
            raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " AND ")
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

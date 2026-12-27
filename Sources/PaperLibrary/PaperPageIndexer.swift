import Foundation
import PaperCore

/// Indexes a PDF's page text and structure (hierarchical outline) off `@MainActor` using isolated
/// display-list-free MuPDF readers so background indexing never contends with viewer rendering or capture.
/// Commits Stage 0 (`[priorityPage]`) FIRST in `< 15ms` before loading outline, follows dynamic page jumps
/// via `priorityPageProvider`, and pipelines parallel Stage 2 extraction with stepped SQLite commits.
/// Lock-protected checkout/return pool of dedicated 8 MB `MuPDFEngineBox`es for background indexing.
/// Keeps background indexing 100% isolated from the viewer's engine, avoids concurrent multi-test
/// store contention (`duplicate fz_icc_link`), and reuses warmed CJK CMap tables across book opens.
private final class IndexerEnginePool: @unchecked Sendable {
    static let shared = IndexerEnginePool()
    private let lock = NSLock()
    private var idle: [MuPDFEngineBox] = []
    private let maxIdle = 4
    private var didSchedulePrewarm = false

    func checkout() -> MuPDFEngineBox? {
        if let reused = lock.withLock({ idle.isEmpty ? nil : idle.removeLast() }) {
            return reused
        }
        return try? MuPDFEngineBox(maxStoreBytes: 8 * 1024 * 1024)
    }

    func checkin(_ engine: MuPDFEngineBox) {
        lock.withLock {
            if idle.count < maxIdle {
                idle.append(engine)
            }
        }
    }

    func prewarmIfNeeded() {
        let shouldStart: Bool = lock.withLock {
            guard !didSchedulePrewarm && idle.isEmpty else { return false }
            didSchedulePrewarm = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let engine = try? MuPDFEngineBox(maxStoreBytes: 8 * 1024 * 1024) else { return }
            Self.warmStTextAndCJKCMaps(on: engine)
            self.checkin(engine)
        }
    }

    /// Runs a tiny byte-exact 1-page synthetic PDF (with valid Type0/CIDFont FontDescriptor, UniGB-UCS2-H
    /// CJK CMap, standard Type1 font, and RGB/CMYK color ops) through the pooled engine so MuPDF's
    /// FreeType/HarfBuzz, ICC/CMS colorspace context, PDF parser, stext device, and CJK CMap tables are
    /// resident with 0 stderr warnings before the user opens their first cold textbook.
    private static func warmStTextAndCJKCMaps(on engine: MuPDFEngineBox) {
        let streamBody = "0 0 0 rg 0 0 0 1 k BT /F1 12 Tf <4E2D6587> Tj /F2 12 Tf (Hi) Tj ET\n"
        let objects: [String] = [
            "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n",
            "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n",
            "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /Font << /F1 4 0 R /F2 7 0 R >> >> /Contents 8 0 R >> endobj\n",
            "4 0 obj << /Type /Font /Subtype /Type0 /BaseFont /STSong-Light /Encoding /UniGB-UCS2-H /DescendantFonts [5 0 R] >> endobj\n",
            "5 0 obj << /Type /Font /Subtype /CIDFontType0 /BaseFont /STSong-Light /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 2 >> /FontDescriptor 6 0 R /DW 1000 >> endobj\n",
            "6 0 obj << /Type /FontDescriptor /FontName /STSong-Light /Flags 4 /FontBBox [-250 -250 1000 1000] /ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 700 /StemV 80 >> endobj\n",
            "7 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n",
            "8 0 obj << /Length \(streamBody.utf8.count) >> stream\n\(streamBody)endstream endobj\n",
        ]
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = []
        offsets.reserveCapacity(objects.count)
        for obj in objects {
            offsets.append(pdf.count)
            pdf.append(contentsOf: obj.utf8)
        }
        let xrefOffset = pdf.count
        var trailer = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for off in offsets {
            let digits = String(off)
            let padded = String(repeating: "0", count: max(0, 10 - digits.count)) + digits
            trailer += "\(padded) 00000 n \n"
        }
        trailer += "trailer << /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n"
        pdf.append(contentsOf: trailer.utf8)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_prewarm_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        guard (try? pdf.write(to: tempURL)) != nil else { return }
        if let extractor = try? MuPDFTextExtractor(fileURL: tempURL, engine: engine) {
            _ = try? extractor.extractText(pageIndex: 0)
        }
    }
}

public enum PaperPageIndexer {
    /// Asynchronously warms 1 isolated 8 MB `MuPDFEngineBox` on `.utility` QoS so the first
    /// cold PDF opened avoids MuPDF context/handler initialization overhead on Stage 0.
    public static func prewarmEnginePool() {
        IndexerEnginePool.shared.prewarmIfNeeded()
    }

    @discardableResult
    public static func ensureIndexed(
        paper: LibraryPaper,
        pipeline: MuPDFRenderPipeline,
        store: PaperLibraryStore,
        priorityPage: Int = 1,
        batchSize: Int = 48,
        onBatchCommitted: (@Sendable ([Int]) -> Void)? = nil,
        priorityPageProvider: (@Sendable () -> Int)? = nil,
        preloadedOutline: [PDFOutlineItem]? = nil
    ) async throws -> Int {
        let totalPages = pipeline.pageCount
        guard totalPages > 0 else { return 0 }

        // Fast skip: if already 100% indexed AND outline exists, avoid spawning MuPDFTextExtractor entirely (<0.2ms).
        let existingPaper = try? store.findPaper(byID: paper.id)
        var existingOutline = (try? store.outlineNodes(paperID: paper.id)) ?? []
        let existingCount = (try? store.indexedPageCount(paperID: paper.id)) ?? 0
        if existingPaper != nil && existingCount >= totalPages && !existingOutline.isEmpty {
            return existingCount
        }

        // Only upsert paper metadata before Stage 0 if the FK row does not yet exist (saves a WAL commit on hot open).
        if existingPaper == nil {
            try store.upsertPapers([
                LibraryPaper(
                    id: paper.id,
                    sourceKind: paper.sourceKind,
                    sourceItemKey: paper.sourceItemKey,
                    sourceAttachmentKey: paper.sourceAttachmentKey,
                    pdfPath: paper.pdfPath,
                    resolvedPDFPath: paper.resolvedPDFPath,
                    title: paper.title,
                    authors: paper.authors,
                    year: paper.year,
                    venue: paper.venue,
                    doi: paper.doi,
                    abstractText: paper.abstractText,
                    tags: paper.tags,
                    notes: paper.notes,
                    pageCount: totalPages,
                    indexedPageCount: paper.indexedPageCount,
                    sourceVersion: paper.sourceVersion,
                    updatedAt: paper.updatedAt
                )
            ])
        }

        // Lazily open primary isolated text handle backed by a checked-out indexer engine
        // (exclusive per worker -> zero lock contention; returned to pool on exit so CJK CMap tables stay warm).
        var checkedOutEngines: [MuPDFEngineBox] = []
        var primaryExtractor: MuPDFTextExtractor?
        var stage2Workers: [MuPDFTextExtractor] = []
        defer {
            // Drop ALL extractors before returning engines so documents close cleanly before engine reuse.
            stage2Workers.removeAll()
            primaryExtractor = nil
            for engine in checkedOutEngines {
                IndexerEnginePool.shared.checkin(engine)
            }
        }
        func checkoutWorkerExtractor() -> MuPDFTextExtractor? {
            if let engine = IndexerEnginePool.shared.checkout(),
                let ext = try? MuPDFTextExtractor(fileURL: pipeline.fileURL, engine: engine)
            {
                checkedOutEngines.append(engine)
                return ext
            }
            return try? pipeline.makeIsolatedTextExtractor()
        }
        func ensurePrimaryExtractor() -> MuPDFTextExtractor? {
            if let existing = primaryExtractor { return existing }
            let ext = checkoutWorkerExtractor()
            primaryExtractor = ext
            return ext
        }

        let alreadyIndexed: Set<Int> =
            existingCount == 0 ? [] : ((try? store.indexedPageNumbers(paperID: paper.id)) ?? [])
        if alreadyIndexed.count >= totalPages {
            if existingOutline.isEmpty {
                let rawOutline: [PDFOutlineItem]
                if let preloadedOutline {
                    rawOutline = preloadedOutline
                } else if let ext = ensurePrimaryExtractor() {
                    rawOutline = (try? ext.outline()) ?? []
                } else {
                    rawOutline = (try? await pipeline.outline()) ?? []
                }
                let structured = buildOutlineNodes(from: rawOutline, pageCount: totalPages)
                if !structured.isEmpty {
                    try store.replaceOutline(paperID: paper.id, nodes: structured)
                } else {
                    let allPages = (try? store.readPages(paperID: paper.id, startPage: 1, endPage: totalPages)) ?? []
                    let heuristic = synthesizeHeuristicOutline(from: allPages, pageCount: totalPages)
                    if !heuristic.isEmpty {
                        try store.replaceOutline(paperID: paper.id, nodes: heuristic)
                    }
                }
            }
            return alreadyIndexed.count
        }

        var remaining = Set(1...totalPages)
        remaining.subtract(alreadyIndexed)
        var newlyIndexedCount = 0

        func livePriorityPage() -> Int {
            let raw = priorityPageProvider?() ?? priorityPage
            return min(max(1, raw), totalPages)
        }

        // STAGE 0 FIRST (<15ms SLA): extract and commit ONLY the current viewport page BEFORE touching outline.
        // If the viewer has already compiled a display list for stage0Page, reuse its cached stext (~0.02–0.1ms)
        // without even opening MuPDFTextExtractor yet!
        try Task.checkCancellation()
        let stage0Candidate = livePriorityPage()
        let stage0Page: Int
        if remaining.contains(stage0Candidate) {
            stage0Page = stage0Candidate
        } else if let nearest = nearestPage(in: remaining, to: stage0Candidate) {
            stage0Page = nearest
        } else {
            return alreadyIndexed.count
        }
        remaining.remove(stage0Page)

        let stage0Text: String
        if await pipeline.session.cachedDisplayList(for: stage0Page - 1) != nil,
            let cachedText = try? await pipeline.extractText(pageIndex: stage0Page - 1)
        {
            stage0Text = cachedText
        } else {
            stage0Text = await extractSinglePage(
                pageNumber: stage0Page,
                extractor: ensurePrimaryExtractor(),
                pipeline: pipeline
            )
        }
        try Task.checkCancellation()
        try store.upsertPagesBatch(
            paperID: paper.id,
            pages: [PaperPageChunk(pageNumber: stage0Page, text: stage0Text)],
            totalPageCount: totalPages,
            insertOnly: true
        )
        newlyIndexedCount += 1
        onBatchCommitted?([stage0Page])

        // Persist embedded PDF outline immediately AFTER Stage 0 is already searchable.
        // Reuse viewer-preloaded outline when available to avoid re-parsing 600+ outline nodes (~12ms saved).
        var hasEmbeddedOutline = !existingOutline.isEmpty
        if existingOutline.isEmpty {
            let rawOutline: [PDFOutlineItem]
            if let preloadedOutline {
                rawOutline = preloadedOutline
            } else if let ext = ensurePrimaryExtractor() {
                rawOutline = (try? ext.outline()) ?? []
            } else {
                rawOutline = (try? await pipeline.outline()) ?? []
            }
            let structured = buildOutlineNodes(from: rawOutline, pageCount: totalPages)
            if !structured.isEmpty {
                try store.replaceOutline(paperID: paper.id, nodes: structured)
                existingOutline = structured
                hasEmbeddedOutline = true
            }
        } else if let preloadedOutline, preloadedOutline.isEmpty {
            // Viewer confirmed no embedded outline (existingOutline may be an early heuristic pass from a prior run).
            hasEmbeddedOutline = false
        }
        if !remaining.isEmpty {
            _ = ensurePrimaryExtractor()
        }

        // STAGE 1: immediate [livePage ± 1..±2] + p.1 (up to 5 pages).
        if !remaining.isEmpty {
            try Task.checkCancellation()
            let stage1Pages = popNextBatch(
                from: &remaining,
                maxCount: 5,
                priorityPage: livePriorityPage(),
                totalPages: totalPages,
                outline: existingOutline,
                stage1Mode: true
            )
            if !stage1Pages.isEmpty {
                var stage1Batch: [PaperPageChunk] = []
                stage1Batch.reserveCapacity(stage1Pages.count)
                for pNum in stage1Pages {
                    try Task.checkCancellation()
                    let text = await extractSinglePage(
                        pageNumber: pNum,
                        extractor: primaryExtractor,
                        pipeline: pipeline
                    )
                    stage1Batch.append(PaperPageChunk(pageNumber: pNum, text: text))
                }
                try store.upsertPagesBatch(
                    paperID: paper.id,
                    pages: stage1Batch,
                    totalPageCount: totalPages,
                    insertOnly: true
                )
                newlyIndexedCount += stage1Batch.count
                onBatchCommitted?(stage1Batch.map(\.pageNumber))

                // For bookmark-free PDFs, publish an early heuristic outline right after Stage 1 if headings exist.
                if !hasEmbeddedOutline && !remaining.isEmpty {
                    let partialPages =
                        (try? store.readPages(paperID: paper.id, startPage: 1, endPage: totalPages)) ?? []
                    let earlyHeuristic = synthesizeHeuristicOutline(from: partialPages, pageCount: totalPages)
                    if !earlyHeuristic.isEmpty {
                        try? store.replaceOutline(paperID: paper.id, nodes: earlyHeuristic)
                    }
                }
                await Task.yield()
            }
        }

        // STAGE 2: Dynamic jump-following + parallel multi-extractor extraction pipelined with SQLite commits.
        if !remaining.isEmpty {
            let requestedSteady = max(1, batchSize)
            let firstStage2Size = min(24, requestedSteady)
            let steadyStage2Size = requestedSteady

            if let primary = primaryExtractor {
                stage2Workers.append(primary)
                if remaining.count >= 12 {
                    let targetWorkers = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
                    if targetWorkers > 1 {
                        // Give each Stage 2 worker its own exclusive checked-out engine so parallel extraction has
                        // zero cross-worker `fz_locks_context` contention while reusing warmed CMap tables.
                        for _ in 1..<targetWorkers {
                            if let extra = checkoutWorkerExtractor() {
                                stage2Workers.append(extra)
                            }
                        }
                    }
                }
            }

            var stage2BatchIndex = 0
            var didPublishStage2EarlyHeuristic = false
            let earlyOutlineThreshold = min(totalPages, 60)
            var pendingCommitTask: Task<Int, any Error>?

            do {
                while !remaining.isEmpty {
                    try Task.checkCancellation()
                    let desiredSize = (stage2BatchIndex == 0) ? firstStage2Size : steadyStage2Size
                    stage2BatchIndex += 1

                    let batchPages = popNextBatch(
                        from: &remaining,
                        maxCount: desiredSize,
                        priorityPage: livePriorityPage(),
                        totalPages: totalPages,
                        outline: existingOutline,
                        stage1Mode: false
                    )
                    guard !batchPages.isEmpty else { break }

                    let extractedBatch: [PaperPageChunk]
                    if stage2Workers.count > 1 && batchPages.count >= 4 {
                        extractedBatch = try await extractBatchInParallel(
                            pageNumbers: batchPages,
                            workers: stage2Workers
                        )
                    } else {
                        var serial: [PaperPageChunk] = []
                        serial.reserveCapacity(batchPages.count)
                        for pNum in batchPages {
                            try Task.checkCancellation()
                            let text = await extractSinglePage(
                                pageNumber: pNum,
                                extractor: stage2Workers.first,
                                pipeline: pipeline
                            )
                            serial.append(PaperPageChunk(pageNumber: pNum, text: text))
                        }
                        extractedBatch = serial
                    }

                    // Wait for previous SQLite commit before queuing the next write (serialized commits, pipelined with extraction).
                    if let prevCommit = pendingCommitTask {
                        newlyIndexedCount += try await prevCommit.value
                        pendingCommitTask = nil
                    }

                    // For bookmark-free PDFs, trigger an early heuristic outline pass once ~60 pages are committed
                    // so readers gain early chapter navigation without waiting for page 602.
                    if !hasEmbeddedOutline && !didPublishStage2EarlyHeuristic
                        && (alreadyIndexed.count + newlyIndexedCount) >= earlyOutlineThreshold
                    {
                        didPublishStage2EarlyHeuristic = true
                        let partialPages =
                            (try? store.readPages(paperID: paper.id, startPage: 1, endPage: totalPages)) ?? []
                        let earlyHeuristic = synthesizeHeuristicOutline(from: partialPages, pageCount: totalPages)
                        if !earlyHeuristic.isEmpty {
                            try? store.replaceOutline(paperID: paper.id, nodes: earlyHeuristic)
                        }
                    }

                    let batchToWrite = extractedBatch
                    let paperID = paper.id
                    pendingCommitTask = Task.detached(priority: .utility) {
                        try Task.checkCancellation()
                        try store.upsertPagesBatch(
                            paperID: paperID,
                            pages: batchToWrite,
                            totalPageCount: totalPages,
                            insertOnly: true
                        )
                        onBatchCommitted?(batchToWrite.map(\.pageNumber))
                        return batchToWrite.count
                    }
                    await Task.yield()
                }

                if let finalCommit = pendingCommitTask {
                    newlyIndexedCount += try await finalCommit.value
                    pendingCommitTask = nil
                }
            } catch {
                pendingCommitTask?.cancel()
                throw error
            }
        }

        // Synthesize final full-book Chinese/English heuristic outline for bookmark-free PDFs.
        if !hasEmbeddedOutline {
            let allPages = (try? store.readPages(paperID: paper.id, startPage: 1, endPage: totalPages)) ?? []
            let heuristic = synthesizeHeuristicOutline(from: allPages, pageCount: totalPages)
            if !heuristic.isEmpty {
                try store.replaceOutline(paperID: paper.id, nodes: heuristic)
            }
        }

        // Refresh SQLite planner stats once bulk indexing completes.
        try? store.optimize()

        return alreadyIndexed.count + newlyIndexedCount
    }

    private static func extractSinglePage(
        pageNumber: Int,
        extractor: MuPDFTextExtractor?,
        pipeline: MuPDFRenderPipeline
    ) async -> String {
        if let extractor {
            return (try? extractor.extractText(pageIndex: pageNumber - 1)) ?? ""
        }
        return (try? await pipeline.extractText(pageIndex: pageNumber - 1)) ?? ""
    }

    private static func extractBatchInParallel(
        pageNumbers: [Int],
        workers: [MuPDFTextExtractor]
    ) async throws -> [PaperPageChunk] {
        let workerCount = min(workers.count, pageNumbers.count)
        let slices = partitionEvenly(pageNumbers, into: workerCount)
        return try await withThrowingTaskGroup(of: [(Int, PaperPageChunk)].self) { group in
            for (workerIdx, slice) in slices.enumerated() where !slice.isEmpty {
                let worker = workers[workerIdx]
                group.addTask(priority: .utility) {
                    var out: [(Int, PaperPageChunk)] = []
                    out.reserveCapacity(slice.count)
                    for (origIdx, pageNumber) in slice {
                        try Task.checkCancellation()
                        let text = (try? worker.extractText(pageIndex: pageNumber - 1)) ?? ""
                        out.append((origIdx, PaperPageChunk(pageNumber: pageNumber, text: text)))
                    }
                    return out
                }
            }

            var ordered = [PaperPageChunk?](repeating: nil, count: pageNumbers.count)
            for try await partial in group {
                for (origIdx, chunk) in partial {
                    ordered[origIdx] = chunk
                }
            }
            return ordered.compactMap { $0 }
        }
    }

    private static func partitionEvenly(_ items: [Int], into buckets: Int) -> [[(Int, Int)]] {
        guard buckets > 0 else { return [] }
        var result = [[(Int, Int)]](repeating: [], count: buckets)
        for (idx, page) in items.enumerated() {
            result[idx % buckets].append((idx, page))
        }
        return result
    }

    private static func nearestPage(in remaining: Set<Int>, to target: Int) -> Int? {
        remaining.min { a, b in
            let da = abs(a - target)
            let db = abs(b - target)
            return da != db ? da < db : a < b
        }
    }

    /// Dynamically pops the next batch prioritizing `[livePage, livePage ± 1..±2, p.1]`,
    /// extended `±3..±5` neighborhood, active chapter pages (when outline exists), front matter, then reading order.
    private static func popNextBatch(
        from remaining: inout Set<Int>,
        maxCount: Int,
        priorityPage: Int,
        totalPages: Int,
        outline: [PaperOutlineNode],
        stage1Mode: Bool
    ) -> [Int] {
        guard !remaining.isEmpty, maxCount > 0 else { return [] }
        let center = min(max(1, priorityPage), totalPages)
        var picked: [Int] = []
        picked.reserveCapacity(min(maxCount, remaining.count))

        func take(_ page: Int) {
            guard picked.count < maxCount, page >= 1, page <= totalPages else { return }
            if remaining.remove(page) != nil {
                picked.append(page)
            }
        }

        // 1. Live viewport page & immediate ±1..±2 neighborhood + p.1
        take(center)
        for delta in 1...2 {
            take(center + delta)
            take(center - delta)
        }
        take(1)
        if picked.count >= maxCount || remaining.isEmpty { return picked }

        // 2. Extended ±3..±5 window
        for delta in 3...5 {
            take(center + delta)
            take(center - delta)
        }
        if picked.count >= maxCount || remaining.isEmpty { return picked }

        // 3. Active chapter pages around live viewport (when not in compact Stage 1)
        if !stage1Mode, !outline.isEmpty {
            let minLevel = outline.map(\.level).min() ?? 0
            let chapterLevel =
                (outline.filter { $0.level == minLevel }.count < 8 && outline.contains { $0.level == minLevel + 1 })
                ? (minLevel + 1)
                : minLevel
            if let activeChapter = outline.last(where: {
                $0.level == chapterLevel && $0.startPage <= center && center <= $0.endPage
            }) {
                for p in center...activeChapter.endPage {
                    take(p)
                    if picked.count >= maxCount { return picked }
                }
                if activeChapter.startPage < center {
                    for p in activeChapter.startPage..<center {
                        take(p)
                        if picked.count >= maxCount { return picked }
                    }
                }
            }
        }

        // 4. Front matter (pp.1–10)
        for p in 1...min(10, totalPages) {
            take(p)
            if picked.count >= maxCount { return picked }
        }

        // 5. Remaining pages in ascending reading order
        if picked.count < maxCount && !remaining.isEmpty {
            let needed = maxCount - picked.count
            for p in remaining.sorted().prefix(needed) {
                remaining.remove(p)
                picked.append(p)
            }
        }
        return picked
    }

    /// Computes staged commit sizes: 1 page (instant priority page), up to 5 pages (neighborhood + p.1), then steady batches.
    public static func stagedBatchSizes(for totalRemaining: Int, steadyBatchSize: Int = 18) -> [Int] {
        guard totalRemaining > 0 else { return [] }
        let steady = max(1, steadyBatchSize)
        var remaining = totalRemaining
        var sizes: [Int] = []

        let stage0 = min(remaining, 1)
        sizes.append(stage0)
        remaining -= stage0

        if remaining > 0 {
            let stage1 = min(remaining, 5)
            sizes.append(stage1)
            remaining -= stage1
        }

        while remaining > 0 {
            let next = min(remaining, steady)
            sizes.append(next)
            remaining -= next
        }
        return sizes
    }

    /// Computes priority page ordering: viewport page first, then immediate ±2 neighborhood + p.1,
    /// then extended ±3..±5 window + front matter, then remaining document pages.
    public static func priorityPageOrder(
        totalPages: Int,
        priorityPage: Int,
        skipping alreadyIndexed: Set<Int> = []
    ) -> [Int] {
        guard totalPages > 0 else { return [] }
        let clampedCenter = min(max(1, priorityPage), totalPages)
        var seen = alreadyIndexed
        var order: [Int] = []
        order.reserveCapacity(max(0, totalPages - alreadyIndexed.count))

        func appendIfNeeded(_ page: Int) {
            guard page >= 1 && page <= totalPages, !seen.contains(page) else { return }
            seen.insert(page)
            order.append(page)
        }

        appendIfNeeded(clampedCenter)
        for delta in 1...2 {
            appendIfNeeded(clampedCenter + delta)
            appendIfNeeded(clampedCenter - delta)
        }
        appendIfNeeded(1)
        for delta in 3...5 {
            appendIfNeeded(clampedCenter + delta)
            appendIfNeeded(clampedCenter - delta)
        }
        for page in 1...min(10, totalPages) {
            appendIfNeeded(page)
        }
        for page in 1...totalPages {
            appendIfNeeded(page)
        }
        return order
    }

    // MARK: - Outline Construction & Fast Heuristic Chinese/English Heading Synthesis

    /// Converts MuPDF flat outline entries into structured `PaperOutlineNode` items with inclusive `startPage...endPage` spans.
    /// Inherits missing `pageIndex` on parent Part nodes from their first valid child and ignores non-monotonic trailing bookmarks.
    public static func buildOutlineNodes(from rawItems: [PDFOutlineItem], pageCount: Int) -> [PaperOutlineNode] {
        guard pageCount > 0, !rawItems.isEmpty else { return [] }

        var valid: [(level: Int, title: String, startPage: Int)] = []
        valid.reserveCapacity(rawItems.count)

        for i in rawItems.indices {
            let item = rawItems[i]
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let itemLevel = max(0, item.level)

            let resolvedPageIdx: Int?
            if let direct = item.pageIndex {
                resolvedPageIdx = direct
            } else {
                // Inherit first descendant's pageIndex so Part dividers without direct PDF destinations remain intact.
                var inherited: Int?
                for j in (i + 1)..<rawItems.count {
                    if max(0, rawItems[j].level) <= itemLevel { break }
                    if let childPage = rawItems[j].pageIndex {
                        inherited = childPage
                        break
                    }
                }
                resolvedPageIdx = inherited
            }
            guard let pageIdx = resolvedPageIdx else { continue }
            let start = min(max(1, pageIdx + 1), pageCount)
            valid.append((level: itemLevel, title: title, startPage: start))
        }
        guard !valid.isEmpty else { return [] }

        var nodes: [PaperOutlineNode] = []
        nodes.reserveCapacity(valid.count)
        for i in 0..<valid.count {
            let current = valid[i]
            var endPage = pageCount
            for j in (i + 1)..<valid.count {
                if valid[j].level <= current.level {
                    let nextStart = valid[j].startPage
                    // Ignore out-of-order/non-monotonic bookmarks (e.g., trailing Cover p.1) so late chapters keep full span.
                    guard nextStart >= current.startPage else { continue }
                    endPage = max(current.startPage, nextStart > current.startPage ? nextStart - 1 : nextStart)
                    break
                }
            }
            nodes.append(
                PaperOutlineNode(
                    orderIndex: i,
                    level: current.level,
                    title: current.title,
                    startPage: current.startPage,
                    endPage: min(pageCount, max(current.startPage, endPage))
                )
            )
        }
        return nodes
    }

    // Pre-compiled static regexes + O(1) first-scalar dispatch sets (drops 602-page synthesis from ~220ms to <15ms).
    private static let enChapterRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(?:Chapter|Part)\s+([0-9]+|[IVXLC]+)(?:\s*[:.\-–—]?\s*.+)?$"#,
        options: [.caseInsensitive]
    )
    private static let zhChapterRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^第\s*([0-9]+|[一二三四五六七八九十百零〇]+)\s*([章节篇部])(?:[\s\u3000]*\S.*)?$"#
    )
    private static let enAppendixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^Appendix\s+[A-Z0-9]+(?:\s*[:.\-–—]?\s*.+)?$"#,
        options: [.caseInsensitive]
    )
    private static let zhAppendixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^附录\s*[A-Z0-9一二三四五六七八九十]*(?:[\s\u3000]*[:：.\-–—]?[\s\u3000]*\S.*)?$"#
    )
    private static let sectionSymbolRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^§\s*(\d{1,2}(?:\.\d{1,2}){0,2})\s+([^\t]{1,80})$"#
    )
    private static let appendixSubRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^([A-Z]\.\d{1,2}(?:\.\d{1,2})?)\s+([A-Za-z\p{Han}][^\t]{1,80})$"#
    )
    private static let numberedSectionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(\d{1,2}(?:\.\d{1,2}){0,3})\.?\s+([A-Za-z\p{Han}][^\t]{0,80})$"#
    )

    private static let enSpecialSections: Set<String> = [
        "abstract", "introduction", "related work", "methodology", "method",
        "experiments", "evaluation", "discussion", "conclusion", "conclusions",
        "references", "bibliography", "acknowledgments", "summary", "exercises",
    ]
    private static let zhBackMatterHeadings: Set<String> = [
        "前言", "序言", "绪论", "目录", "参考文献", "索引", "致谢",
    ]
    private static let zhChapterEndHeadings: Set<String> = [
        "本章小结", "小结", "习题", "练习", "练习题", "思考题",
    ]

    /// Heuristic section heading extractor for bookmark-free papers and books (English & Chinese CS textbooks).
    /// Uses a zero-allocation UTF-8 line scan and O(1) first-scalar dispatch before touching regexes (<15ms on 602p).
    public static func synthesizeHeuristicOutline(from pages: [PaperPageChunk], pageCount: Int) -> [PaperOutlineNode] {
        guard pageCount > 0, !pages.isEmpty else { return [] }
        var detected: [PDFOutlineItem] = []
        var seenTitles = Set<String>()
        var lastTopLevelSection = 0
        var activeChapterScope = 0
        let maxHeuristicNodes = 512

        let sortedPages = pages.sorted(by: { $0.pageNumber < $1.pageNumber })
        for chunk in sortedPages {
            let text = chunk.text
            let utf8 = text.utf8
            var cursor = utf8.startIndex
            let end = utf8.endIndex

            while cursor < end {
                var lineEnd = cursor
                while lineEnd < end {
                    let b = utf8[lineEnd]
                    if b == 0x0A || b == 0x0D { break }
                    lineEnd = utf8.index(after: lineEnd)
                }

                // Trim leading/trailing ASCII whitespace and CJK fullwidth space (U+3000 = E3 80 80) in UTF-8.
                var trimStart = cursor
                while trimStart < lineEnd {
                    let b = utf8[trimStart]
                    if b == 0x20 || b == 0x09 {
                        trimStart = utf8.index(after: trimStart)
                    } else if b == 0xE3,
                        let b1Idx = utf8.index(trimStart, offsetBy: 1, limitedBy: lineEnd), b1Idx < lineEnd,
                        let b2Idx = utf8.index(trimStart, offsetBy: 2, limitedBy: lineEnd), b2Idx < lineEnd,
                        utf8[b1Idx] == 0x80 && utf8[b2Idx] == 0x80
                    {
                        trimStart = utf8.index(after: b2Idx)
                    } else {
                        break
                    }
                }
                var trimEnd = lineEnd
                while trimEnd > trimStart {
                    let prev = utf8.index(before: trimEnd)
                    let b = utf8[prev]
                    if b == 0x20 || b == 0x09 {
                        trimEnd = prev
                    } else if b == 0x80,
                        let p2 = utf8.index(trimEnd, offsetBy: -3, limitedBy: trimStart),
                        utf8[p2] == 0xE3,
                        utf8[utf8.index(after: p2)] == 0x80
                    {
                        trimEnd = p2
                    } else {
                        break
                    }
                }

                // Advance cursor past newline(s) for next iteration.
                cursor = lineEnd
                if cursor < end {
                    let nl = utf8[cursor]
                    cursor = utf8.index(after: cursor)
                    if nl == 0x0D && cursor < end && utf8[cursor] == 0x0A {
                        cursor = utf8.index(after: cursor)
                    }
                }

                // Fast UTF-8 pre-filter: skip empty, single-byte, or >240-byte lines without allocating String.
                let byteLen = utf8.distance(from: trimStart, to: trimEnd)
                guard byteLen >= 2, byteLen <= 240 else { continue }

                // Fast first-byte / first-scalar dispatch: skip >92% of textbook body prose lines in ~5ns.
                let firstByte = utf8[trimStart]
                guard isPotentialHeadingStartByte(firstByte, in: utf8, at: trimStart, end: trimEnd) else { continue }

                // Fast last-byte rejection for ASCII sentence punctuation (.,;:?!) before allocating String.
                let lastByte = utf8[utf8.index(before: trimEnd)]
                if isASCIISentenceEndingByte(lastByte) { continue }

                let lineSlice = text[trimStart..<trimEnd]
                guard let lastChar = lineSlice.last, !isSentenceEndingPunctuation(lastChar) else { continue }
                let charCount = lineSlice.count
                guard charCount >= 2, charCount <= 96 else { continue }

                guard let match = matchHeadingLine(String(lineSlice), lastTopLevelSection: lastTopLevelSection) else {
                    continue
                }

                if let topNum = match.topSectionNumber {
                    if topNum > lastTopLevelSection {
                        lastTopLevelSection = topNum
                    }
                    if match.level == 0 {
                        activeChapterScope = topNum
                    }
                }

                // Scope recurring per-chapter headings (小结/习题/Exercises) by chapter so Ch.2..N aren't dropped;
                // dedupe all other headings globally to suppress running page headers.
                let dedupKey: String
                if match.isPerChapterRecurring {
                    dedupKey = "ch\(activeChapterScope):\(match.level):\(match.title.lowercased())"
                } else {
                    dedupKey = "\(match.level):\(match.title.lowercased())"
                }
                guard !seenTitles.contains(dedupKey) else { continue }
                seenTitles.insert(dedupKey)

                detected.append(PDFOutlineItem(level: match.level, pageIndex: chunk.pageNumber - 1, title: match.title))
                if detected.count >= maxHeuristicNodes { break }
            }
            if detected.count >= maxHeuristicNodes { break }
        }

        return buildOutlineNodes(from: detected, pageCount: pageCount)
    }

    @inline(__always)
    private static func isASCIISentenceEndingByte(_ b: UInt8) -> Bool {
        b == 0x2E || b == 0x2C || b == 0x3B || b == 0x3A || b == 0x3F || b == 0x21
    }

    /// Ultra-fast UTF-8 pre-filter matching only the exact leading scalars accepted by `matchHeadingLine`.
    /// Rejects >92% of prose/math/date lines (including 4-digit years like "2026 年11 月13 日") in ~5ns.
    @inline(__always)
    private static func isPotentialHeadingStartByte(
        _ firstByte: UInt8,
        in utf8: String.UTF8View,
        at start: String.UTF8View.Index,
        end: String.UTF8View.Index
    ) -> Bool {
        // ASCII digit '0'...'9' -> must be 1–2 digits followed by '.' or space (rejects 2026 dates / equations).
        if firstByte >= 0x30 && firstByte <= 0x39 {
            var idx = utf8.index(after: start)
            if idx < end, utf8[idx] >= 0x30 && utf8[idx] <= 0x39 {
                idx = utf8.index(after: idx)
            }
            guard idx < end else { return false }
            let sep = utf8[idx]
            return sep == 0x2E || sep == 0x20 || sep == 0x09
        }

        // ASCII letters: Chapter/Part/Appendix, A.1 appendix subsection, or standalone English special sections.
        if (firstByte >= 0x41 && firstByte <= 0x5A) || (firstByte >= 0x61 && firstByte <= 0x7A) {
            let lowerFirst = firstByte | 0x20
            let i1 = utf8.index(after: start)
            guard i1 < end else { return false }
            let b1 = utf8[i1]
            // Appendix subsection "A.1 ..."
            if firstByte >= 0x41 && firstByte <= 0x5A && b1 == 0x2E {
                let i2 = utf8.index(after: i1)
                if i2 < end, utf8[i2] >= 0x30 && utf8[i2] <= 0x39 {
                    return true
                }
            }
            let lowerSecond = (b1 >= 0x41 && b1 <= 0x5A) ? (b1 | 0x20) : b1
            // Chapter / Part / Appendix (requires exact 2-char prefix "ch", "pa", "ap")
            if (lowerFirst == 0x63 && lowerSecond == 0x68)
                || (lowerFirst == 0x70 && lowerSecond == 0x61)
                || (lowerFirst == 0x61 && lowerSecond == 0x70)
            {
                return true
            }
            // English standalone sections (max length 15: "acknowledgments")
            let len = utf8.distance(from: start, to: end)
            guard len <= 16 else { return false }
            switch lowerFirst {
            case 0x61, 0x62, 0x63, 0x64, 0x65, 0x69, 0x6D, 0x72, 0x73:  // a, b, c, d, e, i, m, r, s
                return true
            default:
                return false
            }
        }

        // '§' (U+00A7 = C2 A7)
        if firstByte == 0xC2 {
            let i1 = utf8.index(after: start)
            return i1 < end && utf8[i1] == 0xA7
        }

        // 3-byte CJK lead bytes for: 第 (E7 AC AC), 附 (E9 99 84), 前 (E5 89 8D), 序 (E5 BA 8F),
        // 绪 (E7 BB AA), 目 (E7 9B AE), 参 (E5 8F 82), 索 (E7 B4 A2), 致 (E8 87 B4),
        // 本 (E6 9C AC), 小 (E5 B0 8F), 习 (E4 B9 A0), 练 (E7 BB 83), 思 (E6 80 9D).
        if firstByte >= 0xE4 && firstByte <= 0xE9 {
            guard let i1 = utf8.index(start, offsetBy: 1, limitedBy: end), i1 < end,
                let i2 = utf8.index(start, offsetBy: 2, limitedBy: end), i2 < end
            else { return false }
            let b1 = utf8[i1]
            let b2 = utf8[i2]
            switch (firstByte, b1, b2) {
            case (0xE7, 0xAC, 0xAC),  // 第
                (0xE9, 0x99, 0x84),  // 附
                (0xE5, 0x89, 0x8D),  // 前
                (0xE5, 0xBA, 0x8F),  // 序
                (0xE7, 0xBB, 0xAA),  // 绪
                (0xE7, 0x9B, 0xAE),  // 目
                (0xE5, 0x8F, 0x82),  // 参
                (0xE7, 0xB4, 0xA2),  // 索
                (0xE8, 0x87, 0xB4),  // 致
                (0xE6, 0x9C, 0xAC),  // 本
                (0xE5, 0xB0, 0x8F),  // 小
                (0xE4, 0xB9, 0xA0),  // 习
                (0xE7, 0xBB, 0x83),  // 练
                (0xE6, 0x80, 0x9D):  // 思
                return true
            default:
                return false
            }
        }

        return false
    }

    private struct HeadingMatch {
        let level: Int
        let title: String
        let topSectionNumber: Int?
        let isPerChapterRecurring: Bool
    }

    private static func matchHeadingLine(_ line: String, lastTopLevelSection: Int) -> HeadingMatch? {
        // Reject lines that look like body sentences, citations, URLs, or dot-leader ToC lines.
        if line.contains("....") || line.contains(". . .") || line.contains("……")
            || line.contains("http://") || line.contains("https://")
        {
            return nil
        }
        guard let firstScalar = line.unicodeScalars.first else { return nil }

        // Dispatch strictly by first scalar so each candidate runs at most 1 targeted check.
        switch firstScalar.value {
        case 0x7B2C:  // '第' -> Chinese Chapter/Part/Section
            guard line.count <= 64,
                !line.contains("。"), !line.contains("．"), !line.contains("，"),
                !line.contains("；"), !line.contains("？"),
                let regex = zhChapterRegex,
                let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                let numRange = Range(match.range(at: 1), in: line),
                let unitRange = Range(match.range(at: 2), in: line)
            else { return nil }
            let unit = String(line[unitRange])
            let parsedNum = parseChapterNumber(String(line[numRange]))
            let level = (unit == "节") ? 1 : 0
            return HeadingMatch(
                level: level,
                title: line,
                topSectionNumber: (unit == "章") ? parsedNum : nil,
                isPerChapterRecurring: false
            )

        case 0x9644:  // '附' -> Chinese Appendix
            guard line.count <= 72,
                !line.contains("。"), !line.contains("．"), !line.contains("，"),
                let regex = zhAppendixRegex,
                regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            else { return nil }
            return HeadingMatch(level: 0, title: line, topSectionNumber: nil, isPerChapterRecurring: false)

        case 0x00A7:  // '§' -> Section symbol headings: "§3.2 虚拟存储"
            guard let regex = sectionSymbolRegex,
                let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                let numRange = Range(match.range(at: 1), in: line),
                let titleRange = Range(match.range(at: 2), in: line)
            else { return nil }
            let numberPart = String(line[numRange])
            let titlePart = String(line[titleRange]).trimmingCharacters(in: .whitespaces)
            guard !titlePart.contains("。"), !titlePart.contains("．"),
                titlePart.split(separator: " ").count <= 12
            else { return nil }
            let depth = min(2, max(1, numberPart.filter { $0 == "." }.count))
            let firstNum = Int(numberPart.split(separator: ".").first ?? "")
            return HeadingMatch(
                level: depth,
                title: "§\(numberPart) \(titlePart)",
                topSectionNumber: firstNum,
                isPerChapterRecurring: false
            )

        case 0x524D, 0x5E8F, 0x7EEA, 0x76EE, 0x53C2, 0x7D22, 0x81F4:  // 前 序 绪 目 参 索 致
            if zhBackMatterHeadings.contains(line) {
                return HeadingMatch(level: 0, title: line, topSectionNumber: nil, isPerChapterRecurring: false)
            }
            return nil

        case 0x672C, 0x5C0F, 0x4E60, 0x7EC3, 0x601D:  // 本 小 习 练 思
            if zhChapterEndHeadings.contains(line) {
                return HeadingMatch(level: 1, title: line, topSectionNumber: nil, isPerChapterRecurring: true)
            }
            return nil

        case 0x30...0x39:  // '0'...'9' -> Numbered section headings: "1 Introduction", "1.1 栈", "2.2 k-近邻算法"
            guard let regex = numberedSectionRegex,
                let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                let numRange = Range(match.range(at: 1), in: line),
                let titleRange = Range(match.range(at: 2), in: line)
            else { return nil }

            let numberPart = String(line[numRange])
            let titlePart = String(line[titleRange]).trimmingCharacters(in: .whitespaces)
            guard !titlePart.isEmpty,
                !titlePart.contains("。"), !titlePart.contains("．"),
                !titlePart.contains("？"), !titlePart.contains("！")
            else { return nil }

            let hasCJK = PaperLibraryStore.containsCJK(titlePart)
            if !hasCJK && titlePart.count < 2 { return nil }

            let firstNum = Int(numberPart.split(separator: ".").first ?? "") ?? 0
            guard firstNum >= 1 && firstNum <= 40 else { return nil }

            let lower = titlePart.lowercased()
            if lower.hasPrefix("table ") || lower.hasPrefix("figure ") || lower.hasPrefix("fig.")
                || titlePart.hasPrefix("图") || titlePart.hasPrefix("表")
            {
                return nil
            }
            let wordCount = titlePart.split(separator: " ").count
            guard wordCount <= 12 else { return nil }

            let depth = numberPart.filter { $0 == "." }.count
            if depth == 0 {
                guard firstNum == lastTopLevelSection + 1 || (lastTopLevelSection == 0 && firstNum == 1) else {
                    return nil
                }
                if !hasCJK, let first = titlePart.first, first.isLowercase {
                    return nil
                }
                return HeadingMatch(
                    level: 0,
                    title: "\(numberPart) \(titlePart)",
                    topSectionNumber: firstNum,
                    isPerChapterRecurring: false
                )
            } else {
                guard lastTopLevelSection == 0 || (firstNum >= 1 && firstNum <= lastTopLevelSection + 1) else {
                    return nil
                }
                return HeadingMatch(
                    level: min(depth, 3),
                    title: "\(numberPart) \(titlePart)",
                    topSectionNumber: max(lastTopLevelSection, firstNum),
                    isPerChapterRecurring: false
                )
            }

        case 0x41...0x5A, 0x61...0x7A:  // ASCII letters
            let lower = line.lowercased()

            // Standalone English special sections (O(1) Set lookup, zero regex)
            if line.count <= 16 && enSpecialSections.contains(lower) {
                let recurring = (lower == "summary" || lower == "exercises")
                return HeadingMatch(
                    level: recurring ? 1 : 0,
                    title: line,
                    topSectionNumber: nil,
                    isPerChapterRecurring: recurring
                )
            }

            // English Chapter / Part
            if line.count <= 80 && (lower.hasPrefix("chapter ") || lower.hasPrefix("part ")),
                let regex = enChapterRegex,
                let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                let numRange = Range(match.range(at: 1), in: line)
            {
                let parsedNum = parseChapterNumber(String(line[numRange]))
                return HeadingMatch(
                    level: 0,
                    title: line,
                    topSectionNumber: parsedNum,
                    isPerChapterRecurring: false
                )
            }

            // English Appendix
            if line.count <= 72 && lower.hasPrefix("appendix "),
                let regex = enAppendixRegex,
                regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            {
                return HeadingMatch(level: 0, title: line, topSectionNumber: nil, isPerChapterRecurring: false)
            }

            // Appendix lettered subsections: "A.1 Setup", "C.8 摘要协议"
            if firstScalar.value <= 0x5A,
                line.count >= 5,
                line[line.index(after: line.startIndex)] == ".",
                let regex = appendixSubRegex,
                let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                let numRange = Range(match.range(at: 1), in: line),
                let titleRange = Range(match.range(at: 2), in: line)
            {
                let numberPart = String(line[numRange])
                let titlePart = String(line[titleRange]).trimmingCharacters(in: .whitespaces)
                guard !titlePart.contains("。"), !titlePart.contains("．"),
                    titlePart.split(separator: " ").count <= 12
                else { return nil }
                let depth = min(2, numberPart.filter { $0 == "." }.count)
                return HeadingMatch(
                    level: depth,
                    title: "\(numberPart) \(titlePart)",
                    topSectionNumber: nil,
                    isPerChapterRecurring: false
                )
            }

            return nil

        default:
            return nil
        }
    }

    private static func isSentenceEndingPunctuation(_ ch: Character) -> Bool {
        switch ch {
        case ".", ",", ";", ":", "?", "!", "。", "．", "，", "；", "：", "？", "！", "、":
            return true
        default:
            return false
        }
    }

    private static func parseChapterNumber(_ raw: String) -> Int? {
        if let arabic = Int(raw) { return arabic }
        let zhDigits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        ]
        var total = 0
        var current = 0
        var matchedAny = false
        for ch in raw {
            if let d = zhDigits[ch] {
                current = d
                matchedAny = true
            } else if ch == "十" {
                total += (current == 0 ? 1 : current) * 10
                current = 0
                matchedAny = true
            } else if ch == "百" {
                total += (current == 0 ? 1 : current) * 100
                current = 0
                matchedAny = true
            } else {
                return nil
            }
        }
        total += current
        return matchedAny && total > 0 ? total : nil
    }

    /// Resolves an opened PDF against the library store, creating a `.localFile` record if it is not from Zotero.
    public static func resolveOrCreatePaper(
        for fileURL: URL,
        fallbackTitle: String,
        pageCount: Int,
        store: PaperLibraryStore
    ) throws -> LibraryPaper {
        if let existing = try store.findPaper(forPDFURL: fileURL) {
            return existing
        }
        let canonical = LibraryPaper.canonicalPath(fileURL.path)
        let paper = LibraryPaper(
            id: "local:\(stableID(for: canonical))",
            sourceKind: .localFile,
            sourceItemKey: nil,
            sourceAttachmentKey: LibraryPaper.extractZoteroAttachmentKey(from: canonical),
            pdfPath: fileURL.path,
            resolvedPDFPath: canonical,
            title: fallbackTitle,
            pageCount: pageCount
        )
        try store.upsertPapers([paper])
        return paper
    }

    /// Summary returned after scanning a local folder of PDFs into `PaperLibraryStore`.
    public struct LocalFolderImportSummary: Sendable, Equatable {
        public let scannedPDFCount: Int
        public let newlyAddedCount: Int
        public let existingCount: Int

        public init(scannedPDFCount: Int, newlyAddedCount: Int, existingCount: Int) {
            self.scannedPDFCount = scannedPDFCount
            self.newlyAddedCount = newlyAddedCount
            self.existingCount = existingCount
        }
    }

    /// Recursively scans `directoryURL` (bounded depth & count) for PDF files and registers them
    /// as `.localFile` entries without overwriting existing Zotero or already-indexed records.
    public static func importLocalFolder(
        at directoryURL: URL,
        into store: PaperLibraryStore,
        maxDepth: Int = 4,
        maxFiles: Int = 1000
    ) throws -> LocalFolderImportSummary {
        let fm = FileManager.default
        let rootURL = directoryURL.standardizedFileURL
        var pdfURLs: [URL] = []

        func scan(_ dir: URL, depth: Int) {
            guard depth <= maxDepth, pdfURLs.count < maxFiles else { return }
            guard
                let items = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                return
            }
            for item in items.sorted(by: {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }) {
                guard pdfURLs.count < maxFiles else { break }
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if values?.isDirectory == true {
                    scan(item, depth: depth + 1)
                } else if item.pathExtension.lowercased() == "pdf" {
                    pdfURLs.append(item)
                }
            }
        }

        scan(rootURL, depth: 0)

        var newlyAdded: [LibraryPaper] = []
        var existingCount = 0
        for url in pdfURLs {
            if (try? store.findPaper(forPDFURL: url)) != nil {
                existingCount += 1
                continue
            }
            let canonical = LibraryPaper.canonicalPath(url.path)
            let fallbackTitle = url.deletingPathExtension().lastPathComponent
            let paper = LibraryPaper(
                id: "local:\(stableID(for: canonical))",
                sourceKind: .localFile,
                sourceItemKey: nil,
                sourceAttachmentKey: LibraryPaper.extractZoteroAttachmentKey(from: canonical),
                pdfPath: url.path,
                resolvedPDFPath: canonical,
                title: fallbackTitle,
                pageCount: 0
            )
            newlyAdded.append(paper)
        }

        if !newlyAdded.isEmpty {
            try store.upsertPapers(newlyAdded)
        }
        return LocalFolderImportSummary(
            scannedPDFCount: pdfURLs.count,
            newlyAddedCount: newlyAdded.count,
            existingCount: existingCount
        )
    }

    private static func stableID(for path: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

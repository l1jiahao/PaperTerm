import Foundation
import PaperCore

/// Indexes a PDF's structure (hierarchical outline) and page text off `@MainActor` using an isolated
/// display-list-free MuPDF reader so background indexing never contends with viewer rendering or capture.
/// Commits staged batches (`[priorityPage]` first in <15ms, then `[priorityPage ± 2]` + p.1, then steady batches).
public enum PaperPageIndexer {
    @discardableResult
    public static func ensureIndexed(
        paper: LibraryPaper,
        pipeline: MuPDFRenderPipeline,
        store: PaperLibraryStore,
        priorityPage: Int = 1,
        batchSize: Int = 18,
        onBatchCommitted: (@Sendable ([Int]) -> Void)? = nil
    ) async throws -> Int {
        let totalPages = pipeline.pageCount
        guard totalPages > 0 else { return 0 }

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

        // Open a dedicated display-list-free text handle so indexing never contends with the viewer's actor or LRU.
        let isolatedExtractor = try? pipeline.makeIsolatedTextExtractor()

        // 1. Immediately persist embedded PDF outline if not already stored (<10ms).
        var existingOutline = (try? store.outlineNodes(paperID: paper.id)) ?? []
        if existingOutline.isEmpty {
            let rawOutline: [PDFOutlineItem]
            if let isolatedExtractor {
                rawOutline = (try? isolatedExtractor.outline()) ?? []
            } else {
                rawOutline = (try? await pipeline.outline()) ?? []
            }
            let structured = buildOutlineNodes(from: rawOutline, pageCount: totalPages)
            if !structured.isEmpty {
                try store.replaceOutline(paperID: paper.id, nodes: structured)
                existingOutline = structured
            }
        }

        // 2. Skip already-indexed pages so reopening a partially indexed book resumes cleanly.
        let alreadyIndexed = (try? store.indexedPageNumbers(paperID: paper.id)) ?? []
        if alreadyIndexed.count >= totalPages {
            if existingOutline.isEmpty {
                let allPages = (try? store.readPages(paperID: paper.id, startPage: 1, endPage: totalPages)) ?? []
                let heuristic = synthesizeHeuristicOutline(from: allPages, pageCount: totalPages)
                if !heuristic.isEmpty {
                    try store.replaceOutline(paperID: paper.id, nodes: heuristic)
                }
            }
            return alreadyIndexed.count
        }

        // 3. Staged priority-first commits: [priorityPage] (1p, <15ms) -> [priorityPage ± 2 + p.1] (up to 5p) -> steady batches.
        let orderedPages = priorityPageOrder(
            totalPages: totalPages,
            priorityPage: priorityPage,
            skipping: alreadyIndexed
        )
        let batchSizes = stagedBatchSizes(for: orderedPages.count, steadyBatchSize: max(1, batchSize))

        var cursor = 0
        var newlyIndexedCount = 0

        for chunkSize in batchSizes {
            try Task.checkCancellation()
            let end = min(orderedPages.count, cursor + chunkSize)
            guard end > cursor else { break }

            var batch: [PaperPageChunk] = []
            batch.reserveCapacity(end - cursor)
            for pageNumber in orderedPages[cursor..<end] {
                try Task.checkCancellation()
                let text: String
                if let isolatedExtractor {
                    text = (try? isolatedExtractor.extractText(pageIndex: pageNumber - 1)) ?? ""
                } else {
                    text = (try? await pipeline.extractText(pageIndex: pageNumber - 1)) ?? ""
                }
                batch.append(PaperPageChunk(pageNumber: pageNumber, text: text))
            }

            if !batch.isEmpty {
                try store.upsertPagesBatch(
                    paperID: paper.id,
                    pages: batch,
                    totalPageCount: totalPages,
                    insertOnly: true
                )
                newlyIndexedCount += batch.count
                onBatchCommitted?(batch.map(\.pageNumber))
            }
            cursor = end
            await Task.yield()
        }

        // 4. For PDFs lacking embedded bookmarks (common on arXiv & compiled books), synthesize a clean ToC tree.
        if existingOutline.isEmpty {
            let allPages = (try? store.readPages(paperID: paper.id, startPage: 1, endPage: totalPages)) ?? []
            let heuristic = synthesizeHeuristicOutline(from: allPages, pageCount: totalPages)
            if !heuristic.isEmpty {
                try store.replaceOutline(paperID: paper.id, nodes: heuristic)
            }
        }

        return alreadyIndexed.count + newlyIndexedCount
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

        // Stage 0: exact current page first (<15ms commit).
        appendIfNeeded(clampedCenter)
        // Stage 1: immediate ±1..±2 neighborhood + p.1 (title/abstract).
        for delta in 1...2 {
            appendIfNeeded(clampedCenter + delta)
            appendIfNeeded(clampedCenter - delta)
        }
        appendIfNeeded(1)
        // Extended viewport window ±3..±5.
        for delta in 3...5 {
            appendIfNeeded(clampedCenter + delta)
            appendIfNeeded(clampedCenter - delta)
        }
        // Remaining front matter (table of contents / intro).
        for page in 1...min(10, totalPages) {
            appendIfNeeded(page)
        }
        // Remaining pages in reading order.
        for page in 1...totalPages {
            appendIfNeeded(page)
        }
        return order
    }

    /// Converts MuPDF flat outline entries into structured `PaperOutlineNode` items with inclusive `startPage...endPage` spans.
    public static func buildOutlineNodes(from rawItems: [PDFOutlineItem], pageCount: Int) -> [PaperOutlineNode] {
        guard pageCount > 0 else { return [] }
        let valid: [(level: Int, title: String, startPage: Int)] = rawItems.compactMap { item in
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, let pageIdx = item.pageIndex else { return nil }
            let start = min(max(1, pageIdx + 1), pageCount)
            return (level: max(0, item.level), title: title, startPage: start)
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

    /// Heuristic section heading extractor for bookmark-free papers and books (English & Chinese).
    public static func synthesizeHeuristicOutline(from pages: [PaperPageChunk], pageCount: Int) -> [PaperOutlineNode] {
        guard pageCount > 0, !pages.isEmpty else { return [] }
        var detected: [PDFOutlineItem] = []
        var seenTitles = Set<String>()
        var lastTopLevelSection = 0

        for chunk in pages.sorted(by: { $0.pageNumber < $1.pageNumber }) {
            let lines = chunk.text.components(separatedBy: .newlines)
            for rawLine in lines {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.count >= 3, line.count <= 96 else { continue }
                guard let match = matchHeadingLine(line, lastTopLevelSection: lastTopLevelSection) else { continue }
                let dedupKey = "\(match.level):\(match.title.lowercased())"
                guard !seenTitles.contains(dedupKey) else { continue }
                seenTitles.insert(dedupKey)
                if let topNum = match.topSectionNumber, topNum > lastTopLevelSection {
                    lastTopLevelSection = topNum
                }
                detected.append(PDFOutlineItem(level: match.level, pageIndex: chunk.pageNumber - 1, title: match.title))
                if detected.count >= 160 { break }
            }
            if detected.count >= 160 { break }
        }

        return buildOutlineNodes(from: detected, pageCount: pageCount)
    }

    private struct HeadingMatch {
        let level: Int
        let title: String
        let topSectionNumber: Int?
    }

    private static func matchHeadingLine(_ line: String, lastTopLevelSection: Int) -> HeadingMatch? {
        // Reject lines that look like sentences, citations, URLs, or dot-leader ToC lines.
        if line.contains("....") || line.contains("http://") || line.contains("https://") { return nil }
        if line.hasSuffix(".") || line.hasSuffix(",") || line.hasSuffix(";") || line.hasSuffix(":") { return nil }

        // 1. Explicit Chapter / Appendix / Chinese chapter headings
        let chapterPatterns: [(String, Int)] = [
            (#"^(?:Chapter|Part)\s+[0-9IVXLC]+(?:\s*[:.\-–—]?\s*.+)$"#, 0),
            (#"^第[0-9一二三四五六七八九十百]+[章节篇部](?:\s+.+)?$"#, 0),
            (#"^Appendix\s+[A-Z0-9]+(?:\s*[:.\-–—]?\s*.+)?$"#, 0),
            (
                #"^(?:Abstract|Introduction|Related Work|Methodology|Method|Experiments|Evaluation|Discussion|Conclusion|Conclusions|References|Bibliography|Acknowledgments)$"#,
                0
            ),
        ]
        for (pattern, level) in chapterPatterns {
            if line.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return HeadingMatch(level: level, title: line, topSectionNumber: nil)
            }
        }

        // 2. Appendix lettered subsections: "A.1 Setup", "C.8 Summary Protocol"
        let appendixSubPattern = #"^([A-Z]\.\d{1,2}(?:\.\d{1,2})?)\s+([A-Z][^\t]{2,80})$"#
        if let regex = try? NSRegularExpression(pattern: appendixSubPattern),
            let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
            let numRange = Range(match.range(at: 1), in: line),
            let titleRange = Range(match.range(at: 2), in: line)
        {
            let numberPart = String(line[numRange])
            let titlePart = String(line[titleRange]).trimmingCharacters(in: .whitespaces)
            guard titlePart.split(separator: " ").count <= 12 else { return nil }
            let depth = min(2, numberPart.filter { $0 == "." }.count)
            return HeadingMatch(level: depth, title: "\(numberPart) \(titlePart)", topSectionNumber: nil)
        }

        // 3. Numbered section headings: "1 Introduction", "2.1 Method", "3.2.1 Detail"
        let numberedPattern = #"^(\d{1,2}(?:\.\d{1,2}){0,2})\.?\s+([A-Z\p{Han}][^\t]{2,80})$"#
        if let regex = try? NSRegularExpression(pattern: numberedPattern),
            let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
            let numRange = Range(match.range(at: 1), in: line),
            let titleRange = Range(match.range(at: 2), in: line)
        {
            let numberPart = String(line[numRange])
            let titlePart = String(line[titleRange]).trimmingCharacters(in: .whitespaces)
            let firstNum = Int(numberPart.split(separator: ".").first ?? "") ?? 0
            guard firstNum >= 1 && firstNum <= 40 else { return nil }
            let lower = titlePart.lowercased()
            if lower.hasPrefix("table ") || lower.hasPrefix("figure ") || lower.hasPrefix("fig.") { return nil }
            let wordCount = titlePart.split(separator: " ").count
            guard wordCount <= 12 else { return nil }

            let depth = numberPart.filter { $0 == "." }.count
            if depth == 0 {
                // Enforce monotonic top-level section progression (filters table rows like "5 Locate...").
                guard firstNum == lastTopLevelSection + 1 || (lastTopLevelSection == 0 && firstNum == 1) else {
                    return nil
                }
                return HeadingMatch(level: 0, title: "\(numberPart) \(titlePart)", topSectionNumber: firstNum)
            } else {
                // Subsections must belong to the current or immediately following top-level section.
                guard lastTopLevelSection == 0 || (firstNum >= 1 && firstNum <= lastTopLevelSection + 1) else {
                    return nil
                }
                return HeadingMatch(
                    level: min(depth, 2),
                    title: "\(numberPart) \(titlePart)",
                    topSectionNumber: max(lastTopLevelSection, firstNum)
                )
            }
        }

        return nil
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

    private static func stableID(for path: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

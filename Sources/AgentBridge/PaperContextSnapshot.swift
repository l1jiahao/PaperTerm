import Foundation

public struct PaperSelection: Sendable, Codable, Equatable {
    public let page: Int
    public let text: String

    public init(page: Int, text: String) {
        self.page = max(1, page)
        self.text = text
    }
}

public struct PaperImageSelection: Sendable, Codable, Equatable {
    public let page: Int
    public let imagePath: String
    public let x0: Double
    public let y0: Double
    public let x1: Double
    public let y1: Double
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(
        page: Int,
        imagePath: String,
        x0: Double,
        y0: Double,
        x1: Double,
        y1: Double,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        self.page = max(1, page)
        self.imagePath = imagePath
        self.x0 = min(max(x0, 0), 1)
        self.y0 = min(max(y0, 0), 1)
        self.x1 = min(max(x1, self.x0), 1)
        self.y1 = min(max(y1, self.y0), 1)
        self.pixelWidth = max(1, pixelWidth)
        self.pixelHeight = max(1, pixelHeight)
    }
}

public struct OutlinePreviewNode: Sendable, Equatable {
    public let title: String
    public let level: Int
    public let page: Int
    public let endPage: Int?

    public init(title: String, level: Int, page: Int, endPage: Int? = nil) {
        self.title = title
        self.level = max(0, level)
        self.page = max(1, page)
        self.endPage = endPage.map { max(max(1, page), $0) }
    }
}

/// Builds balanced full-book static outline previews (preserving Early/Mid/Late chapters across
/// multi-part or flat 500+ page textbooks) and compact local chapter outlines for volatile turn context.
public enum PaperOutlineFormatter {
    private static let flatChapterHeadingRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:第[0-9一二三四五六七八九十百]+[章节篇部]|(?:Chapter|Part|Appendix)\s+[0-9A-Za-zIVXLC]+|附录\s*[A-Z0-9一二三四五六七八九十]?|\d{1,2}\s+\S)"#,
        options: [.caseInsensitive]
    )

    public static func buildFullBookOutlinePreview(
        nodes: [OutlinePreviewNode],
        maxEntries: Int = 64
    ) -> [String] {
        guard !nodes.isEmpty, maxEntries >= 1 else { return [] }

        let minLevel = nodes.map(\.level).min() ?? 0
        let resolvedEndPages = computeEffectiveEndPages(for: nodes)
        let indexed = nodes.enumerated().map {
            (idx: $0.offset, node: $0.element, endPage: resolvedEndPages[$0.offset])
        }

        let level0 = indexed.filter { $0.node.level == minLevel }
        let level01 = indexed.filter { $0.node.level <= minLevel + 1 }
        let level012 = indexed.filter { $0.node.level <= minLevel + 2 }

        var candidates: [(idx: Int, node: OutlinePreviewNode, endPage: Int?)]
        if level0.count < 8 {
            if level01.count >= 8 || level01.count == indexed.count {
                candidates = level01
            } else if level012.count > level01.count {
                candidates = level012
            } else {
                candidates = level01
            }
        } else {
            if level01.count > level0.count && level01.count <= maxEntries {
                candidates = level01
            } else {
                candidates = level0
            }
        }

        // If a flat-bookmark book puts every section at minLevel and exceeds maxEntries,
        // prefer top-level chapter headings before falling back to stratified sampling.
        if candidates.count > maxEntries && candidates.allSatisfy({ $0.node.level == minLevel }),
            let regex = flatChapterHeadingRegex
        {
            let chapterOnly = candidates.filter { item in
                let t = item.node.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
            }
            if chapterOnly.count >= 4 && chapterOnly.count <= max(4, maxEntries - 1) {
                candidates = chapterOnly
            }
        }

        let needsFooter = (candidates.count < nodes.count || candidates.count > maxEntries) && maxEntries >= 2
        let entryBudget = needsFooter ? maxEntries - 1 : maxEntries

        let selected: [(idx: Int, node: OutlinePreviewNode, endPage: Int?)]
        if candidates.count <= entryBudget {
            selected = candidates
        } else {
            selected = stratifiedSample(candidates, count: entryBudget)
        }

        var lines = selected.map { formatNode($0.node, endPage: $0.endPage, baseLevel: minLevel) }
        if needsFooter {
            lines.append("... (showing \(selected.count)/\(nodes.count) outline entries; call paper_outline for more)")
        }
        return lines
    }

    public static func buildCurrentChapterOutline(
        nodes: [OutlinePreviewNode],
        currentPage: Int,
        maxEntries: Int = 16
    ) -> [String] {
        guard !nodes.isEmpty, maxEntries >= 1 else { return [] }
        let page = max(1, currentPage)
        let minLevel = nodes.map(\.level).min() ?? 0
        let resolvedEndPages = computeEffectiveEndPages(for: nodes)

        let topLevelCount = nodes.filter { $0.level == minLevel }.count
        let hasChildLevel = nodes.contains { $0.level == minLevel + 1 }
        let chapterLevel = (topLevelCount < 8 && hasChildLevel) ? (minLevel + 1) : minLevel

        func findContainingIndex(atLevel targetLevel: Int) -> Int? {
            var matchIdx: Int?
            for i in nodes.indices where nodes[i].level == targetLevel {
                let start = nodes[i].page
                let end = resolvedEndPages[i] ?? Int.max
                if start <= page && page <= end {
                    matchIdx = i
                }
            }
            return matchIdx
        }

        let chapterIdx: Int
        if let idx = findContainingIndex(atLevel: chapterLevel) {
            chapterIdx = idx
        } else if chapterLevel != minLevel, let idx = findContainingIndex(atLevel: minLevel) {
            chapterIdx = idx
        } else if let lastBefore = nodes.indices.last(where: { nodes[$0].page <= page }) {
            chapterIdx = lastBefore
        } else {
            chapterIdx = 0
        }

        let chapterNode = nodes[chapterIdx]
        let baseLevel = chapterNode.level
        var chapterEndIdx = nodes.count
        for i in (chapterIdx + 1)..<nodes.count {
            if nodes[i].level <= baseLevel {
                chapterEndIdx = i
                break
            }
        }

        let subtree = (chapterIdx..<chapterEndIdx).compactMap {
            i -> (idx: Int, node: OutlinePreviewNode, endPage: Int?)? in
            let node = nodes[i]
            guard node.level <= baseLevel + 2 else { return nil }
            return (i, node, resolvedEndPages[i])
        }
        guard !subtree.isEmpty else { return [] }

        let chosen: [(idx: Int, node: OutlinePreviewNode, endPage: Int?)]
        if subtree.count <= maxEntries {
            chosen = subtree
        } else {
            // Always keep chapter root + direct child sections; expand level+2 only within the active section.
            let directChildren = subtree.filter { $0.node.level <= baseLevel + 1 }
            if directChildren.count <= maxEntries {
                var activeSectionIdx: Int?
                for item in directChildren where item.node.level == baseLevel + 1 {
                    let end = item.endPage ?? Int.max
                    if item.node.page <= page && page <= end {
                        activeSectionIdx = item.idx
                    }
                }
                var activeGrandchildIndices = Set<Int>()
                if let secIdx = activeSectionIdx {
                    let remainingSlots = max(0, maxEntries - directChildren.count)
                    var grandchildren: [(idx: Int, dist: Int)] = []
                    for item in subtree where item.idx > secIdx {
                        if item.node.level <= baseLevel + 1 { break }
                        let end = item.endPage ?? item.node.page
                        let dist = (item.node.page <= page && page <= end) ? 0 : abs(item.node.page - page)
                        grandchildren.append((item.idx, dist))
                    }
                    for pick in grandchildren.sorted(by: { $0.dist < $1.dist }).prefix(remainingSlots) {
                        activeGrandchildIndices.insert(pick.idx)
                    }
                }
                chosen = subtree.filter {
                    $0.node.level <= baseLevel + 1 || activeGrandchildIndices.contains($0.idx)
                }
            } else {
                // Even direct sections exceed maxEntries: keep chapter root + window centered on active section.
                let root = directChildren[0]
                let rest = Array(directChildren.dropFirst())
                let activePos = rest.lastIndex(where: { $0.node.page <= page }) ?? 0
                let windowBudget = max(1, maxEntries - 1)
                let half = windowBudget / 2
                var lo = max(0, activePos - half)
                let hi = min(rest.count, lo + windowBudget)
                lo = max(0, hi - windowBudget)
                chosen = [root] + Array(rest[lo..<hi])
            }
        }

        return chosen.map { formatNode($0.node, endPage: $0.endPage, baseLevel: baseLevel) }
    }

    private static func computeEffectiveEndPages(for nodes: [OutlinePreviewNode]) -> [Int?] {
        var result = [Int?](repeating: nil, count: nodes.count)
        for i in nodes.indices {
            if let explicit = nodes[i].endPage {
                result[i] = max(nodes[i].page, explicit)
                continue
            }
            let cur = nodes[i]
            for j in (i + 1)..<nodes.count {
                if nodes[j].level <= cur.level {
                    let nextStart = nodes[j].page
                    if nextStart >= cur.page {
                        result[i] = nextStart > cur.page ? nextStart - 1 : cur.page
                        break
                    }
                }
            }
        }
        return result
    }

    private static func stratifiedSample<T>(_ items: [T], count: Int) -> [T] {
        guard count > 0, !items.isEmpty else { return [] }
        if count >= items.count { return items }
        if count == 1 { return [items[0]] }
        var picked: [T] = []
        picked.reserveCapacity(count)
        var lastIdx = -1
        let maxIndex = items.count - 1
        for k in 0..<count {
            var idx = Int((Double(k) * Double(maxIndex) / Double(count - 1)).rounded())
            if idx <= lastIdx { idx = min(maxIndex, lastIdx + 1) }
            picked.append(items[idx])
            lastIdx = idx
        }
        return picked
    }

    private static func formatNode(_ node: OutlinePreviewNode, endPage: Int?, baseLevel: Int) -> String {
        let relDepth = max(0, min(node.level - baseLevel, 3))
        let indent = String(repeating: "  ", count: relDepth)
        let span: String
        if let end = endPage, end > node.page {
            span = "pp.\(node.page)-\(end)"
        } else {
            span = "p.\(node.page)"
        }
        return "\(indent)- [\(span)] \(node.title)"
    }
}

public struct PaperContextSnapshot: Sendable, Codable, Equatable {
    public let pdfPath: String
    public let documentTitle: String
    public let currentPage: Int
    public let pageCount: Int
    public let selection: PaperSelection?
    public let imageSelection: PaperImageSelection?
    public let imageCaptionContext: String?
    public let selectionContext: String?
    public let currentPageExcerpt: String?
    public let currentSectionPath: [String]
    public let currentSectionPageRange: String?
    public let outlinePreview: [String]
    public let currentChapterOutline: [String]?
    public let indexedPageCount: Int?
    public let adjacentPageContext: String?
    public let paperID: String?
    public let sourceKind: String?
    public let zoteroItemKey: String?
    public let zoteroAttachmentKey: String?
    public let authors: [String]
    public let year: String?
    public let venue: String?
    public let doi: String?
    public let abstractText: String?
    public let tags: [String]
    public let notes: String?
    public let updatedAt: Date

    public init(
        pdfPath: String,
        documentTitle: String,
        currentPage: Int,
        pageCount: Int,
        selection: PaperSelection? = nil,
        imageSelection: PaperImageSelection? = nil,
        imageCaptionContext: String? = nil,
        selectionContext: String? = nil,
        currentPageExcerpt: String? = nil,
        currentSectionPath: [String] = [],
        currentSectionPageRange: String? = nil,
        outlinePreview: [String] = [],
        paperID: String? = nil,
        sourceKind: String? = nil,
        zoteroItemKey: String? = nil,
        zoteroAttachmentKey: String? = nil,
        authors: [String] = [],
        year: String? = nil,
        venue: String? = nil,
        doi: String? = nil,
        abstractText: String? = nil,
        tags: [String] = [],
        notes: String? = nil,
        updatedAt: Date = Date(),
        currentChapterOutline: [String]? = nil,
        indexedPageCount: Int? = nil,
        adjacentPageContext: String? = nil
    ) {
        self.pdfPath = pdfPath
        self.documentTitle = documentTitle
        self.pageCount = max(0, pageCount)
        if pageCount > 0 {
            self.currentPage = min(max(1, currentPage), pageCount)
        } else {
            self.currentPage = 0
        }
        self.selection = selection
        self.imageSelection = imageSelection
        self.imageCaptionContext = imageCaptionContext
        self.selectionContext = selectionContext
        self.currentPageExcerpt = currentPageExcerpt
        self.currentSectionPath = currentSectionPath
        self.currentSectionPageRange = currentSectionPageRange
        self.outlinePreview = outlinePreview
        self.currentChapterOutline = currentChapterOutline
        self.indexedPageCount = indexedPageCount.map { max(0, $0) }
        self.adjacentPageContext = adjacentPageContext
        self.paperID = paperID
        self.sourceKind = sourceKind
        self.zoteroItemKey = zoteroItemKey
        self.zoteroAttachmentKey = zoteroAttachmentKey
        self.authors = authors
        self.year = year
        self.venue = venue
        self.doi = doi
        self.abstractText = abstractText
        self.tags = tags
        self.notes = notes
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case pdfPath, documentTitle, currentPage, pageCount, selection, imageSelection, imageCaptionContext
        case selectionContext
        case currentPageExcerpt, currentSectionPath, currentSectionPageRange, outlinePreview
        case currentChapterOutline, indexedPageCount, adjacentPageContext
        case paperID, sourceKind, zoteroItemKey, zoteroAttachmentKey
        case authors, year, venue, doi, abstractText, tags, notes, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pdfPath = try c.decode(String.self, forKey: .pdfPath)
        self.documentTitle = try c.decode(String.self, forKey: .documentTitle)
        self.currentPage = try c.decode(Int.self, forKey: .currentPage)
        self.pageCount = try c.decode(Int.self, forKey: .pageCount)
        self.selection = try c.decodeIfPresent(PaperSelection.self, forKey: .selection)
        self.imageSelection = try c.decodeIfPresent(PaperImageSelection.self, forKey: .imageSelection)
        self.imageCaptionContext = try c.decodeIfPresent(String.self, forKey: .imageCaptionContext)
        self.selectionContext = try c.decodeIfPresent(String.self, forKey: .selectionContext)
        self.currentPageExcerpt = try c.decodeIfPresent(String.self, forKey: .currentPageExcerpt)
        self.currentSectionPath = try c.decodeIfPresent([String].self, forKey: .currentSectionPath) ?? []
        self.currentSectionPageRange = try c.decodeIfPresent(String.self, forKey: .currentSectionPageRange)
        self.outlinePreview = try c.decodeIfPresent([String].self, forKey: .outlinePreview) ?? []
        self.currentChapterOutline = try c.decodeIfPresent([String].self, forKey: .currentChapterOutline)
        self.indexedPageCount = try c.decodeIfPresent(Int.self, forKey: .indexedPageCount)
        self.adjacentPageContext = try c.decodeIfPresent(String.self, forKey: .adjacentPageContext)
        self.paperID = try c.decodeIfPresent(String.self, forKey: .paperID)
        self.sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind)
        self.zoteroItemKey = try c.decodeIfPresent(String.self, forKey: .zoteroItemKey)
        self.zoteroAttachmentKey = try c.decodeIfPresent(String.self, forKey: .zoteroAttachmentKey)
        self.authors = try c.decodeIfPresent([String].self, forKey: .authors) ?? []
        self.year = try c.decodeIfPresent(String.self, forKey: .year)
        self.venue = try c.decodeIfPresent(String.self, forKey: .venue)
        self.doi = try c.decodeIfPresent(String.self, forKey: .doi)
        self.abstractText = try c.decodeIfPresent(String.self, forKey: .abstractText)
        self.tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes)
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

/// Extracts a tight surrounding paragraph window around the user's selected PDF text,
/// tolerant of PDF line-wrap whitespace differences, CJK line-wraps, and soft hyphens,
/// so the agent answers local questions with 0 tool calls.
public enum PaperSelectionContextExtractor {
    public static func extract(
        pageText: String,
        selectionText: String,
        radius: Int = 800,
        anchorYRatio: Double? = nil
    ) -> String? {
        extractWindow(
            pageText: pageText,
            selectionText: selectionText,
            radius: radius,
            anchorYRatio: anchorYRatio
        )
    }

    public static func extractWindow(
        pageText: String,
        selectionText: String,
        radius: Int = 800,
        anchorYRatio: Double? = nil
    ) -> String? {
        let trimmedPage = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSel = selectionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPage.isEmpty, !trimmedSel.isEmpty else { return nil }

        let clampedAnchor = anchorYRatio.map { min(max($0, 0.0), 1.0) }

        // 1. Direct match (disambiguated by anchorYRatio when repeated on page)
        let directRanges = allRanges(of: trimmedSel, in: trimmedPage, caseInsensitive: false)
        if let best = pickBestRange(directRanges, in: trimmedPage, anchorYRatio: clampedAnchor) {
            return formatWindow(in: trimmedPage, highlightRange: best, radius: radius)
        }

        // 2. Whitespace-collapsed + soft-hyphen-unwrapped match
        let (normPage, mapToOriginal) = normalizeWithIndexMap(trimmedPage, collapseCJKWhitespace: false)
        let (normSel, _) = normalizeWithIndexMap(trimmedSel, collapseCJKWhitespace: false)
        guard !normSel.isEmpty else { return nil }

        let normRanges = allRanges(of: normSel, in: normPage, caseInsensitive: true)
        if let mapped = pickBestMappedRange(
            normRanges,
            normText: normPage,
            map: mapToOriginal,
            originalText: trimmedPage,
            anchorYRatio: clampedAnchor
        ) {
            return formatWindow(in: trimmedPage, highlightRange: mapped, radius: radius)
        }

        // 2b. CJK-newline/whitespace-collapsed match (handles wrapped Chinese terms like "卷积神经\n网络" and "Transformer\n块")
        let (cjkPage, cjkMap) = normalizeWithIndexMap(trimmedPage, collapseCJKWhitespace: true)
        let (cjkSel, _) = normalizeWithIndexMap(trimmedSel, collapseCJKWhitespace: true)
        if !cjkSel.isEmpty {
            let cjkRanges = allRanges(of: cjkSel, in: cjkPage, caseInsensitive: true)
            if let mapped = pickBestMappedRange(
                cjkRanges,
                normText: cjkPage,
                map: cjkMap,
                originalText: trimmedPage,
                anchorYRatio: clampedAnchor
            ) {
                return formatWindow(in: trimmedPage, highlightRange: mapped, radius: radius)
            }
        }

        // 3. Prefix / suffix anchor fallback (lowered to 2 chars for CJK terms like "红黑树" / "页表")
        let searchPage = cjkSel.isEmpty ? normPage : cjkPage
        let searchMap = cjkSel.isEmpty ? mapToOriginal : cjkMap
        let searchSel = cjkSel.isEmpty ? normSel : cjkSel
        let minAnchorLen = containsCJK(searchSel) ? 2 : 8

        let prefixSlice = String(searchSel.prefix(min(48, searchSel.count)))
        if prefixSlice.count >= minAnchorLen {
            let prefixRanges = allRanges(of: prefixSlice, in: searchPage, caseInsensitive: true)
            if let mappedPrefix = pickBestMappedRange(
                prefixRanges,
                normText: searchPage,
                map: searchMap,
                originalText: trimmedPage,
                anchorYRatio: clampedAnchor,
                expandedLength: searchSel.count
            ) {
                return formatWindow(in: trimmedPage, highlightRange: mappedPrefix, radius: radius)
            }
        }

        if searchSel.count > minAnchorLen {
            let suffixSlice = String(searchSel.suffix(min(48, searchSel.count)))
            if suffixSlice.count >= minAnchorLen {
                let suffixRanges = allRanges(of: suffixSlice, in: searchPage, caseInsensitive: true)
                if let mappedSuffix = pickBestMappedRange(
                    suffixRanges,
                    normText: searchPage,
                    map: searchMap,
                    originalText: trimmedPage,
                    anchorYRatio: clampedAnchor,
                    expandedBackwardLength: searchSel.count
                ) {
                    return formatWindow(in: trimmedPage, highlightRange: mappedSuffix, radius: radius)
                }
            }
        }

        // Fallback: anchor around anchorYRatio if available, else return head of page
        if let anchor = clampedAnchor, trimmedPage.count > radius * 2 {
            let center = Int((Double(trimmedPage.count) * anchor).rounded())
            let loOffset = max(0, min(trimmedPage.count - radius * 2, center - radius))
            let start = trimmedPage.index(trimmedPage.startIndex, offsetBy: loOffset)
            let end = trimmedPage.index(start, offsetBy: min(radius * 2, trimmedPage.count - loOffset))
            return String(trimmedPage[start..<end])
        }
        return String(trimmedPage.prefix(radius * 2))
    }

    private static func formatWindow(
        in text: String,
        highlightRange: Range<String.Index>,
        radius: Int
    ) -> String {
        let rawLower =
            text.index(highlightRange.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let rawUpper =
            text.index(highlightRange.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex

        let lower = snapLowerBoundary(in: text, rawLower: rawLower, limitUpper: highlightRange.lowerBound)
        let upper = snapUpperBoundary(in: text, rawUpper: rawUpper, limitLower: highlightRange.upperBound)

        let before = String(text[lower..<highlightRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = String(text[highlightRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(text[highlightRange.upperBound..<upper]).trimmingCharacters(in: .whitespacesAndNewlines)

        var parts: [String] = []
        if !before.isEmpty {
            parts.append((lower > text.startIndex ? "…" : "") + before)
        }
        parts.append("<<<SELECTED>>>\n\(selected)\n<<<END_SELECTED>>>")
        if !after.isEmpty {
            parts.append(after + (upper < text.endIndex ? "…" : ""))
        }
        return parts.joined(separator: "\n")
    }

    private static func snapLowerBoundary(
        in text: String,
        rawLower: String.Index,
        limitUpper: String.Index
    ) -> String.Index {
        guard rawLower > text.startIndex, rawLower < limitUpper else { return rawLower }
        let snapRange = 120
        // Prefer stepping back slightly to the start of the current sentence/line; else step forward to next boundary.
        let searchBack = text.index(rawLower, offsetBy: -snapRange, limitedBy: text.startIndex) ?? text.startIndex
        var idx = rawLower
        while idx > searchBack {
            let prev = text.index(before: idx)
            if isBoundaryChar(text[prev]) {
                return idx
            }
            idx = prev
        }
        let searchFwd = text.index(rawLower, offsetBy: snapRange, limitedBy: limitUpper) ?? limitUpper
        idx = rawLower
        while idx < searchFwd {
            if isBoundaryChar(text[idx]) {
                let after = text.index(after: idx)
                if after < limitUpper { return after }
            }
            idx = text.index(after: idx)
        }
        return rawLower
    }

    private static func snapUpperBoundary(
        in text: String,
        rawUpper: String.Index,
        limitLower: String.Index
    ) -> String.Index {
        guard rawUpper < text.endIndex, rawUpper > limitLower else { return rawUpper }
        let snapRange = 120
        // Prefer stepping forward slightly to finish the current sentence/line; else step back to previous boundary.
        let searchFwd = text.index(rawUpper, offsetBy: snapRange, limitedBy: text.endIndex) ?? text.endIndex
        var idx = rawUpper
        while idx < searchFwd {
            if isBoundaryChar(text[idx]) {
                return text.index(after: idx)
            }
            idx = text.index(after: idx)
        }
        let searchBack = text.index(rawUpper, offsetBy: -snapRange, limitedBy: limitLower) ?? limitLower
        idx = rawUpper
        while idx > searchBack {
            let prev = text.index(before: idx)
            if isBoundaryChar(text[prev]) {
                return idx
            }
            idx = prev
        }
        return rawUpper
    }

    private static func isBoundaryChar(_ ch: Character) -> Bool {
        switch ch {
        case "\n", "。", "！", "？", "；", ".", "!", "?":
            return true
        default:
            return false
        }
    }

    private static func allRanges(
        of needle: String,
        in haystack: String,
        caseInsensitive: Bool
    ) -> [Range<String.Index>] {
        guard !needle.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var cursor = haystack.startIndex
        let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        while cursor < haystack.endIndex,
            let found = haystack.range(of: needle, options: options, range: cursor..<haystack.endIndex)
        {
            ranges.append(found)
            cursor = found.upperBound
            if ranges.count >= 32 { break }
        }
        return ranges
    }

    private static func pickBestRange(
        _ ranges: [Range<String.Index>],
        in text: String,
        anchorYRatio: Double?
    ) -> Range<String.Index>? {
        guard !ranges.isEmpty else { return nil }
        guard ranges.count > 1, let anchor = anchorYRatio else { return ranges[0] }
        let total = max(1, text.count)
        return ranges.min { a, b in
            let ra = Double(text.distance(from: text.startIndex, to: a.lowerBound)) / Double(total)
            let rb = Double(text.distance(from: text.startIndex, to: b.lowerBound)) / Double(total)
            return abs(ra - anchor) < abs(rb - anchor)
        }
    }

    private static func pickBestMappedRange(
        _ normRanges: [Range<String.Index>],
        normText: String,
        map: [String.Index],
        originalText: String,
        anchorYRatio: Double?,
        expandedLength: Int? = nil,
        expandedBackwardLength: Int? = nil
    ) -> Range<String.Index>? {
        guard !normRanges.isEmpty, !map.isEmpty else { return nil }
        var origRanges: [Range<String.Index>] = []
        origRanges.reserveCapacity(normRanges.count)

        for normRange in normRanges {
            var startOffset = normText.distance(from: normText.startIndex, to: normRange.lowerBound)
            var endOffset = max(startOffset, normText.distance(from: normText.startIndex, to: normRange.upperBound) - 1)
            if let expandedLength {
                endOffset = min(map.count - 1, max(endOffset, startOffset + expandedLength - 1))
            }
            if let expandedBackwardLength {
                startOffset = max(0, min(startOffset, endOffset - expandedBackwardLength + 1))
            }
            if startOffset < map.count, endOffset < map.count, endOffset >= startOffset {
                let origLower = map[startOffset]
                let origUpper = originalText.index(after: map[endOffset])
                origRanges.append(origLower..<origUpper)
            }
        }
        return pickBestRange(origRanges, in: originalText, anchorYRatio: anchorYRatio)
    }

    private static func normalizeWithIndexMap(
        _ text: String,
        collapseCJKWhitespace: Bool
    ) -> (String, [String.Index]) {
        var result = ""
        result.reserveCapacity(text.count)
        var map: [String.Index] = []
        map.reserveCapacity(text.count)

        var lastNonSpaceChar: Character?
        var pendingSpaceIdx: String.Index?
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]

            // Unwrap English line-end soft hyphens: "algo-\nrithm" -> "algorithm"
            if (ch == "-" || ch == "\u{00AD}"),
                let prev = lastNonSpaceChar, prev.isASCII && prev.isLetter
            {
                let nextIdx = text.index(after: idx)
                if nextIdx < text.endIndex, text[nextIdx] == "\n" || text[nextIdx] == "\r" {
                    var scan = nextIdx
                    while scan < text.endIndex && text[scan].isWhitespace {
                        scan = text.index(after: scan)
                    }
                    if scan < text.endIndex, text[scan].isASCII && text[scan].isLetter {
                        idx = scan
                        pendingSpaceIdx = nil
                        continue
                    }
                }
            }

            if ch.isWhitespace {
                if pendingSpaceIdx == nil && !result.isEmpty {
                    pendingSpaceIdx = idx
                }
            } else {
                if let spaceIdx = pendingSpaceIdx {
                    let dropSpace =
                        collapseCJKWhitespace
                        && ((lastNonSpaceChar.map(isCJKChar) ?? false) || isCJKChar(ch))
                    if !dropSpace {
                        result.append(" ")
                        map.append(spaceIdx)
                    }
                    pendingSpaceIdx = nil
                }
                result.append(ch)
                map.append(idx)
                lastNonSpaceChar = ch
            }
            idx = text.index(after: idx)
        }
        return (result, map)
    }

    private static func isCJKChar(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x3000...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.contains(where: isCJKChar)
    }
}

public struct PaperFigureContext: Sendable, Equatable {
    public let captionContext: String?
    public let pageExcerpt: String

    public init(captionContext: String?, pageExcerpt: String) {
        self.captionContext = captionContext
        self.pageExcerpt = pageExcerpt
    }
}

/// Extracts captions, figure/table/algorithm/code/theorem/example references, and full or
/// crop-prioritized page text so multimodal agents explain cropped regions in 0 tool calls.
public enum PaperFigureContextExtractor {
    private struct DetectedCaption {
        let kind: String
        let number: String
        let lineRange: Range<Int>
        let lineRatio: Double
        let text: String
    }

    private static let captionStartRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:(Fig(?:ure)?\.?|Table|Tab\.?|Algorithm|Alg\.?|Listing|Theorem|Thm\.?|Lemma|Corollary|Proposition|Definition|Def\.?|Example|Ex\.?)\s*([A-Z]?\d+(?:[.\-–—]\d+)*|[IVXLC]+)[a-zA-Z]?(?:\s*[:.\-–—]|\s+\S|$)|(代码清单|程序清单|代码|清单|图|表|算法|定理|引理|推论|性质|命题|定义|例题|例)\s*([A-Z]?\d+(?:[.\-–—]\d+)*|[一二三四五六七八九十百]+(?:[.\-–—][0-9一二三四五六七八九十]+)*)(?:\s*[:：.\-–—]|\s*\S|$))"#,
        options: [.caseInsensitive]
    )

    private static let sectionHeadingStopRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:\d+(?:\.\d+)*\.?\s+[A-Za-z\p{Han}]|第[0-9一二三四五六七八九十百]+[章节篇部]|§\s*\d+|(?:Abstract|Introduction|Method|Methodology|Experiments|Evaluation|Discussion|Conclusion|Conclusions|References|本章小结|小结|习题|练习|思考题|参考文献|附录|证明|解)\s*[:：]?$)"#
    )

    private static let equationContextRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(?:\(\d{1,3}(?:[.\-–—]\d{1,3})?\)|（\d{1,3}(?:[.\-–—]\d{1,3})?）|\bEq(?:uation)?\.?\s*\(?\d+(?:[.\-–—]\d+)?\)?|(?:公)?式\s*[（(]?\d+(?:[.\-–—]\d+)?[）)]?|\bwhere\b|\bdenotes\b|公式|其中|递推式|时间复杂度|证明)"#,
        options: [.caseInsensitive]
    )

    private static let zhFigureProseVerbPrefixes: [String] = [
        "列出了", "列出", "给出了", "给出", "展示了", "展示", "显示了", "显示",
        "表明", "说明", "描述了", "描述", "对比了", "对比", "比较了", "比较",
        "总结了", "总结", "绘制了", "绘制", "反映了", "反映", "刻画了", "刻画",
        "中，", "中,", "中的", "中可", "中给", "中展", "中列", "中所", "中我", "中使", "中采", "中对", "中将", "中显", "中表", "中描",
        "为了", "为下", "为我", "是指", "是一", "是对", "是利", "是通",
        "和图", "和表", "与图", "与表", "分别", "所示", "可见", "可以", "所述",
    ]

    private static let zhTheoremRefPrefixes: [String] = [
        "表明", "说明", "指出", "证明了", "给出了", "的证明", "中", "所示", "可见", "可以",
    ]

    private static let enProseVerbPrefixes: [String] = [
        "shows ", "show ", "illustrates ", "illustrate ", "demonstrates ", "demonstrate ",
        "presents ", "present ", "lists ", "list ", "compares ", "compare ", "summarizes ",
        "depicts ", "is ", "are ", "was ", "were ", "can ", "has ", "have ", "also ", "in ",
    ]

    public static func extract(
        pageText: String,
        cropX0: Double = 0.0,
        cropY0: Double = 0.0,
        cropX1: Double = 1.0,
        cropY1: Double = 1.0,
        previousPageText: String? = nil,
        nextPageText: String? = nil,
        maxPageExcerptChars: Int = 8000,
        maxCaptionChars: Int = 2400
    ) -> PaperFigureContext {
        let trimmedPage = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPage.isEmpty else {
            return PaperFigureContext(captionContext: nil, pageExcerpt: "")
        }

        let clampedY0 = min(max(cropY0, 0.0), 1.0)
        let clampedY1 = min(max(cropY1, clampedY0), 1.0)
        let clampedX0 = min(max(cropX0, 0.0), 1.0)
        let clampedX1 = min(max(cropX1, clampedX0), 1.0)
        let midY = (clampedY0 + clampedY1) * 0.5
        // Only apply two-column shift on narrow right-half crops of non-CJK pages (textbooks are predominantly single-column).
        let isLikelyTwoColumnRightCrop =
            clampedX0 >= 0.48 && (clampedX1 - clampedX0) <= 0.52 && !isPredominantlyCJK(trimmedPage)
        let anchorRatio: Double = isLikelyTwoColumnRightCrop ? (0.5 + 0.5 * midY) : midY

        let lines = trimmedPage.components(separatedBy: .newlines)
        // Sort detected captions by proximity to the user's crop so bottom-of-page crops lead with the right figure/table.
        let captions = detectCaptions(in: lines).sorted {
            abs($0.lineRatio - anchorRatio) < abs($1.lineRatio - anchorRatio)
        }

        var captionParts: [String] = []
        var usedLineIndices = Set<Int>()

        // 1. Explicit captions on the anchor page, ordered closest-to-crop first
        for cap in captions {
            captionParts.append(cap.text)
            for idx in cap.lineRange { usedLineIndices.insert(idx) }
        }

        // 2. Referencing sentences/paragraphs on the anchor page, prioritizing the closest-to-crop caption first
        if !captions.isEmpty {
            let refPatterns = captions.compactMap { buildReferenceRegex(kind: $0.kind, number: $0.number) }
            var refSnippets: [String] = []
            for pattern in refPatterns {
                if refSnippets.count >= 3 { break }
                var idx = 0
                while idx < lines.count && refSnippets.count < 3 {
                    if !usedLineIndices.contains(idx) && matchesRegex(pattern, in: lines[idx]) {
                        let lo = max(0, idx - 1)
                        let hi = min(lines.count, idx + 3)
                        let snippet = formatLineWindow(lines: lines, centerIndex: idx, maxChars: 480)
                        if !snippet.isEmpty {
                            refSnippets.append(snippet)
                            for k in lo..<hi { usedLineIndices.insert(k) }
                            idx = hi
                            continue
                        }
                    }
                    idx += 1
                }
            }
            if !refSnippets.isEmpty {
                captionParts.append("Page references:\n" + refSnippets.joined(separator: "\n"))
            }
        }

        // 2b. Equation/definition blocks when no caption exists OR the nearest caption is far from the user's crop.
        let nearestCaptionDist = captions.first.map { abs($0.lineRatio - anchorRatio) } ?? 1.0
        if captions.isEmpty || nearestCaptionDist > 0.35 {
            let eqBlocks = extractEquationContextBlocks(lines: lines, anchorRatio: anchorRatio)
            if !eqBlocks.isEmpty {
                if captions.isEmpty {
                    captionParts.append(eqBlocks.joined(separator: "\n"))
                } else {
                    // Put local equation context ahead of distant captions.
                    captionParts.insert(eqBlocks.joined(separator: "\n"), at: 0)
                }
            }
        }

        // 3. Adjacent page boundary snippet when a caption is referenced on a neighbor page or crop sits near page boundary
        if let prev = previousPageText?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            if let refMatch = findNeighborReference(in: prev, captions: captions) {
                captionParts.append("Previous page reference:\n\(refMatch)")
            } else if clampedY0 < 0.25 {
                let tail = String(prev.suffix(420)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    captionParts.append("Previous page tail:\n…\(tail)")
                }
            }
        }
        if let next = nextPageText?.trimmingCharacters(in: .whitespacesAndNewlines), !next.isEmpty {
            if let refMatch = findNeighborReference(in: next, captions: captions) {
                captionParts.append("Next page reference:\n\(refMatch)")
            } else if clampedY1 > 0.75 {
                let head = String(next.prefix(420)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty {
                    captionParts.append("Next page continuation:\n\(head)…")
                }
            }
        }

        let joinedCaption =
            captionParts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let boundedCaption: String? =
            joinedCaption.isEmpty ? nil : String(joinedCaption.prefix(max(200, maxCaptionChars)))

        let excerpt = buildPrioritizedPageExcerpt(
            pageText: trimmedPage,
            anchorRatio: anchorRatio,
            captions: captions,
            maxChars: max(500, maxPageExcerptChars)
        )

        return PaperFigureContext(captionContext: boundedCaption, pageExcerpt: excerpt)
    }

    private static func detectCaptions(in lines: [String]) -> [DetectedCaption] {
        guard let regex = captionStartRegex else { return [] }
        let lineDenom = Double(max(1, lines.count - 1))
        var results: [DetectedCaption] = []
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 3,
                let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed))
            else {
                i += 1
                continue
            }

            let rawKind: String
            let kind: String
            let number: String
            let numUpperBound: String.Index
            let isChineseKind: Bool
            if let kRange = Range(match.range(at: 1), in: trimmed),
                let nRange = Range(match.range(at: 2), in: trimmed)
            {
                rawKind = String(trimmed[kRange])
                kind = normalizeKind(rawKind)
                number = String(trimmed[nRange])
                numUpperBound = nRange.upperBound
                isChineseKind = false
            } else if let kRange = Range(match.range(at: 3), in: trimmed),
                let nRange = Range(match.range(at: 4), in: trimmed)
            {
                rawKind = String(trimmed[kRange])
                kind = normalizeKind(rawKind)
                number = String(trimmed[nRange])
                numUpperBound = nRange.upperBound
                isChineseKind = true
            } else {
                i += 1
                continue
            }

            // Reject body-prose references such as "表1.1列出了..." or "Figure 2 shows that..."
            let afterNumber = String(trimmed[numUpperBound...])
            if isLikelyBodyProseReference(kind: kind, isChineseKind: isChineseKind, afterNumber: afterNumber) {
                i += 1
                continue
            }

            var blockLines: [String] = [trimmed]
            var totalChars = trimmed.count
            var endIdx = i + 1
            while endIdx < lines.count && (endIdx - i) < 9 && totalChars < 680 {
                let nextLine = lines[endIdx].trimmingCharacters(in: .whitespaces)
                if nextLine.isEmpty {
                    endIdx += 1
                    break
                }
                if regex.firstMatch(in: nextLine, range: NSRange(nextLine.startIndex..., in: nextLine)) != nil {
                    break
                }
                if looksLikeSectionHeading(nextLine) {
                    break
                }
                if totalChars + nextLine.count + 1 > 720 {
                    break
                }
                blockLines.append(nextLine)
                totalChars += nextLine.count + 1
                endIdx += 1
            }

            let text = joinCaptionLines(blockLines)
            let lineRatio = Double(i) / lineDenom
            results.append(
                DetectedCaption(
                    kind: kind,
                    number: number,
                    lineRange: i..<endIdx,
                    lineRatio: lineRatio,
                    text: text
                )
            )
            i = endIdx
            if results.count >= 6 { break }
        }
        return results
    }

    private static func isLikelyBodyProseReference(
        kind: String,
        isChineseKind: Bool,
        afterNumber: String
    ) -> Bool {
        let trimmedAfter = afterNumber.trimmingCharacters(in: .whitespaces)
        if trimmedAfter.isEmpty { return false }

        // Explicit caption delimiters (colon / fullwidth colon / em-dash) almost always denote true captions.
        if trimmedAfter.hasPrefix(":") || trimmedAfter.hasPrefix("：") || trimmedAfter.hasPrefix("—") {
            return false
        }

        if isChineseKind {
            let isTheoremLike = ["定理", "引理", "推论", "性质", "命题", "定义", "例", "例题"].contains(kind)
            let verbs = isTheoremLike ? zhTheoremRefPrefixes : zhFigureProseVerbPrefixes
            if verbs.contains(where: { trimmedAfter.hasPrefix($0) }) {
                return true
            }
            // For 图/表/算法, a character attached directly to the number with no whitespace/separator
            // (other than parentheses like "图3.1(a)" or punctuation "图3.1：") is usually body prose.
            if !isTheoremLike,
                let firstChar = afterNumber.first,
                !firstChar.isWhitespace,
                firstChar != ":", firstChar != "：", firstChar != ".", firstChar != "-", firstChar != "–",
                firstChar != "—", firstChar != "(", firstChar != "（"
            {
                return true
            }
        } else {
            let lower = trimmedAfter.lowercased()
            if enProseVerbPrefixes.contains(where: { lower.hasPrefix($0) }) {
                return true
            }
        }
        return false
    }

    private static func joinCaptionLines(_ lines: [String]) -> String {
        guard let first = lines.first else { return "" }
        var out = first
        for next in lines.dropFirst() {
            if let lastCh = out.last, let nextCh = next.first, isCJKScalar(lastCh) && isCJKScalar(nextCh) {
                out += next
            } else {
                out += " " + next
            }
        }
        return out
    }

    private static func isCJKScalar(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3000...0x303F).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
        }
    }

    private static func isPredominantlyCJK(_ text: String) -> Bool {
        var cjk = 0
        var total = 0
        for scalar in text.unicodeScalars.prefix(600) where !scalar.properties.isWhitespace {
            total += 1
            let v = scalar.value
            if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) {
                cjk += 1
            }
        }
        return total > 0 && Double(cjk) / Double(total) >= 0.25
    }

    private static func normalizeKind(_ raw: String) -> String {
        let lower = raw.lowercased().replacingOccurrences(of: ".", with: "")
        if lower.hasPrefix("fig") { return "fig" }
        if lower.hasPrefix("tab") { return "table" }
        if lower.hasPrefix("alg") { return "alg" }
        if lower == "listing" { return "listing" }
        if lower.hasPrefix("th") { return "theorem" }
        if lower == "lemma" { return "lemma" }
        if lower == "corollary" { return "corollary" }
        if lower == "proposition" { return "proposition" }
        if lower.hasPrefix("def") { return "definition" }
        if lower.hasPrefix("ex") { return "example" }
        return raw
    }

    private static func buildReferenceRegex(kind: String, number: String) -> NSRegularExpression? {
        let escapedNum = NSRegularExpression.escapedPattern(for: number)
        let boundary = #"(?![0-9.\-–—])"#
        let pattern: String
        switch kind {
        case "fig":
            pattern = #"\bFig(?:ure|s)?\.?\s*"# + escapedNum + boundary
        case "table":
            pattern = #"\bTab(?:le|s)?\.?\s*"# + escapedNum + boundary
        case "alg":
            pattern = #"\bAlg(?:orithm)?\.?\s*"# + escapedNum + boundary
        case "listing":
            pattern = #"\bListing\s*"# + escapedNum + boundary
        case "theorem":
            pattern = #"\bTh(?:eorem|m)\.?\s*"# + escapedNum + boundary
        case "lemma":
            pattern = #"\bLemma\s*"# + escapedNum + boundary
        case "corollary":
            pattern = #"\bCorollary\s*"# + escapedNum + boundary
        case "proposition":
            pattern = #"\bProposition\s*"# + escapedNum + boundary
        case "definition":
            pattern = #"\bDef(?:inition)?\.?\s*"# + escapedNum + boundary
        case "example":
            pattern = #"\bEx(?:ample)?\.?\s*"# + escapedNum + boundary
        default:
            pattern = NSRegularExpression.escapedPattern(for: kind) + #"\s*"# + escapedNum + boundary
        }
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func matchesRegex(_ regex: NSRegularExpression, in line: String) -> Bool {
        regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static func looksLikeSectionHeading(_ line: String) -> Bool {
        guard line.count <= 64, !line.hasSuffix("."), !line.hasSuffix("。") else { return false }
        guard let regex = sectionHeadingStopRegex else { return false }
        return matchesRegex(regex, in: line)
    }

    private static func extractEquationContextBlocks(lines: [String], anchorRatio: Double) -> [String] {
        guard !lines.isEmpty, let eqRegex = equationContextRegex else { return [] }
        let targetLine = min(max(0, Int((Double(lines.count - 1) * anchorRatio).rounded())), lines.count - 1)

        var candidates: [(dist: Int, idx: Int)] = []
        for (idx, line) in lines.enumerated() where matchesRegex(eqRegex, in: line) {
            candidates.append((abs(idx - targetLine), idx))
        }
        candidates.sort { $0.dist < $1.dist }

        var blocks: [String] = []
        var covered = Set<Int>()
        for cand in candidates.prefix(3) {
            if covered.contains(cand.idx) { continue }
            let lo = max(0, cand.idx - 1)
            let hi = min(lines.count, cand.idx + 3)
            let snippet = formatLineWindow(lines: lines, centerIndex: cand.idx, maxChars: 480)
            if !snippet.isEmpty {
                blocks.append(snippet)
                for k in lo..<hi { covered.insert(k) }
            }
        }
        return blocks
    }

    private static func findNeighborReference(in text: String, captions: [DetectedCaption]) -> String? {
        guard !captions.isEmpty else { return nil }
        let refPatterns = captions.compactMap { buildReferenceRegex(kind: $0.kind, number: $0.number) }
        let lines = text.components(separatedBy: .newlines)
        for (idx, line) in lines.enumerated() {
            if refPatterns.contains(where: { matchesRegex($0, in: line) }) {
                let snippet = formatLineWindow(lines: lines, centerIndex: idx, maxChars: 450)
                if !snippet.isEmpty {
                    return snippet
                }
            }
        }
        return nil
    }

    /// Formats a context window centered on `centerIndex`, guaranteeing the matched line itself
    /// and its immediate continuation are never truncated away by a long preceding line.
    private static func formatLineWindow(lines: [String], centerIndex: Int, maxChars: Int) -> String {
        guard centerIndex >= 0, centerIndex < lines.count else { return "" }
        let center = lines[centerIndex].trimmingCharacters(in: .whitespaces)
        guard !center.isEmpty else { return "" }
        if center.count >= maxChars {
            return String(center.prefix(maxChars))
        }

        var parts: [String] = []
        var used = center.count

        if centerIndex > 0 {
            let prev = lines[centerIndex - 1].trimmingCharacters(in: .whitespaces)
            if !prev.isEmpty {
                let prevBudget = min(140, max(0, (maxChars - used) / 3))
                if prevBudget >= 24 {
                    if prev.count > prevBudget {
                        parts.append("…" + String(prev.suffix(prevBudget)))
                        used += prevBudget + 2
                    } else {
                        parts.append(prev)
                        used += prev.count + 1
                    }
                }
            }
        }

        parts.append(center)

        var nextIdx = centerIndex + 1
        while nextIdx < min(lines.count, centerIndex + 3) && used + 12 < maxChars {
            let nextLine = lines[nextIdx].trimmingCharacters(in: .whitespaces)
            if !nextLine.isEmpty {
                let remaining = maxChars - used - 1
                if nextLine.count <= remaining {
                    parts.append(nextLine)
                    used += nextLine.count + 1
                } else if remaining >= 24 {
                    parts.append(String(nextLine.prefix(remaining)) + "…")
                    break
                } else {
                    break
                }
            }
            nextIdx += 1
        }

        return parts.joined(separator: " ")
    }

    private static func buildPrioritizedPageExcerpt(
        pageText: String,
        anchorRatio: Double,
        captions: [DetectedCaption],
        maxChars: Int
    ) -> String {
        if pageText.count <= maxChars {
            return pageText
        }

        let total = pageText.count
        let captionReserve = captions.isEmpty ? 0 : min(520, maxChars / 5)
        let sliceBudget = max(360, maxChars - captionReserve - 40)
        let headBudget = Int(Double(sliceBudget) * 0.24)
        let anchorBudget = Int(Double(sliceBudget) * 0.48)
        let tailBudget = max(180, sliceBudget - headBudget - anchorBudget)

        let centerOffset = min(max(0, Int((Double(total) * anchorRatio).rounded())), total)
        let anchorStart = max(0, centerOffset - anchorBudget / 2)
        let anchorEnd = min(total, anchorStart + anchorBudget)
        let tailStart = max(0, total - tailBudget)

        var ranges: [(Int, Int)] = [
            (0, min(total, headBudget)),
            (anchorStart, anchorEnd),
            (tailStart, total),
        ]
        ranges.sort { $0.0 < $1.0 }

        var merged: [(Int, Int)] = []
        for range in ranges where range.1 > range.0 {
            if let last = merged.last, range.0 <= last.1 + 40 {
                merged[merged.count - 1] = (last.0, max(last.1, range.1))
            } else {
                merged.append(range)
            }
        }

        var pieces: [String] = []
        for (lo, hi) in merged {
            let startIdx = pageText.index(pageText.startIndex, offsetBy: lo)
            let endIdx = pageText.index(pageText.startIndex, offsetBy: hi)
            pieces.append(String(pageText[startIdx..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var combined = pieces.joined(separator: "\n[…]\n")

        // Ensure detected captions (closest-to-crop first) are never lost inside an omitted middle gap.
        for cap in captions {
            let probe = String(cap.text.prefix(40))
            if !probe.isEmpty && !combined.contains(probe) {
                let remaining = maxChars - combined.count
                guard remaining > 40 else { break }
                let prefix = "\n[Caption] "
                let allowedText = max(0, remaining - prefix.count)
                if allowedText > 20 {
                    combined += prefix + String(cap.text.prefix(allowedText))
                }
            }
        }

        return combined.count <= maxChars ? combined : String(combined.prefix(maxChars))
    }
}

/// Token-frugal cross-page continuity extractor for multi-page proofs, derivations, formulas, and algorithms.
/// Returns `nil` (0 extra tokens) when the current page is self-contained, and attaches only compact,
/// boundary-snapped tail/head slices from `p - 1` / `p + 1` when genuine continuity signals exist.
public enum PaperCrossPageContinuityExtractor {
    private static let chapterStartRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:第\s*[0-9一二三四五六七八九十百零〇]+\s*[章篇部](?:$|[\s\u3000])|(?:Chapter|Part)\s+(?:\d+|[IVXLC]+)(?:$|[\s:.\-–—])|附录\s*[A-Z0-9一二三四五六七八九十]?(?:$|[\s\u3000:：.\-–—])|Appendix\s+[A-Z0-9]+(?:$|[\s:.\-–—]))"#,
        options: [.caseInsensitive]
    )

    private static let runningHeaderRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:\d{1,4}\s+(?:第\s*[0-9一二三四五六七八九十百零〇]+\s*[章节篇部]|Chapter\s+\d+|\d+(?:\.\d+)*\s+\S).*|(?:第\s*[0-9一二三四五六七八九十百零〇]+\s*[章节篇部]|Chapter\s+\d+|\d+(?:\.\d+)*\s+\S).*\s+\d{1,4}|[-–—·•\s]*\d{1,4}[-–—·•\s]*)$"#,
        options: [.caseInsensitive]
    )

    private static let dateOrPageNumberRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:[-–—·•\s]*(?:\d{1,4}|[IVXLCDM]{1,6})[-–—·•\s]*|p\.\s*\d{1,4}|\d{4}\s*年\s*\d{1,2}\s*月\s*\d{1,2}\s*日(?:\s+\d{1,4})?|\d{4}[-/]\d{1,2}[-/]\d{1,2}(?:\s+\d{1,4})?)$"#,
        options: [.caseInsensitive]
    )

    private static let numberedContinuationRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"^(?:(?:\(\d{1,2}\)|（\d{1,2}）|\d{1,2}[)）]\s|\d{1,2}\.\s+(?![A-Z]\w+\s*$))|(?:Step\s+[2-9]|步骤\s*[2-9二三四五六七八九]|Algorithm\s+continued|续表|续图|续前页|for\s+\w+\s*=|while\s+|until\s+|if\s+|else\b|return\b|end\s+(?:for|if|while)))"#,
        options: [.caseInsensitive]
    )

    private static let backwardCueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(?:上页|上一页|前页|见前页|见上页|上述公式|上述方程|上述定理|上述算法|上式|前述|前文所述|由式|根据式|代入式|将式|续前|above\s+(?:equation|formula|theorem|lemma|algorithm|derivation)|previous\s+page|aforementioned|from\s+Eq(?:uation)?\.?\s*\(?)"#,
        options: [.caseInsensitive]
    )

    private static let forwardCueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(?:见下页|详见下页|下一页|下页|如下所示|如下式|如下表|如下图|如下算法|如下推导|证明如下|see\s+next\s+page|next\s+page|as\s+follows|continued\s+on|shown\s+below|given\s+below|defined\s+as\s+follows)"#,
        options: [.caseInsensitive]
    )

    private static let equationRefRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(?:(?:公?式|方程)\s*[（(](\d{1,3}(?:[.\-–—]\d{1,3})+)[）)]|\bEq(?:uation|s)?\.?\s*\(?(\d{1,3}(?:[.\-–—]\d{1,3})+)\)?|[（(](\d{1,3}(?:[.\-–—]\d{1,3})+)[）)])"#,
        options: [.caseInsensitive]
    )

    private static let equationDefEndRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[.．。;；]\s*[（(]\d{1,3}(?:[.\-–—]\d{1,3})*[）)]\s*$"#
    )

    private static let floatRefRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(?:(图|表|算法|定理|引理)\s*(\d{1,3}(?:[.\-–—]\d{1,3})+)|\b(Fig(?:ure)?\.?|Table|Tab\.?|Algorithm|Alg\.?|Theorem|Thm\.?|Lemma)\s*(\d{1,3}(?:[.\-–—]\d{1,3})+))"#,
        options: [.caseInsensitive]
    )

    private static let zhContinuationPrefixes: [String] = [
        "其中", "因此", "从而", "于是", "由此", "并且", "同时", "此外", "但是", "然而", "可见", "换言之",
        "即", "则", "故", "而", "并", "代入", "化简", "展开", "证毕", "的", "地", "得",
    ]

    public static func extract(
        currentPage: Int,
        currentPageText: String,
        previousPageText: String?,
        nextPageText: String?,
        maxPrevChars: Int = 650,
        maxNextChars: Int = 450
    ) -> String? {
        let trimmedCurrent = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCurrent.isEmpty else { return nil }

        let pageNum = max(1, currentPage)
        var sections: [String] = []

        if pageNum > 1,
            let rawPrev = previousPageText?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawPrev.isEmpty,
            maxPrevChars > 0,
            needsPreviousPageContinuity(currentPageText: trimmedCurrent)
        {
            let tail = extractPreviousTail(from: rawPrev, maxChars: maxPrevChars)
            if !tail.isEmpty {
                sections.append("[Previous Page Tail (p.\(pageNum - 1))]\n\(tail)")
            }
        }

        if let rawNext = nextPageText?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawNext.isEmpty,
            maxNextChars > 0,
            needsNextPageContinuity(currentPageText: trimmedCurrent)
        {
            let head = extractNextHead(from: rawNext, maxChars: maxNextChars)
            if !head.isEmpty {
                sections.append("[Next Page Head (p.\(pageNum + 1))]\n\(head)")
            }
        }

        guard !sections.isEmpty else { return nil }
        return sections.joined(separator: "\n\n")
    }

    private static func needsPreviousPageContinuity(currentPageText: String) -> Bool {
        let bodyLines = leadingBodyLines(in: currentPageText, maxLines: 6)
        guard let firstBodyLine = bodyLines.first else { return false }

        // (a) Never attach previous page tail when this page opens a new chapter / appendix.
        if startsNewChapter(in: bodyLines.prefix(2)) {
            return false
        }

        // (b1) Top opens mid-sentence / lowercase / continuation / numbered step / algorithm body.
        if opensMidSentenceOrStep(firstBodyLine) {
            return true
        }

        // (b2) First ~900 chars contain explicit backward continuity cues.
        let headWindow = String(currentPageText.prefix(900))
        if let cueRegex = backwardCueRegex,
            cueRegex.firstMatch(in: headWindow, range: NSRange(headWindow.startIndex..., in: headWindow)) != nil
        {
            return true
        }

        // (b3) First ~900 chars reference an equation (X.Y) or figure/table/algorithm not defined on this page.
        if hasUnresolvedEquationReference(in: headWindow, fullPageText: currentPageText) {
            return true
        }
        if hasUnresolvedFloatReference(in: headWindow, fullPageText: currentPageText) {
            return true
        }

        return false
    }

    private static func needsNextPageContinuity(currentPageText: String) -> Bool {
        let bottomLines = trailingBodyLines(in: currentPageText, maxLines: 5)
        guard let lastBodyLine = bottomLines.last else { return false }

        let cleanedBody = stripOuterRunningLines(currentPageText, stripLeading: false, stripTrailing: true)
        let tailWindow = String(cleanedBody.suffix(250))
        if let forwardRegex = forwardCueRegex,
            forwardRegex.firstMatch(in: tailWindow, range: NSRange(tailWindow.startIndex..., in: tailWindow)) != nil
        {
            return true
        }

        guard let lastChar = lastBodyLine.last else { return false }
        if isTerminalPunctuation(lastChar) {
            return false
        }
        // Complete displayed equation line ending in ". (8.55)" or "．(8.55)" terminates a sentence.
        if let eqDefRegex = equationDefEndRegex,
            eqDefRegex.firstMatch(in: lastBodyLine, range: NSRange(lastBodyLine.startIndex..., in: lastBodyLine)) != nil
        {
            return false
        }
        // Algorithm output termination lines ("输出: W, b" / "Output: ...") end the algorithm cleanly.
        if lastBodyLine.hasPrefix("输出:") || lastBodyLine.hasPrefix("输出：")
            || lastBodyLine.lowercased().hasPrefix("output:")
        {
            return false
        }
        // Standalone equation tag or short numeric label at page bottom is not a mid-sentence wrap.
        if lastBodyLine.count <= 16 && (lastChar == ")" || lastChar == "）" || lastChar.isNumber) {
            return false
        }
        if let chapterRegex = chapterStartRegex,
            chapterRegex.firstMatch(in: lastBodyLine, range: NSRange(lastBodyLine.startIndex..., in: lastBodyLine))
                != nil
        {
            return false
        }
        return true
    }

    private static func leadingBodyLines(in text: String, maxLines: Int) -> [String] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }

        let startIdx = leadingRunningHeaderLineCount(in: lines)
        if startIdx >= lines.count { return Array(lines.prefix(maxLines)) }
        return Array(lines[startIdx..<min(lines.count, startIdx + maxLines)])
    }

    private static func trailingBodyLines(in text: String, maxLines: Int) -> [String] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }

        var end = lines.count
        var skipped = 0
        while end > 0 && skipped < 2 && isRunningFooterOrPageNumber(lines[end - 1]) {
            end -= 1
            skipped += 1
        }
        if end == 0 { return Array(lines.suffix(maxLines)) }
        let start = max(0, end - maxLines)
        return Array(lines[start..<end])
    }

    private static func leadingRunningHeaderLineCount(in nonEmptyLines: [String]) -> Int {
        guard !nonEmptyLines.isEmpty else { return 0 }
        // Pattern 1 (e.g. XeLaTeX textbook headers):
        //   line 0: "8.5 现代Transformer 的常见优化" (short title without sentence punctuation)
        //   line 1: "2026 年11 月13 日 232" or "232" (date/page number line)
        if nonEmptyLines.count >= 2,
            nonEmptyLines[0].count <= 72,
            !(nonEmptyLines[0].last.map(isTerminalPunctuation) ?? false),
            isDateOrPageNumberLine(nonEmptyLines[1])
        {
            return 2
        }

        // Pattern 2: up to 2 standard running header / bare page number lines.
        var idx = 0
        var skipped = 0
        while idx < nonEmptyLines.count && skipped < 2 && isRunningHeaderOrPageNumber(nonEmptyLines[idx]) {
            idx += 1
            skipped += 1
        }
        return idx
    }

    private static func isDateOrPageNumberLine(_ line: String) -> Bool {
        guard line.count <= 40, let regex = dateOrPageNumberRegex else { return false }
        return regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static func isRunningFooterOrPageNumber(_ line: String) -> Bool {
        if isDateOrPageNumberLine(line) { return true }
        let lower = line.lowercased()
        if line.count <= 80
            && (lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("www."))
            && !line.contains(" ")
        {
            return true
        }
        return isRunningHeaderOrPageNumber(line)
    }

    private static func isRunningHeaderOrPageNumber(_ line: String) -> Bool {
        if isDateOrPageNumberLine(line) { return true }
        if line.count <= 72,
            let regex = runningHeaderRegex,
            regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        {
            return true
        }
        return false
    }

    private static func startsNewChapter<S: Sequence>(in topLines: S) -> Bool where S.Element == String {
        guard let regex = chapterStartRegex else { return false }
        for line in topLines {
            guard line.count <= 72 else { continue }
            if regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                return true
            }
        }
        return false
    }

    private static func opensMidSentenceOrStep(_ firstLine: String) -> Bool {
        guard let first = firstLine.first else { return false }
        if first.isASCII && first.isLowercase {
            return true
        }
        if [
            ",", "，", "、", ";", "；", ":", "：", ")", "）", "]", "】", "=", "+", "-", "−", "×", "≤", "≥", "≈", "→", "⇒",
            "·", "∑", "∫", "∏",
        ].contains(first) {
            return true
        }
        // Single CJK character followed immediately by clause/sentence punctuation (e.g. "后，先求出新的最大分数", "时，...", "中，...").
        if isCJKChar(first) && firstLine.count >= 2 {
            let second = firstLine[firstLine.index(after: firstLine.startIndex)]
            if second == "，" || second == "、" || second == "。" || second == "．" || second == "；" {
                return true
            }
        }
        if zhContinuationPrefixes.contains(where: { firstLine.hasPrefix($0) }) {
            return true
        }
        if let stepRegex = numberedContinuationRegex,
            stepRegex.firstMatch(in: firstLine, range: NSRange(firstLine.startIndex..., in: firstLine)) != nil
        {
            return true
        }
        return false
    }

    private static func isCJKChar(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
        }
    }

    private static func hasUnresolvedEquationReference(in headWindow: String, fullPageText: String) -> Bool {
        guard let regex = equationRefRegex else { return false }
        let headMatches = regex.matches(in: headWindow, range: NSRange(headWindow.startIndex..., in: headWindow))
        guard !headMatches.isEmpty else { return false }

        // Collect all equation tags defined anywhere on the current page (line-ending bare "(X.Y)").
        var definedOnPage = Set<String>()
        let fullMatches = regex.matches(in: fullPageText, range: NSRange(fullPageText.startIndex..., in: fullPageText))
        for match in fullMatches {
            if match.range(at: 3).location != NSNotFound,
                let numRange = Range(match.range(at: 3), in: fullPageText),
                let matchRange = Range(match.range, in: fullPageText)
            {
                let lineEnd = fullPageText[matchRange.upperBound...].prefix { $0 != "\n" }
                if lineEnd.trimmingCharacters(in: .whitespaces).isEmpty {
                    definedOnPage.insert(String(fullPageText[numRange]))
                }
            }
        }

        for match in headMatches {
            let groupRange: NSRange
            let explicitRef: Bool
            if match.range(at: 1).location != NSNotFound {
                groupRange = match.range(at: 1)
                explicitRef = true
            } else if match.range(at: 2).location != NSNotFound {
                groupRange = match.range(at: 2)
                explicitRef = true
            } else if match.range(at: 3).location != NSNotFound {
                groupRange = match.range(at: 3)
                explicitRef = false
            } else {
                continue
            }

            guard let numSwiftRange = Range(groupRange, in: headWindow),
                let matchSwiftRange = Range(match.range, in: headWindow)
            else { continue }
            let eqNum = String(headWindow[numSwiftRange])

            let lineEnd = headWindow[matchSwiftRange.upperBound...].prefix { $0 != "\n" }
            let isDefinitionTag = !explicitRef && lineEnd.trimmingCharacters(in: .whitespaces).isEmpty
            if isDefinitionTag { continue }

            if !definedOnPage.contains(eqNum) {
                return true
            }
        }
        return false
    }

    private static func hasUnresolvedFloatReference(in headWindow: String, fullPageText: String) -> Bool {
        guard let regex = floatRefRegex else { return false }
        let headMatches = regex.matches(in: headWindow, range: NSRange(headWindow.startIndex..., in: headWindow))
        guard !headMatches.isEmpty else { return false }

        // Collect all captions defined anywhere on the current page so forward references on the same page
        // (e.g., "表8.1给出了..." above "表8.1 ...") do not falsely trigger previous-page continuity.
        var definedCaptions = Set<String>()
        for rawLine in fullPageText.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                m.range.location == 0,
                let swiftMatchRange = Range(m.range, in: trimmed)
            else { continue }
            let after = String(trimmed[swiftMatchRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            let lowerAfter = after.lowercased()
            let isProseRef =
                after.hasPrefix("所示") || after.hasPrefix("中") || after.hasPrefix("给出")
                || after.hasPrefix("展示") || after.hasPrefix("列出") || after.hasPrefix("对比")
                || after.hasPrefix("对照") || after.hasPrefix("以") || lowerAfter.hasPrefix("shows")
                || lowerAfter.hasPrefix("illustrates") || lowerAfter.hasPrefix("lists")
            if !isProseRef, let key = floatKey(from: m, in: trimmed) {
                definedCaptions.insert(key)
            }
        }

        for match in headMatches {
            guard let key = floatKey(from: match, in: headWindow),
                let matchRange = Range(match.range, in: headWindow)
            else { continue }
            let lineStart =
                headWindow[..<matchRange.lowerBound].lastIndex(of: "\n").map { headWindow.index(after: $0) }
                ?? headWindow.startIndex
            let prefixOnLine = headWindow[lineStart..<matchRange.lowerBound].trimmingCharacters(in: .whitespaces)
            if prefixOnLine.isEmpty && definedCaptions.contains(key) {
                continue
            }
            if !definedCaptions.contains(key) {
                return true
            }
        }
        return false
    }

    private static func floatKey(from match: NSTextCheckingResult, in text: String) -> String? {
        if match.range(at: 1).location != NSNotFound,
            match.range(at: 2).location != NSNotFound,
            let kRange = Range(match.range(at: 1), in: text),
            let nRange = Range(match.range(at: 2), in: text)
        {
            return "\(text[kRange]):\(text[nRange])"
        }
        if match.range(at: 3).location != NSNotFound,
            match.range(at: 4).location != NSNotFound,
            let kRange = Range(match.range(at: 3), in: text),
            let nRange = Range(match.range(at: 4), in: text)
        {
            let normKind = String(text[kRange]).lowercased().prefix(3)
            return "\(normKind):\(text[nRange])"
        }
        return nil
    }

    private static func isTerminalPunctuation(_ ch: Character) -> Bool {
        switch ch {
        case "。", "．", "！", "？", ".", "!", "?", ":", "：", ";", "；", "」", "』", "”", "\"":
            return true
        default:
            return false
        }
    }

    private static func extractPreviousTail(from text: String, maxChars: Int) -> String {
        let cleaned = stripOuterRunningLines(text, stripLeading: false, stripTrailing: true)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count <= maxChars { return cleaned }

        let rawStart =
            cleaned.index(cleaned.endIndex, offsetBy: -maxChars, limitedBy: cleaned.startIndex) ?? cleaned.startIndex
        let searchLimit =
            cleaned.index(rawStart, offsetBy: min(140, maxChars / 3), limitedBy: cleaned.endIndex)
            ?? cleaned.endIndex

        // Snap forward slightly to a clean paragraph/sentence boundary so we don't start mid-word.
        var snapped = rawStart
        var scan = rawStart
        while scan < searchLimit {
            let ch = cleaned[scan]
            if ch == "\n" || ch == "。" || ch == "．" || ch == "！" || ch == "？" || ch == "." || ch == "!" || ch == "?" {
                let after = cleaned.index(after: scan)
                if after < cleaned.endIndex {
                    snapped = after
                    break
                }
            }
            scan = cleaned.index(after: scan)
        }
        let slice = String(cleaned[snapped...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return slice.isEmpty ? String(cleaned.suffix(maxChars)) : "…" + slice
    }

    private static func extractNextHead(from text: String, maxChars: Int) -> String {
        let cleaned = stripOuterRunningLines(text, stripLeading: true, stripTrailing: false)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count <= maxChars { return cleaned }

        let rawEnd =
            cleaned.index(cleaned.startIndex, offsetBy: maxChars, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
        let backLimit =
            cleaned.index(rawEnd, offsetBy: -min(140, maxChars / 3), limitedBy: cleaned.startIndex)
            ?? cleaned.startIndex

        // Snap backward slightly to finish at a clean sentence/line boundary.
        var snapped = rawEnd
        var scan = rawEnd
        while scan > backLimit {
            let prev = cleaned.index(before: scan)
            let ch = cleaned[prev]
            if ch == "\n" || ch == "。" || ch == "．" || ch == "！" || ch == "？" || ch == "." || ch == "!" || ch == "?" {
                snapped = scan
                break
            }
            scan = prev
        }
        let slice = String(cleaned[..<snapped]).trimmingCharacters(in: .whitespacesAndNewlines)
        return slice.isEmpty ? String(cleaned.prefix(maxChars)) + "…" : slice + "…"
    }

    private static func stripOuterRunningLines(_ text: String, stripLeading: Bool, stripTrailing: Bool) -> String {
        var lines = text.components(separatedBy: .newlines)
        if stripLeading {
            let nonEmpty = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var toStrip = leadingRunningHeaderLineCount(in: nonEmpty)
            while !lines.isEmpty && toStrip > 0 {
                let t = lines[0].trimmingCharacters(in: .whitespaces)
                lines.removeFirst()
                if !t.isEmpty { toStrip -= 1 }
            }
        }
        if stripTrailing {
            var removed = 0
            while !lines.isEmpty && removed < 2 {
                let t = lines[lines.count - 1].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || isRunningFooterOrPageNumber(t) {
                    lines.removeLast()
                    if !t.isEmpty { removed += 1 }
                } else {
                    break
                }
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum BridgeCommand: Sendable, Codable, Equatable {
    case jumpToPage(page: Int)
    case search(query: String)
    case setZoom(scale: Double)
}

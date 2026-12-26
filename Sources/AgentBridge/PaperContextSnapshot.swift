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
        updatedAt: Date = Date()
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
/// tolerant of PDF line-wrap whitespace differences, so the agent answers local questions with 0 tool calls.
public enum PaperSelectionContextExtractor {
    public static func extractWindow(
        pageText: String,
        selectionText: String,
        radius: Int = 800
    ) -> String? {
        let trimmedPage = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSel = selectionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPage.isEmpty, !trimmedSel.isEmpty else { return nil }

        // 1. Direct match
        if let range = trimmedPage.range(of: trimmedSel) {
            return formatWindow(in: trimmedPage, highlightRange: range, radius: radius)
        }

        // 2. Whitespace-collapsed normalized match (handles PDF line breaks & soft hyphens)
        let (normPage, mapToOriginal) = normalizeWithIndexMap(trimmedPage)
        let (normSel, _) = normalizeWithIndexMap(trimmedSel)
        guard !normSel.isEmpty else { return nil }

        let anchorSlice: String
        if let normRange = normPage.range(of: normSel, options: [.caseInsensitive]) {
            let startOffset = normPage.distance(from: normPage.startIndex, to: normRange.lowerBound)
            let endOffset = max(startOffset, normPage.distance(from: normPage.startIndex, to: normRange.upperBound) - 1)
            if startOffset < mapToOriginal.count, endOffset < mapToOriginal.count {
                let origLower = mapToOriginal[startOffset]
                let origUpper = trimmedPage.index(after: mapToOriginal[endOffset])
                return formatWindow(in: trimmedPage, highlightRange: origLower..<origUpper, radius: radius)
            }
            anchorSlice = normSel
        } else {
            // 3. Prefix/suffix anchor fallback when selection crosses column/hyphen quirks
            anchorSlice = String(normSel.prefix(min(48, normSel.count)))
            if anchorSlice.count >= 8, let normRange = normPage.range(of: anchorSlice, options: [.caseInsensitive]) {
                let startOffset = normPage.distance(from: normPage.startIndex, to: normRange.lowerBound)
                let endOffset = min(
                    mapToOriginal.count - 1,
                    startOffset + min(normSel.count, max(1, mapToOriginal.count - startOffset - 1))
                )
                if startOffset < mapToOriginal.count, endOffset >= startOffset {
                    let origLower = mapToOriginal[startOffset]
                    let origUpper = trimmedPage.index(after: mapToOriginal[endOffset])
                    return formatWindow(in: trimmedPage, highlightRange: origLower..<origUpper, radius: radius)
                }
            }
        }

        _ = anchorSlice
        // Fallback: return head of page so agent still gets page context
        return String(trimmedPage.prefix(radius * 2))
    }

    private static func formatWindow(
        in text: String,
        highlightRange: Range<String.Index>,
        radius: Int
    ) -> String {
        let lower =
            text.index(highlightRange.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let upper = text.index(highlightRange.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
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

    private static func normalizeWithIndexMap(_ text: String) -> (String, [String.Index]) {
        var result = ""
        result.reserveCapacity(text.count)
        var map: [String.Index] = []
        map.reserveCapacity(text.count)

        var lastWasSpace = false
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isWhitespace {
                if !lastWasSpace && !result.isEmpty {
                    result.append(" ")
                    map.append(idx)
                    lastWasSpace = true
                }
            } else {
                result.append(ch)
                map.append(idx)
                lastWasSpace = false
            }
            idx = text.index(after: idx)
        }
        if result.hasSuffix(" ") {
            result.removeLast()
            map.removeLast()
        }
        return (result, map)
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

/// Extracts captions, figure/table/equation references, and full or crop-prioritized page text
/// so multimodal agents explain cropped figures and equations immediately in 0 tool calls.
public enum PaperFigureContextExtractor {
    private struct DetectedCaption {
        let kind: String
        let number: String
        let lineRange: Range<Int>
        let text: String
    }

    private static let captionStartPattern =
        #"^(?:(Fig(?:ure)?\.?|Table|Tab\.?|Algorithm|Alg\.?)\s*([A-Z]?\d+(?:\.\d+)?|[IVXLC]+)[a-zA-Z]?(?:\s*[:.\-–—]|\s+\S|$)|(图|表|算法)\s*([0-9一二三四五六七八九十]+(?:\.[0-9]+)?)(?:\s*[:：.\-–—]|\s*\S|$))"#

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
        let anchorRatio: Double =
            (clampedX0 >= 0.48 && (clampedX1 - clampedX0) <= 0.58)
            ? (0.5 + 0.5 * midY)
            : midY

        let lines = trimmedPage.components(separatedBy: .newlines)
        let captions = detectCaptions(in: lines)

        var captionParts: [String] = []
        var usedLineIndices = Set<Int>()

        // 1. Explicit captions on the anchor page (Fig./Figure/Table/Algorithm/图/表/算法)
        for cap in captions {
            captionParts.append(cap.text)
            for idx in cap.lineRange { usedLineIndices.insert(idx) }
        }

        // 2. Referencing sentences/paragraphs on the anchor page mentioning any detected caption label
        if !captions.isEmpty {
            let refPatterns = captions.compactMap { buildReferenceRegex(kind: $0.kind, number: $0.number) }
            var refSnippets: [String] = []
            var idx = 0
            while idx < lines.count && refSnippets.count < 3 {
                if !usedLineIndices.contains(idx) {
                    let line = lines[idx]
                    if refPatterns.contains(where: { matchesRegex($0, in: line) }) {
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
                }
                idx += 1
            }
            if !refSnippets.isEmpty {
                captionParts.append("Page references:\n" + refSnippets.joined(separator: "\n"))
            }
        } else {
            // No explicit figure/table caption on page (e.g. equation/formula crop): extract local equation/definition context.
            let eqBlocks = extractEquationContextBlocks(lines: lines, anchorRatio: anchorRatio)
            if !eqBlocks.isEmpty {
                captionParts.append(eqBlocks.joined(separator: "\n"))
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
        guard let regex = try? NSRegularExpression(pattern: captionStartPattern, options: [.caseInsensitive]) else {
            return []
        }
        var results: [DetectedCaption] = []
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 4,
                let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed))
            else {
                i += 1
                continue
            }

            let kind: String
            let number: String
            if let kRange = Range(match.range(at: 1), in: trimmed),
                let nRange = Range(match.range(at: 2), in: trimmed)
            {
                kind = normalizeKind(String(trimmed[kRange]))
                number = String(trimmed[nRange])
            } else if let kRange = Range(match.range(at: 3), in: trimmed),
                let nRange = Range(match.range(at: 4), in: trimmed)
            {
                kind = normalizeKind(String(trimmed[kRange]))
                number = String(trimmed[nRange])
            } else {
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
                // Stop if a new caption starts on the next line.
                if regex.firstMatch(in: nextLine, range: NSRange(nextLine.startIndex..., in: nextLine)) != nil {
                    break
                }
                // Stop on a short standalone section heading (e.g., "3 Method" or "Experiments").
                if looksLikeSectionHeading(nextLine) {
                    break
                }
                // Stop if the continuation line would push this caption block past a reasonable caption length.
                if totalChars + nextLine.count + 1 > 720 {
                    break
                }
                blockLines.append(nextLine)
                totalChars += nextLine.count + 1
                endIdx += 1
            }

            let text = blockLines.joined(separator: " ")
            results.append(DetectedCaption(kind: kind, number: number, lineRange: i..<endIdx, text: text))
            i = endIdx
            if results.count >= 4 { break }
        }
        return results
    }

    private static func normalizeKind(_ raw: String) -> String {
        let lower = raw.lowercased().replacingOccurrences(of: ".", with: "")
        if lower.hasPrefix("fig") { return "fig" }
        if lower.hasPrefix("tab") { return "table" }
        if lower.hasPrefix("alg") { return "alg" }
        return raw
    }

    private static func buildReferenceRegex(kind: String, number: String) -> NSRegularExpression? {
        let escapedNum = NSRegularExpression.escapedPattern(for: number)
        let pattern: String
        switch kind {
        case "fig":
            pattern = #"\bFig(?:ure|s)?\.?\s*"# + escapedNum + #"\b"#
        case "table":
            pattern = #"\bTab(?:le|s)?\.?\s*"# + escapedNum + #"\b"#
        case "alg":
            pattern = #"\bAlg(?:orithm)?\.?\s*"# + escapedNum + #"\b"#
        default:
            pattern = NSRegularExpression.escapedPattern(for: kind) + #"\s*"# + escapedNum
        }
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func matchesRegex(_ regex: NSRegularExpression, in line: String) -> Bool {
        regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static func looksLikeSectionHeading(_ line: String) -> Bool {
        guard line.count <= 64, !line.hasSuffix(".") else { return false }
        return line.range(
            of:
                #"^(?:\d+(?:\.\d+)*\.?\s+[A-Z\p{Han}]|Abstract$|Introduction$|Method$|Experiments$|Discussion$|Conclusion)"#,
            options: .regularExpression
        ) != nil
    }

    private static func extractEquationContextBlocks(lines: [String], anchorRatio: Double) -> [String] {
        guard !lines.isEmpty else { return [] }
        let eqRegex = try? NSRegularExpression(
            pattern: #"(?:\(\d{1,3}\)\s*$|\bEq(?:uation)?\.?\s*\(?\d+|\bwhere\b|\bdenotes\b|公式|其中)"#,
            options: [.caseInsensitive]
        )
        let targetLine = min(max(0, Int((Double(lines.count - 1) * anchorRatio).rounded())), lines.count - 1)

        var candidates: [(dist: Int, idx: Int)] = []
        if let eqRegex {
            for (idx, line) in lines.enumerated() where matchesRegex(eqRegex, in: line) {
                candidates.append((abs(idx - targetLine), idx))
            }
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

        // Ensure detected captions are never lost inside an omitted middle gap.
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

public enum BridgeCommand: Sendable, Codable, Equatable {
    case jumpToPage(page: Int)
    case search(query: String)
    case setZoom(scale: Double)
}

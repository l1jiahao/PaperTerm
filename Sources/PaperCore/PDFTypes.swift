import CoreGraphics
import Foundation

public struct PDFPageSize: Sendable, Equatable, Hashable {
    public let width: CGFloat
    public let height: CGFloat

    public init(width: CGFloat, height: CGFloat) {
        self.width = width
        self.height = height
    }
}

public struct PDFRect: Sendable, Equatable, Hashable {
    public let x0: CGFloat
    public let y0: CGFloat
    public let x1: CGFloat
    public let y1: CGFloat

    public init(x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat) {
        self.x0 = x0
        self.y0 = y0
        self.x1 = x1
        self.y1 = y1
    }

    public var cgRect: CGRect {
        CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }
}

public struct PDFOutlineItem: Sendable, Equatable, Hashable {
    public let level: Int
    /// Zero-based page index, or `nil` if the outline item has no page destination.
    public let pageIndex: Int?
    public let title: String

    public init(level: Int, pageIndex: Int?, title: String) {
        self.level = level
        self.pageIndex = pageIndex
        self.title = title
    }
}

public struct PDFSearchHit: Sendable, Equatable, Hashable {
    /// Zero-based page index.
    public let pageIndex: Int
    /// Bounding rectangle in MuPDF page coordinates (top-left origin, points).
    public let rect: PDFRect

    public init(pageIndex: Int, rect: PDFRect) {
        self.pageIndex = pageIndex
        self.rect = rect
    }
}

public struct PDFSelectionResult: Sendable, Equatable {
    /// Anchor (lowest / start) 0-based page index of the selection.
    public let pageIndex: Int
    /// End (highest) 0-based page index of the selection (equals `pageIndex` for single-page selections).
    public let endPageIndex: Int
    public let text: String
    /// Highlight quads on `pageIndex` (for single-page compatibility and anchor-Y lookup).
    public let rects: [PDFRect]
    /// Per-page highlight quads keyed by 0-based page index across `pageIndex...endPageIndex`.
    public let rectsByPage: [Int: [PDFRect]]

    public init(
        pageIndex: Int,
        text: String,
        rects: [PDFRect],
        endPageIndex: Int? = nil,
        rectsByPage: [Int: [PDFRect]]? = nil
    ) {
        self.pageIndex = pageIndex
        self.endPageIndex = max(pageIndex, endPageIndex ?? pageIndex)
        self.text = text
        self.rects = rects
        if let rectsByPage {
            self.rectsByPage = rectsByPage
        } else {
            self.rectsByPage = rects.isEmpty ? [:] : [pageIndex: rects]
        }
    }

    public var isMultiPage: Bool {
        endPageIndex > pageIndex
    }

    public var selectedPageIndices: [Int] {
        if !rectsByPage.isEmpty {
            return rectsByPage.keys.sorted()
        }
        return Array(pageIndex...endPageIndex)
    }

    public func rects(forPage pageIndex: Int) -> [PDFRect] {
        if let pageRects = rectsByPage[pageIndex] {
            return pageRects
        }
        return pageIndex == self.pageIndex ? rects : []
    }
}

public struct ExtractedPageTextEntry: Sendable, Codable, Equatable {
    public let page: Int
    public let text: String

    public init(page: Int, text: String) {
        self.page = page
        self.text = text
    }
}

public struct ExtractedPageTextBatch: Sendable, Codable, Equatable {
    public let pageCount: Int
    public let pages: [ExtractedPageTextEntry]

    public init(pageCount: Int, pages: [ExtractedPageTextEntry]) {
        self.pageCount = pageCount
        self.pages = pages
    }
}

public struct PDFTileKey: Sendable, Equatable, Hashable {
    public let pageIndex: Int
    /// Quantized scale (in 1/100ths) so cache keys are stable across floating-point noise.
    public let scaleBucket: Int
    public let tileX: Int
    public let tileY: Int
    public let tileWidth: Int
    public let tileHeight: Int
    public let inverted: Bool

    public init(
        pageIndex: Int,
        scale: CGFloat,
        tileX: Int,
        tileY: Int,
        tileWidth: Int,
        tileHeight: Int,
        inverted: Bool
    ) {
        self.pageIndex = pageIndex
        self.scaleBucket = max(1, Int((scale * 100.0).rounded()))
        self.tileX = tileX
        self.tileY = tileY
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.inverted = inverted
    }
}

public struct RenderedBitmap: @unchecked Sendable {
    public let image: CGImage
    public let byteCount: Int

    public init(image: CGImage, byteCount: Int) {
        self.image = image
        self.byteCount = byteCount
    }
}

public enum PDFCoreError: Error, LocalizedError, Sendable, Equatable {
    case engineInitializationFailed(String)
    case openFailed(path: String, reason: String)
    case invalidPageIndex(Int, pageCount: Int)
    case renderFailed(String)
    case textExtractionFailed(String)
    case searchFailed(String)
    case outlineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .engineInitializationFailed(let reason):
            return "Failed to initialize MuPDF engine: \(reason)"
        case .openFailed(let path, let reason):
            return "Failed to open PDF '\(path)': \(reason)"
        case .invalidPageIndex(let index, let count):
            return "Invalid page index \(index) (document has \(count) pages)"
        case .renderFailed(let reason):
            return "Failed to render PDF page: \(reason)"
        case .textExtractionFailed(let reason):
            return "Failed to extract PDF text: \(reason)"
        case .searchFailed(let reason):
            return "Failed to search PDF: \(reason)"
        case .outlineFailed(let reason):
            return "Failed to load PDF outline: \(reason)"
        }
    }
}

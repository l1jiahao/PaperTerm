import Foundation

public enum PaperSourceKind: String, Sendable, Codable, Equatable {
    case zotero
    case localFile
}

public struct LibraryPaper: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let sourceKind: PaperSourceKind
    public let sourceItemKey: String?
    public let sourceAttachmentKey: String?
    public let pdfPath: String
    public let resolvedPDFPath: String
    public let title: String
    public let authors: [String]
    public let year: String?
    public let venue: String?
    public let doi: String?
    public let abstractText: String?
    public let tags: [String]
    public let notes: String?
    public let pageCount: Int
    public let indexedPageCount: Int
    public let sourceVersion: Int
    public let updatedAt: Date

    public init(
        id: String,
        sourceKind: PaperSourceKind,
        sourceItemKey: String? = nil,
        sourceAttachmentKey: String? = nil,
        pdfPath: String,
        resolvedPDFPath: String? = nil,
        title: String,
        authors: [String] = [],
        year: String? = nil,
        venue: String? = nil,
        doi: String? = nil,
        abstractText: String? = nil,
        tags: [String] = [],
        notes: String? = nil,
        pageCount: Int = 0,
        indexedPageCount: Int = 0,
        sourceVersion: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.sourceItemKey = sourceItemKey
        self.sourceAttachmentKey = sourceAttachmentKey
        self.pdfPath = pdfPath
        self.resolvedPDFPath = resolvedPDFPath ?? Self.canonicalPath(pdfPath)
        self.title = title
        self.authors = authors
        self.year = year
        self.venue = venue
        self.doi = doi
        self.abstractText = abstractText
        self.tags = tags
        self.notes = notes
        self.pageCount = max(0, pageCount)
        self.indexedPageCount = max(0, indexedPageCount)
        self.sourceVersion = sourceVersion
        self.updatedAt = updatedAt
    }

    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func extractZoteroAttachmentKey(from pdfPath: String) -> String? {
        let parentName = URL(fileURLWithPath: pdfPath).deletingLastPathComponent().lastPathComponent
        guard parentName.count == 8 else { return nil }
        let valid = parentName.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 48 && scalar.value <= 57)
        }
        return valid ? parentName : nil
    }
}

public struct PaperPageChunk: Sendable, Codable, Equatable {
    public let pageNumber: Int
    public let text: String

    public init(pageNumber: Int, text: String) {
        self.pageNumber = max(1, pageNumber)
        self.text = text
    }
}

public struct PaperOutlineNode: Sendable, Codable, Equatable {
    public let orderIndex: Int
    public let level: Int
    public let title: String
    public let startPage: Int
    public let endPage: Int

    public init(orderIndex: Int, level: Int, title: String, startPage: Int, endPage: Int) {
        self.orderIndex = max(0, orderIndex)
        self.level = max(0, level)
        self.title = title
        self.startPage = max(1, startPage)
        self.endPage = max(self.startPage, endPage)
    }
}

public struct PaperSectionContext: Sendable, Codable, Equatable {
    public let path: [String]
    public let startPage: Int
    public let endPage: Int

    public init(path: [String], startPage: Int, endPage: Int) {
        self.path = path
        self.startPage = max(1, startPage)
        self.endPage = max(self.startPage, endPage)
    }

    public var pageRangeLabel: String {
        startPage == endPage ? "p.\(startPage)" : "pp.\(startPage)-\(endPage)"
    }
}

public enum PaperMemoryKind: String, Sendable, Codable, Equatable, CaseIterable {
    case glossary
    case summary
    case note
    case question
}

public struct PaperMemoryEntry: Sendable, Codable, Equatable {
    public let paperID: String
    public let kind: PaperMemoryKind
    public let key: String
    public let content: String
    public let pageNumber: Int?
    public let updatedAt: Date

    public init(
        paperID: String,
        kind: PaperMemoryKind,
        key: String,
        content: String,
        pageNumber: Int? = nil,
        updatedAt: Date = Date()
    ) {
        self.paperID = paperID
        self.kind = kind
        self.key = key
        self.content = content
        self.pageNumber = pageNumber
        self.updatedAt = updatedAt
    }
}

public struct LibrarySearchResult: Sendable, Equatable {
    public let paper: LibraryPaper
    public let matchedPage: Int?
    public let snippet: String
    public let rank: Double

    public init(paper: LibraryPaper, matchedPage: Int?, snippet: String, rank: Double) {
        self.paper = paper
        self.matchedPage = matchedPage
        self.snippet = snippet
        self.rank = rank
    }
}

public struct PageSearchResult: Sendable, Equatable {
    public let pageNumber: Int
    public let snippet: String
    public let rank: Double

    public init(pageNumber: Int, snippet: String, rank: Double) {
        self.pageNumber = pageNumber
        self.snippet = snippet
        self.rank = rank
    }
}

public struct LibraryStats: Sendable, Equatable {
    public let paperCount: Int
    public let indexedPaperCount: Int
    public let indexedPageCount: Int
    public let lastZoteroVersion: Int?
    public let lastZoteroSyncAt: Date?

    public init(
        paperCount: Int,
        indexedPaperCount: Int,
        indexedPageCount: Int,
        lastZoteroVersion: Int?,
        lastZoteroSyncAt: Date?
    ) {
        self.paperCount = paperCount
        self.indexedPaperCount = indexedPaperCount
        self.indexedPageCount = indexedPageCount
        self.lastZoteroVersion = lastZoteroVersion
        self.lastZoteroSyncAt = lastZoteroSyncAt
    }
}

public struct LibrarySyncSummary: Sendable, Equatable {
    public let sourceKind: PaperSourceKind
    public let syncedPapers: Int
    public let libraryVersion: Int
    public let skippedUnchanged: Bool

    public init(sourceKind: PaperSourceKind, syncedPapers: Int, libraryVersion: Int, skippedUnchanged: Bool) {
        self.sourceKind = sourceKind
        self.syncedPapers = syncedPapers
        self.libraryVersion = libraryVersion
        self.skippedUnchanged = skippedUnchanged
    }
}

public protocol PaperLibrarySource: Sendable {
    var sourceKind: PaperSourceKind { get }
    func isAvailable() async -> Bool
    func sync(into store: PaperLibraryStore, force: Bool) async throws -> LibrarySyncSummary
}

public enum PaperLibraryError: Error, LocalizedError, Sendable {
    case databaseOpenFailed(String)
    case sqlExecutionFailed(String)
    case zoteroUnavailable(String)
    case zoteroAPIDisabled
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .databaseOpenFailed(let msg):
            return "Failed to open library database: \(msg)"
        case .sqlExecutionFailed(let msg):
            return "Library SQL error: \(msg)"
        case .zoteroUnavailable(let msg):
            return "Zotero Local API unavailable: \(msg)"
        case .zoteroAPIDisabled:
            return
                "Zotero Local API returned 403. Enable Settings → Advanced → Allow other applications on this computer to communicate with Zotero."
        case .invalidResponse(let msg):
            return "Invalid external library response: \(msg)"
        }
    }
}
